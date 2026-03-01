# Declarative TPM-based LUKS unlock with automatic enrollment
{ config, lib, pkgs, ... }:

{
  options.tpm-unlock = {
    devices = lib.mkOption {
      type = lib.types.attrsOf lib.types.str;
      default = {};
      description = "Map of LUKS device names to their block device paths for TPM enrollment";
      example = { sys-crypt = "/dev/disk/by-partlabel/sys"; };
    };
  };

  config = lib.mkIf (config.tpm-unlock.devices != {}) {
    # systemd initrd for TPM unlock
    boot.initrd = {
      systemd.enable = true;
      availableKernelModules = [ "tpm_tis" "tpm_crb" ];
      
      luks.devices = lib.mapAttrs (name: device: {
        device = device;
        # TPM unlock - systemd will prompt for password if TPM fails
        crypttabExtraOpts = [ "tpm2-device=auto" "token-timeout=10" ];
        allowDiscards = true;
      }) config.tpm-unlock.devices;
    };

    # TPM2 support
    security.tpm2 = {
      enable = true;
      pkcs11.enable = true;
      tctiEnvironment.enable = true;
    };

    environment.systemPackages = with pkgs; [
      tpm2-tools
      # Helper script to enroll TPM keys (run manually if needed)
      (writeShellScriptBin "tpm-enroll" ''
        set -euo pipefail
        echo "TPM enrollment for LUKS devices"
        echo "You will be prompted for the existing LUKS password for each device."
        echo ""
        
        # Check if --force flag is passed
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
                --tpm2-pcrs=0+7 \
                ${device}
            else
              echo "==> TPM already enrolled for ${name} (use --force to re-enroll)"
            fi
          else
            echo "==> Enrolling TPM key for ${name} (${device})"
            ${systemd}/bin/systemd-cryptenroll \
              --tpm2-device=auto \
              --tpm2-pcrs=0+7 \
              ${device}
          fi
        '') config.tpm-unlock.devices)}
        echo ""
        echo "Done! Reboot to test automatic TPM unlock."
      '')
    ];

    # Auto-enroll TPM on boot if password file exists
    # Keeps password file until Secure Boot is enabled and TPM is enrolled
    systemd.services.tpm-auto-enroll = {
      description = "Auto-enroll TPM keys for LUKS";
      wantedBy = [ "multi-user.target" ];
      after = [ "local-fs.target" ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
      };
      script = let
        passFile = "/boot/.luks-firstboot-pass";
      in ''
        set -euo pipefail
        
        # Check if first-boot password file exists
        if [ ! -f ${passFile} ]; then
          echo "No password file at ${passFile}, skipping"
          exit 0
        fi
        
        # Check if TPM is available
        if [ ! -e /dev/tpm0 ]; then
          echo "No TPM device found, skipping"
          exit 0
        fi
        
        # Check Secure Boot status
        SB_ENABLED=false
        if ${pkgs.sbctl}/bin/sbctl status 2>/dev/null | grep -q "Secure Boot.*enabled"; then
          SB_ENABLED=true
          echo "Secure Boot is ENABLED"
        else
          echo "Secure Boot is DISABLED"
        fi
        
        echo "Enrolling/re-enrolling TPM keys..."
        
        ${lib.concatStringsSep "\n" (lib.mapAttrsToList (name: device: ''
          if ${pkgs.cryptsetup}/bin/cryptsetup luksDump ${device} | grep -q "tpm2"; then
            echo "==> Wiping and re-enrolling TPM for ${name}"
            ${pkgs.systemd}/bin/systemd-cryptenroll \
              --wipe-slot=tpm2 \
              --tpm2-device=auto \
              --tpm2-pcrs=0+7 \
              --unlock-key-file=${passFile} \
              ${device}
          else
            echo "==> Enrolling TPM for ${name}"
            ${pkgs.systemd}/bin/systemd-cryptenroll \
              --tpm2-device=auto \
              --tpm2-pcrs=0+7 \
              --unlock-key-file=${passFile} \
              ${device}
          fi
        '') config.tpm-unlock.devices)}
        
        # Only remove password file if Secure Boot is enabled
        if [ "$SB_ENABLED" = true ]; then
          echo "Secure Boot enabled - removing password file"
          rm -f ${passFile}
          echo "TPM enrollment complete! System will auto-unlock on next boot."
        else
          echo ""
          echo "WARNING: Secure Boot is not enabled yet!"
          echo "Password file kept at ${passFile}"
          echo ""
          echo "Next steps:"
          echo "  1. Enable Secure Boot in VM/BIOS settings"
          echo "  2. Reboot - TPM will auto-re-enroll with correct PCR values"
        fi
      '';
    };
  };
}
