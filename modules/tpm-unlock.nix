# Declarative TPM-based LUKS unlock with unattended first boot + auto-enrollment.
#
# Two boot profiles, because `keyFile=` in a crypttab entry breaks
# systemd-cryptsetup's TPM2 unseal (it returns "Invalid argument" whenever a key
# file is configured alongside tpm2-device=auto, even after the file is deleted -
# verified by isolation in test/secure-boot.nix). So the key-file profile can
# only ever be used BEFORE the TPM is bound; the steady state must be clean.
#
#   * Default profile (steady state): a CLEAN crypttab - tpm2-device=auto only,
#     no key file. The initrd releases the LUKS key from the TPM (PCR7).
#   * `firstboot` specialisation: the default profile PLUS the ESP key file and an
#     initrd ESP mount, so the very first boots unlock unattended before any TPM
#     token exists. The installer selects this entry as the boot default.
#
# Boot story (no human ever types a password on a healthy machine):
#   * Install drops the LUKS key as a plain file on the unencrypted ESP and makes
#     the `firstboot` entry the boot default.
#   * First boots: the firstboot initrd mounts the ESP read-only and unlocks with
#     the key file - fully unattended.
#   * Once Secure Boot is enforcing, tpm-auto-enroll binds the key to the TPM
#     (PCR7), WIPES the key file, and clears the firstboot boot-entry override so
#     the next boot uses the clean default profile and unlocks via the TPM.
#   * The original passphrase keyslot is left intact as the recovery path.
#
# The key file lives only on the ESP (never in the Nix store or the signed UKI),
# so deleting it genuinely removes the cleartext key - which boot.initrd.secrets
# could not do (it bakes the key into the store/UKI; also unsupported by lanzaboote).
{ config, lib, pkgs, ... }:

let
  cfg = config.tpm-unlock;

  # Where the initrd mounts the ESP to read the first-boot key, and the file's
  # basename (the same file is at cfg.firstBootKeyFile once /boot is mounted).
  keyMount = "/firstboot-key";
  keyName = baseNameOf cfg.firstBootKeyFile;
  initrdKeyFile = "${keyMount}/${keyName}";

  # First-boot enrollment state machine, as a standalone (testable) tool.
  # Usage: tpm-auto-enroll NAME=DEVICE [NAME=DEVICE...]
  #   env: KEY_FILE (default cfg.firstBootKeyFile), PCRS (default cfg.pcrs)
  tpmAutoEnroll = pkgs.writeShellApplication {
    name = "tpm-auto-enroll";
    runtimeInputs = with pkgs; [ cryptsetup systemd coreutils ];
    text = ''
      key_file="''${KEY_FILE:-''${PASS_FILE:-${cfg.firstBootKeyFile}}}"
      pcrs="''${PCRS:-${cfg.pcrs}}"

      # Read the canonical EFI SecureBoot variable directly (1 = enforcing).
      # Parsing sbctl/bootctl human output is fragile; the efivar is not.
      secure_boot_enabled() {
        local var=/sys/firmware/efi/efivars/SecureBoot-8be4df61-93ca-11d2-aa0d-00e098032b8c
        [ -e "$var" ] || return 1
        # A read error goes to the journal; the variable then counts as not enforcing.
        [ "$(od -An -tu1 -j4 "$var" | tr -d '[:space:]')" = "1" ]
      }
      has_tpm2_token() { cryptsetup luksDump "$1" | grep -qi tpm2; }

      if [ "$#" -eq 0 ]; then
        echo "usage: tpm-auto-enroll NAME=DEVICE [NAME=DEVICE...]" >&2
        exit 2
      fi
      if [ ! -e /dev/tpm0 ] && [ ! -e /dev/tpmrm0 ]; then
        echo "No TPM device found; skipping."
        exit 0
      fi

      all_bound=1
      for pair in "$@"; do
        name="''${pair%%=*}"
        dev="''${pair#*=}"

        if has_tpm2_token "$dev"; then
          continue   # already bound to the TPM
        fi

        # Gate on Secure Boot: PCR7 only reflects a trusted boot chain once SB is
        # enforcing. Binding with SB off would let the key be released on an
        # untrusted boot, defeating the point - so keep the key file and wait.
        if ! secure_boot_enabled; then
          echo "Secure Boot is disabled - not enrolling $name yet (keeping $key_file)."
          echo "Enable Secure Boot in the firmware, then reboot to finish enrollment."
          all_bound=0
          continue
        fi

        if [ ! -f "$key_file" ]; then
          echo "No key file at $key_file - cannot enroll $name." >&2
          all_bound=0
          continue
        fi

        echo "==> Binding $name ($dev) to the TPM (PCR $pcrs)"
        # --tpm2-pcrlock= (empty) disables systemd's automatic pcrlock policy:
        # since v256 cryptenroll auto-binds to /var/lib/systemd/pcrlock.json if it
        # exists, but that file is not in the initrd, so the volume would fail to
        # unseal at boot (Invalid argument) even though PCR7 matches. We want a
        # plain PCR7 binding, which survives kernel updates and needs no extra file.
        systemd-cryptenroll --tpm2-device=auto --tpm2-pcrlock= \
          --tpm2-pcrs="$pcrs" --unlock-key-file="$key_file" "$dev"
      done

      # Once every device releases its key from the TPM, the cleartext first-boot
      # key has done its job - wipe it from the (unencrypted) ESP. The passphrase
      # keyslot stays as the recovery path.
      if [ "$all_bound" = 1 ] && [ -f "$key_file" ]; then
        echo "All devices bound to the TPM - removing cleartext key $key_file"
        rm -f "$key_file"

        # Leave the first-boot profile behind: clear the boot-entry override so the
        # next boot uses the clean default profile (key file in the crypttab would
        # otherwise break the TPM unseal). Prefer removing the override entirely so
        # later nixos-rebuilds aren't pinned to a stale generation; fall back to
        # pinning the newest clean (non-specialisation) entry if that is rejected.
        if ! err="$(bootctl set-default "" 2>&1)"; then
          echo "bootctl set-default \"\" failed: $err" >&2
          echo "Falling back to pinning the newest clean generation entry." >&2
          # Glob (not ls|grep) the generation entries, drop specialisations, and
          # version-sort to pick the newest clean profile.
          base="$(printf '%s\n' /boot/loader/entries/nixos-generation-*.conf \
            | grep -v -- '-specialisation-' | sort -V | tail -n1)"
          base="''${base##*/}"
          case "$base" in
            nixos-generation-[0-9]*.conf)
              bootctl set-default "$base" || {
                echo "bootctl set-default $base failed (error above): the firstboot entry stays the boot default, its key is gone, so the next boot asks for the recovery passphrase" >&2
                exit 1
              }
              echo "Boot default pinned to $base."
              ;;
            *)
              # lanzaboote installs UKIs under /boot/EFI/Linux, not .conf entries.
              echo "No clean entry under /boot/loader/entries to pin (glob gave '$base'): the firstboot entry stays the boot default, its key is gone, so the next boot asks for the recovery passphrase" >&2
              exit 1
              ;;
          esac
        fi
      fi
    '';
  };

  deviceArgs = lib.concatStringsSep " "
    (lib.mapAttrsToList (name: dev: "${name}=${dev}") cfg.devices);
in
{
  options.tpm-unlock = {
    devices = lib.mkOption {
      type = lib.types.attrsOf lib.types.str;
      default = {};
      description = "Map of LUKS device names to their block device paths for TPM enrollment";
      example = { sys-crypt = "/dev/disk/by-partlabel/sys"; };
    };

    pcrs = lib.mkOption {
      type = lib.types.str;
      default = "7";
      description = ''
        TPM2 PCRs to bind the LUKS key to (systemd-cryptenroll --tpm2-pcrs).
        Defaults to PCR7 (Secure Boot state) only: it refuses to release the key
        if Secure Boot is disabled or its keys are tampered, while surviving
        kernel updates without re-enrollment. Add measured-boot PCRs (e.g. "7+11")
        for stricter binding at the cost of re-enrolling on every UKI change.
      '';
      example = "7+11";
    };

    firstBootKeyFile = lib.mkOption {
      type = lib.types.str;
      default = "/boot/LUKSKEY.BIN";
      description = ''
        Path on the (unencrypted) FAT ESP where the installer leaves the LUKS key.
        The initrd mounts the ESP and uses it to unlock unattended from the very
        first boot; tpm-auto-enroll wipes it once the TPM is bound, so the
        cleartext key stops existing on disk. It never enters the Nix store or
        the signed UKI (unlike boot.initrd.secrets).

        Must be an all-UPPERCASE 8.3 name: the initrd's vfat driver reads only the
        short directory entry, and FAT stores anything else (lowercase / long /
        dot-prefixed) solely as a long-filename entry the initrd may not resolve.
      '';
    };
  };

  config = lib.mkMerge [
    # Always expose the enrollment tool so it can be re-run manually (and tested),
    # independent of whether this host actually has TPM-unlocked devices.
    { environment.systemPackages = [ tpmAutoEnroll ]; }

    (lib.mkIf (cfg.devices != {}) {
      # Steady state (the default boot entry): a CLEAN crypttab. The initrd
      # releases the LUKS key from the TPM (PCR7). NO key file here - a key file
      # in the crypttab breaks systemd-cryptsetup's TPM2 unseal.
      boot.initrd.systemd.enable = true;
      boot.initrd.systemd.tpm2.enable = true;
      boot.initrd = {
        availableKernelModules = [ "tpm_tis" "tpm_crb" ];
        luks.devices = lib.mapAttrs (name: device: {
          inherit device;
          crypttabExtraOpts = [ "tpm2-device=auto" ];
          allowDiscards = true;
        }) cfg.devices;
      };

      # First-boot profile: the steady-state config PLUS the ESP key file and an
      # initrd ESP mount, used for the unattended boots before the TPM is bound.
      # The installer makes this the default boot entry; tpm-auto-enroll clears
      # that override after binding the TPM and wiping the key.
      specialisation.firstboot.configuration = {
        boot.initrd = {
          # Mount the ESP read-only so the key file is readable in the initrd;
          # systemd-cryptsetup orders itself after it via RequiresMountsFor=.
          systemd.mounts = [{
            where = keyMount;
            what = config.fileSystems."/boot".device;
            type = "vfat";
            options = "ro";
          }];
          # vfat + nls to mount the FAT ESP in the initrd (tpm_* inherited).
          availableKernelModules = [ "vfat" "nls_cp437" "nls_iso8859-1" ];
          # Add only the key file to each device (device/opts inherited). After
          # the TPM is bound this profile is abandoned, so the key file in the
          # crypttab never poisons a steady-state TPM unseal.
          luks.devices = lib.mapAttrs (name: _device: {
            keyFile = initrdKeyFile;
          }) cfg.devices;
        };
      };

      # TPM2 support
      security.tpm2 = {
        enable = true;
        pkcs11.enable = true;
        tctiEnvironment.enable = true;
      };

      environment.systemPackages = with pkgs; [
        tpm2-tools
        # Helper to (re-)enroll using the existing LUKS password interactively.
        (writeShellScriptBin "tpm-enroll" ''
          set -euo pipefail
          echo "TPM enrollment for LUKS devices"
          echo "You will be prompted for the existing LUKS password for each device."
          echo ""

          FORCE=""
          if [ "''${1:-}" = "--force" ] || [ "''${1:-}" = "-f" ]; then
            FORCE="yes"
            echo "Force mode: will wipe and re-enroll existing TPM keys"
            echo ""
          fi

          ${lib.concatStringsSep "\n" (lib.mapAttrsToList (name: device: ''
            if ${cryptsetup}/bin/cryptsetup luksDump ${device} | grep -q "tpm2"; then
              if [ -n "$FORCE" ]; then
                echo "==> Wiping and re-enrolling TPM key for ${name} (${device})"
                ${systemd}/bin/systemd-cryptenroll \
                  --wipe-slot=tpm2 \
                  --tpm2-device=auto \
                  --tpm2-pcrlock= \
                  --tpm2-pcrs=${cfg.pcrs} \
                  ${device}
              else
                echo "==> TPM already enrolled for ${name} (use --force to re-enroll)"
              fi
            else
              echo "==> Enrolling TPM key for ${name} (${device})"
              ${systemd}/bin/systemd-cryptenroll \
                --tpm2-device=auto \
                --tpm2-pcrlock= \
                --tpm2-pcrs=${cfg.pcrs} \
                ${device}
            fi
          '') cfg.devices)}
          echo ""
          echo "Done! Reboot to test automatic TPM unlock."
        '')
      ];

      # Auto-enroll the TPM once Secure Boot is enforcing; until then the system
      # still boots unattended via the ESP key file (see boot.initrd above).
      systemd.services.tpm-auto-enroll = {
        description = "Bind LUKS keys to the TPM and retire the first-boot key";
        wantedBy = [ "multi-user.target" ];
        after = [ "local-fs.target" ];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
        };
        environment.KEY_FILE = cfg.firstBootKeyFile;
        script = "${tpmAutoEnroll}/bin/tpm-auto-enroll ${deviceArgs}";
      };

      # Loudly flag a system that has NOT reached the secure end-state. Key
      # enrollment only succeeds when the firmware is in setup mode; if it isn't
      # (UTM and many machines ship in user mode), secureboot-enroll silently
      # skips, the TPM never binds, and the box keeps booting on the first-boot
      # profile with the CLEARTEXT key still on the ESP - unattended but NOT
      # secured. This service makes that impossible to miss: it FAILS (shows up
      # in `systemctl status`/`--failed` and as a degraded system) and logs a
      # banner until Secure Boot is enforcing, every device is TPM-bound, and the
      # first-boot key is gone. Mask it only if you deliberately accept that risk.
      systemd.services.tpm-unlock-status = {
        description = "Assert LUKS reached the TPM + Secure Boot secured end-state";
        wantedBy = [ "multi-user.target" ];
        after = [ "tpm-auto-enroll.service" ];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
        };
        script = ''
          sb=/sys/firmware/efi/efivars/SecureBoot-8be4df61-93ca-11d2-aa0d-00e098032b8c
          missing=""
          if ! { [ -e "$sb" ] && [ "$(${pkgs.coreutils}/bin/od -An -tu1 -j4 "$sb" | tr -d '[:space:]')" = 1 ]; }; then
            missing="$missing\n  - Secure Boot is NOT enforcing (put the firmware in setup mode so keys can enroll, then reboot)."
          fi
          if [ -f "${cfg.firstBootKeyFile}" ]; then
            missing="$missing\n  - the cleartext first-boot key ${cfg.firstBootKeyFile} is STILL on the ESP."
          fi
          ${lib.concatStringsSep "\n" (lib.mapAttrsToList (name: dev: ''
            if ! ${pkgs.cryptsetup}/bin/cryptsetup luksDump ${dev} | grep -qi tpm2; then
              missing="$missing\n  - ${name} (${dev}) is NOT bound to the TPM."
            fi
          '') cfg.devices)}

          if [ -z "$missing" ]; then
            echo "LUKS secured: Secure Boot enforcing, all devices TPM-bound, first-boot key wiped."
            exit 0
          fi

          echo "############################################################" >&2
          echo "## INSECURE: disk unlock is NOT yet TPM/Secure-Boot bound ##" >&2
          echo "############################################################" >&2
          printf '%b\n' "$missing" >&2
          echo "The system still boots unattended via the cleartext ESP key. Reach the" >&2
          echo "secure end-state so tpm-auto-enroll can bind the TPM and wipe that key." >&2
          echo "See docs/install-enrollment-flow.md." >&2
          exit 1
        '';
      };

      # Put the enrollment state ON THE SCREEN. The three-boot dance otherwise
      # ends every boot at a bare `terra login:` with the state buried in the
      # journal - and console login is disabled, so a person at the machine
      # cannot even look. This writes /etc/issue.d/phylactery.issue, which
      # agetty prints above the prompt (it reads /etc/issue.d whenever
      # /etc/issue exists, which NixOS provides), and holds getty@tty1 until
      # enrollment has run so the banner is the final state, not a snapshot.
      systemd.services.phylactery-console-status = {
        description = "Phylactery: enrollment state on the console login prompt";
        wantedBy = [ "multi-user.target" ];
        after = [ "tpm-unlock-status.service" "secureboot-enroll.service" ];
        before = [ "getty@tty1.service" "getty.target" ];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
        };
        path = with pkgs; [ coreutils cryptsetup gawk gnugrep iproute2 ];
        script = ''
          efi=/sys/firmware/efi/efivars
          # An absent variable reads as empty; a read error goes to the journal.
          efivar() {
            local f="$efi/$1-8be4df61-93ca-11d2-aa0d-00e098032b8c"
            [ -e "$f" ] || return 0
            od -An -tu1 -j4 "$f" | tr -d '[:space:]'
          }
          sb=$(efivar SecureBoot); setup=$(efivar SetupMode)
          keyfile="${cfg.firstBootKeyFile}"
          unbound=""
          ${lib.concatStringsSep "\n" (lib.mapAttrsToList (name: dev: ''
            cryptsetup luksDump ${dev} | grep -qi tpm2 || unbound="$unbound ${name}"
          '') cfg.devices)}
          booted=$(readlink -f /run/booted-system 2>/dev/null || true)  # discard-ok: no booted system = empty, profile default
          fb=$(readlink -f /nix/var/nix/profiles/system/specialisation/firstboot 2>/dev/null || true)  # discard-ok: no firstboot specialisation = empty
          profile=default; [ -n "$fb" ] && [ "$booted" = "$fb" ] && profile=firstboot
          # No default route yet: the banner prints <ip>.
          ip=$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{print $7; exit}')

          if [ "$sb" != 1 ]; then
            if [ "$setup" = 1 ]; then
              stage="BOOT 1 - PROBLEM: Secure Boot keys did NOT enroll (firmware still in setup mode)."
              next="NEXT: journalctl -u secureboot-enroll, then reboot."
            else
              stage="BOOT 1 done: Secure Boot keys enrolled, Secure Boot not enforcing yet."
              next="NEXT: reboot (Ctrl+Alt+Del). If this line comes back, enable Secure Boot in the firmware."
            fi
          elif [ -n "$unbound" ] || [ -f "$keyfile" ]; then
            stage="BOOT 2 - INCOMPLETE: Secure Boot enforcing, but TPM binding did not finish (unbound:$unbound; key file $([ -f "$keyfile" ] && echo present || echo gone))."
            next="NEXT: journalctl -u tpm-auto-enroll. Still boots via the ESP key until this is fixed."
          elif [ "$profile" = firstboot ]; then
            stage="BOOT 2 done: TPM bound, first-boot key wiped."
            next="NEXT: reboot once more (Ctrl+Alt+Del) - boots the clean TPM-only profile."
          else
            stage="SECURED: Secure Boot enforcing, TPM-only unlock, no key on disk."
            next="Nothing to do."
          fi

          mkdir -p /etc/issue.d
          {
            echo "== Phylactery: $(cat /proc/sys/kernel/hostname) =="
            echo "$stage"
            echo "$next"
            echo "Secure Boot: $([ "$sb" = 1 ] && echo enforcing || echo OFF)   profile: $profile   TPM-bound: $([ -z "$unbound" ] && echo all || echo "missing$unbound")"
            echo "Console login is disabled. SSH: ssh root@''${ip:-<ip>}   (key-only)"
            echo
          } > /etc/issue.d/phylactery.issue
        '';
      };
    })
  ];
}
