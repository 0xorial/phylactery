# Declarative TPM-based LUKS unlock with automatic enrollment
{ config, lib, pkgs, ... }:

let
  cfg = config.tpm-unlock;

  # The first-boot enrollment state machine, as a standalone (testable) tool.
  # Usage: tpm-auto-enroll NAME=DEVICE [NAME=DEVICE...]
  #   env: PASS_FILE (default /boot/.luks-firstboot-pass), PCRS (default cfg.pcrs)
  # It only binds the LUKS key to the TPM once Secure Boot is actually enforcing,
  # so the key can never be released on an untrusted boot chain.
  tpmAutoEnroll = pkgs.writeShellApplication {
    name = "tpm-auto-enroll";
    runtimeInputs = with pkgs; [ cryptsetup systemd coreutils ];
    text = ''
      pass_file="''${PASS_FILE:-/boot/.luks-firstboot-pass}"
      pcrs="''${PCRS:-${cfg.pcrs}}"

      # Read the canonical EFI SecureBoot variable directly (1 = enforcing).
      # Parsing sbctl/bootctl human output is fragile; the efivar is not.
      secure_boot_enabled() {
        local var=/sys/firmware/efi/efivars/SecureBoot-8be4df61-93ca-11d2-aa0d-00e098032b8c
        [ -e "$var" ] || return 1
        [ "$(od -An -tu1 -j4 "$var" 2>/dev/null | tr -d '[:space:]')" = "1" ]
      }

      if [ "$#" -eq 0 ]; then
        echo "usage: tpm-auto-enroll NAME=DEVICE [NAME=DEVICE...]" >&2
        exit 2
      fi

      if [ ! -f "$pass_file" ]; then
        echo "No first-boot password file at $pass_file; nothing to enroll."
        exit 0
      fi

      if [ ! -e /dev/tpm0 ]; then
        echo "No TPM device found; skipping."
        exit 0
      fi

      # Gate on Secure Boot: PCR7 only reflects a trusted boot chain once SB is
      # enforcing. Binding the key with SB off would let it be released on an
      # unprotected boot, defeating the point.
      if ! secure_boot_enabled; then
        echo "Secure Boot is disabled - keeping $pass_file and NOT enrolling the TPM."
        echo "Enable Secure Boot in the firmware, then reboot to finish enrollment."
        exit 0
      fi

      echo "Secure Boot is enabled - enrolling TPM (PCR $pcrs) for LUKS unlock..."
      for pair in "$@"; do
        name="''${pair%%=*}"
        dev="''${pair#*=}"
        if cryptsetup luksDump "$dev" | grep -q tpm2; then
          echo "==> Re-enrolling TPM for $name ($dev)"
          systemd-cryptenroll --wipe-slot=tpm2 --tpm2-device=auto \
            --tpm2-pcrs="$pcrs" --unlock-key-file="$pass_file" "$dev"
        else
          echo "==> Enrolling TPM for $name ($dev)"
          systemd-cryptenroll --tpm2-device=auto \
            --tpm2-pcrs="$pcrs" --unlock-key-file="$pass_file" "$dev"
        fi
      done

      echo "TPM enrollment complete - removing $pass_file"
      rm -f "$pass_file"
      echo "System will auto-unlock on next boot."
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
  };

  config = lib.mkMerge [
    # Always expose the enrollment tool so it can be re-run manually (and tested),
    # independent of whether this host actually has TPM-unlocked devices.
    { environment.systemPackages = [ tpmAutoEnroll ]; }

    (lib.mkIf (cfg.devices != {}) {
      # systemd initrd for TPM unlock (enableTpm2 required so initrd can use TPM to unlock)
      boot.initrd = {
        systemd = {
          enable = true;
          tpm2.enable = true;
        };
        availableKernelModules = [ "tpm_tis" "tpm_crb" ];

        luks.devices = lib.mapAttrs (name: device: {
          device = device;
          # TPM unlock - systemd will prompt for password if TPM fails
          crypttabExtraOpts = [ "tpm2-device=auto" "token-timeout=10" ];
          allowDiscards = true;
        }) cfg.devices;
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
                  --tpm2-pcrs=${cfg.pcrs} \
                  ${device}
              else
                echo "==> TPM already enrolled for ${name} (use --force to re-enroll)"
              fi
            else
              echo "==> Enrolling TPM key for ${name} (${device})"
              ${systemd}/bin/systemd-cryptenroll \
                --tpm2-device=auto \
                --tpm2-pcrs=${cfg.pcrs} \
                ${device}
            fi
          '') cfg.devices)}
          echo ""
          echo "Done! Reboot to test automatic TPM unlock."
        '')
      ];

      # Auto-enroll TPM on first boot once Secure Boot is enabled; keeps the
      # first-boot password file until then (see tpm-auto-enroll above).
      systemd.services.tpm-auto-enroll = {
        description = "Auto-enroll TPM keys for LUKS";
        wantedBy = [ "multi-user.target" ];
        after = [ "local-fs.target" ];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
        };
        environment.PASS_FILE = "/boot/.luks-firstboot-pass";
        script = "${tpmAutoEnroll}/bin/tpm-auto-enroll ${deviceArgs}";
      };
    })
  ];
}
