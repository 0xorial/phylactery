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
#   * Install creates two secrets, each with its own key slot on every volume: the
#     first-boot key, a plain file on the unencrypted ESP, and the recovery
#     passphrase, printed once and stored nowhere. It makes the `firstboot` entry
#     the boot default.
#   * First boots: the firstboot initrd mounts the ESP read-only and unlocks with
#     the key file - fully unattended.
#   * Once Secure Boot is enforcing, tpm-auto-enroll gives every volume a TPM slot
#     (PCR7), clears the firstboot boot-entry override so the next boot uses the
#     clean default profile, REMOVES the first-boot key's slot from every volume,
#     and overwrites and deletes the key file.
#   * What stays on each volume: the recovery slot and the TPM slot.
#
# The key file lives only on the ESP (never in the Nix store or the signed UKI,
# where boot.initrd.secrets would bake it; also unsupported by lanzaboote). A file
# deleted from FAT can be read back from the raw device, so what retires the key is
# the removal of its slot: a copy of the file opens nothing afterwards (#13).
# docs/key-slots.md: the slots, the order of the steps, what each state means.
{ config, lib, pkgs, ... }:

let
  cfg = config.tpm-unlock;

  # Where the initrd mounts the ESP to read the first-boot key, and the file's
  # basename (the same file is at cfg.firstBootKeyFile once /boot is mounted).
  keyMount = "/firstboot-key";
  keyName = baseNameOf cfg.firstBootKeyFile;
  initrdKeyFile = "${keyMount}/${keyName}";

  luksSlots = import ./luks-slots.nix { inherit pkgs; };

  # First-boot enrollment state machine, as a standalone (testable) tool.
  # Usage: tpm-auto-enroll NAME=DEVICE [NAME=DEVICE...]
  #   env: KEY_FILE (default cfg.firstBootKeyFile), PCRS (default cfg.pcrs)
  # Exit 0: nothing left to do, or waiting for Secure Boot to enforce (boot 1).
  # Exit 1: something failed; the last line of output names it (the status
  # document shows the unit's last journal line).
  #
  # ORDER OF THE STEPS (#13). Each step starts only after the one before it is
  # finished on EVERY volume, and a run that finds the work half done resumes it.
  # The recovery passphrase opens every volume at every point below.
  #   1. bind    a TPM slot on every volume. A volume is touched only when it has
  #              a slot besides the first-boot key's: the recovery slot.
  #   2. check   every volume holds a TPM slot and a recovery slot, or stop here
  #              with nothing removed.
  #   3. switch  the boot default from the firstboot profile to the clean one.
  #   4. remove  the first-boot key's slot from every volume.
  #   5. wipe    overwrite the key file, delete it, trim the ESP.
  # Power lost
  #   during 1 or 2: the firstboot profile boots; its key file still opens every
  #     volume, TPM slot or not (systemd-cryptsetup fails on the TPM first, then
  #     uses the key file). The next run binds the rest.
  #   after 3, during 4: the clean profile boots; every volume has its TPM slot.
  #     Before 3 this would be a boot whose key file no longer opens the volumes
  #     already done, i.e. a passphrase prompt: hence 3 before 4. The key file is
  #     still there, so the next run removes the remaining slots.
  #   during 5: the key opens nothing any more. The next run finds the file, whole
  #     or overwritten, no slot for it, and wipes it.
  # An interrupted systemd-cryptenroll can leave a slot without a token, whose key
  # nobody has. It never passes for the recovery slot, because the recovery slot
  # was checked before that enrollment began; it ends as an extra slot, which
  # tpm-unlock-status, the banner and the status document report.
  # Not checked here: that the TPM slot unseals now. Under a policy on a PCR that
  # the initrd extends (#12) it must not, once the system is up.
  tpmAutoEnroll = pkgs.writeShellApplication {
    name = "tpm-auto-enroll";
    runtimeInputs = with pkgs; [ cryptsetup systemd coreutils util-linux gnugrep gnused luksSlots ];
    text = ''
      key_file="''${KEY_FILE:-''${PASS_FILE:-${cfg.firstBootKeyFile}}}"
      pcrs="''${PCRS:-${cfg.pcrs}}"
      export LC_ALL=C   # cryptsetup's "Key slot N unlocked." is parsed below

      # Read the canonical EFI SecureBoot variable directly (1 = enforcing).
      # Parsing sbctl/bootctl human output is fragile; the efivar is not.
      secure_boot_enabled() {
        local var=/sys/firmware/efi/efivars/SecureBoot-8be4df61-93ca-11d2-aa0d-00e098032b8c
        [ -e "$var" ] || return 1
        # A read error goes to the journal; the variable then counts as not enforcing.
        [ "$(od -An -tu1 -j4 "$var" | tr -d '[:space:]')" = "1" ]
      }

      problems=()
      problem() { echo "$1" >&2; problems+=("$1"); }
      # Ends the run when a volume had a problem; the summary is the last line.
      stop_on_problems() {
        [ "''${#problems[@]}" -gt 0 ] || return 0
        local all; all="$(printf '%s; ' "''${problems[@]}")"
        echo "FAILED, $1: ''${all%; }" >&2
        exit 1
      }

      # read_slots DEVICE: sets class, tpm, other (phylactery-luks-slots).
      read_slots() {
        local line
        line="$(phylactery-luks-slots "$1")" || return 1
        read -r class tpm other <<<"$line"
      }

      # key_slot DEVICE: sets slot to the number of the slot the key file opens,
      # "" when it opens none. cryptsetup exits 2 for "no key available with this
      # passphrase", which is an answer; anything else is an error.
      key_slot() {
        local out rc=0
        slot=""
        [ -s "$key_file" ] || return 0   # emptied by an interrupted wipe: opens nothing
        out="$(cryptsetup open --test-passphrase --verbose --key-file "$key_file" "$1" 2>&1)" || rc=$?
        case "$rc" in
          0)
            slot="$(sed -n 's/^Key slot \([0-9][0-9]*\) unlocked\.$/\1/p' <<<"$out")"
            [ -n "$slot" ] || { echo "cryptsetup opened $1 with $key_file but named no slot: $out" >&2; return 1; } ;;
          2) ;;
          *) echo "cryptsetup open --test-passphrase --key-file $key_file $1: exit $rc: $out" >&2; return 1 ;;
        esac
      }

      # besides LIST SLOT: the comma-separated slots of LIST without SLOT, "" = none.
      besides() {
        local out="" x
        local -a slots
        IFS=, read -ra slots <<<"$1"
        for x in "''${slots[@]}"; do
          if [ "$x" != - ] && [ "$x" != "$2" ]; then out="$out''${out:+,}$x"; fi
        done
        printf '%s' "$out"
      }

      if [ "$#" -eq 0 ]; then
        echo "usage: tpm-auto-enroll NAME=DEVICE [NAME=DEVICE...]" >&2
        exit 2
      fi
      if [ ! -e /dev/tpm0 ] && [ ! -e /dev/tpmrm0 ]; then
        echo "No TPM device found; skipping."
        exit 0
      fi

      # A second run (an operator's, next to the unit's) would act on slots that the
      # first one is about to change.
      exec 9>/run/lock/tpm-auto-enroll.lock
      if ! flock -n 9; then
        echo "Another tpm-auto-enroll holds /run/lock/tpm-auto-enroll.lock; this run did nothing." >&2
        exit 1
      fi

      # ---- 1. bind ----
      waiting=0
      for pair in "$@"; do
        name="''${pair%%=*}"
        dev="''${pair#*=}"

        if ! read_slots "$dev"; then
          problem "$name: the LUKS header of $dev was not read"
          continue
        fi
        if [ "$class" != no_tpm ]; then
          continue   # already bound to the TPM
        fi

        # Gate on Secure Boot: PCR7 only reflects a trusted boot chain once SB is
        # enforcing. Binding with SB off would let the key be released on an
        # untrusted boot, defeating the point - so keep the key file and wait.
        if ! secure_boot_enabled; then
          echo "Secure Boot is disabled - not enrolling $name yet (keeping $key_file)."
          echo "Enable Secure Boot in the firmware, then reboot to finish enrollment."
          waiting=1
          continue
        fi

        if [ ! -f "$key_file" ]; then
          problem "$name: no TPM slot, and no key file at $key_file to enroll one with; run tpm-enroll with the recovery passphrase"
          continue
        fi
        if ! key_slot "$dev"; then
          problem "$name: $key_file could not be tried on $dev"
          continue
        fi
        if [ -z "$slot" ]; then
          problem "$name: $key_file opens no slot of $dev; run tpm-enroll with the recovery passphrase"
          continue
        fi
        if [ -z "$(besides "$other" "$slot")" ]; then
          problem "$name: the first-boot key's slot $slot is the only slot of $dev, there is no recovery slot; add one, then restart tpm-auto-enroll: cryptsetup luksAddKey --key-file $key_file $dev"
          continue
        fi

        echo "==> Binding $name ($dev) to the TPM (PCR $pcrs)"
        # --tpm2-pcrlock= (empty) disables systemd's automatic pcrlock policy:
        # since v256 cryptenroll auto-binds to /var/lib/systemd/pcrlock.json if it
        # exists, but that file is not in the initrd, so the volume would fail to
        # unseal at boot (Invalid argument) even though PCR7 matches. We want a
        # plain PCR7 binding, which survives kernel updates and needs no extra file.
        systemd-cryptenroll --tpm2-device=auto --tpm2-pcrlock= \
          --tpm2-pcrs="$pcrs" --unlock-key-file="$key_file" "$dev" \
          || problem "$name: systemd-cryptenroll on $dev failed (its error is above)"
      done
      stop_on_problems "not every volume is bound to the TPM; no key slot was removed"
      if [ "$waiting" = 1 ] || [ ! -f "$key_file" ]; then
        exit 0
      fi

      # ---- 2. check ----
      for pair in "$@"; do
        name="''${pair%%=*}"
        dev="''${pair#*=}"
        if ! read_slots "$dev" || ! key_slot "$dev"; then
          problem "$name: the key slots of $dev were not read"
        elif [ "$tpm" = - ]; then
          problem "$name: no TPM slot on $dev after binding"
        elif [ -z "$(besides "$other" "$slot")" ]; then
          problem "$name: no recovery slot on $dev (TPM slot $tpm, first-boot key slot ''${slot:-none}); add one, then restart tpm-auto-enroll: cryptsetup luksAddKey --key-file $key_file $dev"
        fi
      done
      stop_on_problems "the first-boot key stays in place; no key slot was removed"

      # ---- 3. switch ----
      # Leave the first-boot profile behind: clear the boot-entry override so the
      # next boot uses the clean default profile (a key file in the crypttab keeps
      # the TPM from being used). Prefer removing the override entirely so later
      # nixos-rebuilds aren't pinned to a stale generation; fall back to pinning
      # the newest clean (non-specialisation) entry if that is rejected.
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
            bootctl set-default "$base" \
              || problem "bootctl set-default $base failed (its error is above): the firstboot entry stays the boot default" ;;
          *)
            # lanzaboote installs UKIs under /boot/EFI/Linux, not .conf entries.
            problem "bootctl set-default \"\" failed ($err) and there is no clean entry under /boot/loader/entries to pin (glob gave '$base'): the firstboot entry stays the boot default" ;;
        esac
        stop_on_problems "every volume is bound; the first-boot key and its slots stay, so the next boot is still unattended"
        echo "Boot default pinned to $base."
      fi

      # ---- 4. remove ----
      for pair in "$@"; do
        name="''${pair%%=*}"
        dev="''${pair#*=}"
        if ! key_slot "$dev"; then
          problem "$name: $key_file could not be tried on $dev"
          continue
        fi
        if [ -z "$slot" ]; then
          continue   # removed by a run that was interrupted
        fi
        echo "==> Removing the first-boot key's slot $slot from $name ($dev)"
        if ! cryptsetup luksRemoveKey --batch-mode "$dev" "$key_file"; then
          problem "$name: cryptsetup luksRemoveKey $dev $key_file failed (its error is above)"
        elif ! key_slot "$dev"; then
          problem "$name: $key_file could not be tried on $dev after its slot was removed"
        elif [ -n "$slot" ]; then
          problem "$name: $key_file still opens slot $slot of $dev"
        fi
      done
      stop_on_problems "every volume is bound; $key_file is kept so that a restart of tpm-auto-enroll can finish"

      # ---- 5. wipe ----
      # FAT writes in place, so the zeros land on the key's own cluster; the trim
      # is for what a flash device kept elsewhere. Neither is what protects the
      # volumes: the key opens nothing since step 4. So a failed trim is a warning.
      size="$(stat -c %s "$key_file")"
      if [ "$size" -gt 0 ]; then
        dd if=/dev/zero of="$key_file" bs="$size" count=1 conv=notrunc,fsync status=none
      fi
      esp="$(findmnt -n -o TARGET --target "$key_file")"
      rm "$key_file"
      sync -f "$esp"
      trimmed="$esp trimmed"
      if ! err="$(fstrim "$esp" 2>&1)"; then
        echo "WARNING: fstrim $esp failed: $err" >&2
        trimmed="$esp NOT trimmed ($err)"
      fi
      echo "First-boot key retired: its slot removed from every volume, $key_file overwritten and deleted, $trimmed."
    '';
  };

  consoleBanner = import ./console-banner.nix { inherit pkgs luksSlots; keyFile = cfg.firstBootKeyFile; };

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
        Path on the (unencrypted) FAT ESP where the installer leaves the
        first-boot key. The initrd mounts the ESP and uses it to unlock unattended
        from the very first boot; once the TPM is bound, tpm-auto-enroll removes
        this key's slot from every volume and wipes the file. It is not the
        recovery passphrase, and it never enters the Nix store or the signed UKI
        (unlike boot.initrd.secrets).

        Must be an all-UPPERCASE 8.3 name: the initrd's vfat driver reads only the
        short directory entry, and FAT stores anything else (lowercase / long /
        dot-prefixed) solely as a long-filename entry the initrd may not resolve.
      '';
    };
  };

  config = lib.mkMerge [
    # Always expose the enrollment tool so it can be re-run manually (and tested),
    # independent of whether this host actually has TPM-unlocked devices.
    { environment.systemPackages = [ tpmAutoEnroll luksSlots ]; }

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
      # that override once every volume is bound, before it removes the key.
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
          # Add only the key file to each device (device/opts inherited). With a
          # key file configured, systemd-cryptsetup takes the file for a TPM-sealed
          # blob, fails on that, then uses it as the key: this profile opens a
          # volume through the file whether or not the TPM is bound, never through
          # the TPM.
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
          # Each step tries a key against argon2 slots, up to ~10 s per volume and
          # step (estimate, 6 volumes). Killed midway, the next run resumes.
          TimeoutStartSec = "15min";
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
      # banner until Secure Boot is enforcing, every volume holds the recovery
      # slot and one TPM slot and no other, and the first-boot key is gone. Mask
      # it only if you deliberately accept that risk.
      systemd.services.tpm-unlock-status = {
        description = "Assert LUKS reached the TPM + Secure Boot secured end-state";
        wantedBy = [ "multi-user.target" ];
        after = [ "tpm-auto-enroll.service" ];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
        };
        path = [ pkgs.cryptsetup luksSlots ];
        script = ''
          sb=/sys/firmware/efi/efivars/SecureBoot-8be4df61-93ca-11d2-aa0d-00e098032b8c
          missing=""
          if ! { [ -e "$sb" ] && [ "$(${pkgs.coreutils}/bin/od -An -tu1 -j4 "$sb" | tr -d '[:space:]')" = 1 ]; }; then
            missing="$missing\n  - Secure Boot is NOT enforcing (put the firmware in setup mode so keys can enroll, then reboot)."
          fi
          if [ -f "${cfg.firstBootKeyFile}" ]; then
            missing="$missing\n  - the cleartext first-boot key ${cfg.firstBootKeyFile} is STILL on the ESP."
          fi
          for pair in ${deviceArgs}; do
            name="''${pair%%=*}" dev="''${pair#*=}"
            if ! line=$(phylactery-luks-slots "$dev"); then
              missing="$missing\n  - $name ($dev): the LUKS header was not read (error above)."
              continue
            fi
            read -r class tpm other <<<"$line"
            case "$class" in
              recovery_and_tpm) ;;
              no_tpm) missing="$missing\n  - $name ($dev) is NOT bound to the TPM." ;;
              no_recovery) missing="$missing\n  - $name ($dev) has NO RECOVERY SLOT: only the TPM opens it (slot $tpm). Add one: systemd-cryptenroll --unlock-tpm2-device=auto --password $dev" ;;
              extra_slot) missing="$missing\n  - $name ($dev) has an EXTRA KEY SLOT besides recovery and TPM (TPM slots $tpm, other slots $other): docs/key-slots.md." ;;
              *) missing="$missing\n  - $name ($dev): phylactery-luks-slots gave an unknown class '$class'." ;;
            esac
          done

          if [ -z "$missing" ]; then
            echo "LUKS secured: Secure Boot enforcing, every volume holds the recovery slot and the TPM slot and no other, first-boot key gone."
            exit 0
          fi

          echo "############################################################" >&2
          echo "## INSECURE: the disk unlock is NOT in its secured state  ##" >&2
          echo "############################################################" >&2
          printf '%b\n' "$missing" >&2
          if [ -f "${cfg.firstBootKeyFile}" ]; then
            echo "The system still boots unattended via the cleartext ESP key. Reach the" >&2
            echo "secure end-state so tpm-auto-enroll can bind the TPM and retire that key." >&2
          fi
          echo "See docs/install-enrollment-flow.md and docs/key-slots.md." >&2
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
        path = [ pkgs.cryptsetup ];
        script = "${consoleBanner}/bin/phylactery-console-banner ${deviceArgs}";
      };
    })
  ];
}
