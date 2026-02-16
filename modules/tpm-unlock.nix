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
        crypttabExtraOpts = [ "tpm2-device=auto" "token-timeout=10" ];
      }) config.tpm-unlock.devices;
    };

    # TPM2 support
    security.tpm2 = {
      enable = true;
      pkcs11.enable = true;
      tctiEnvironment.enable = true;
    };

    environment.systemPackages = [ pkgs.tpm2-tools ];

    # Auto-enroll TPM keys on boot if not already enrolled
    systemd.services.tpm-auto-enroll = {
      description = "Auto-enroll TPM keys for LUKS devices";
      wantedBy = [ "multi-user.target" ];
      after = [ "systemd-cryptsetup@.service" ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
      };
      script = let
        enrollScript = lib.concatStringsSep "\n" (lib.mapAttrsToList (name: device: ''
          # Check if TPM token already exists
          if ! ${pkgs.cryptsetup}/bin/cryptsetup luksDump ${device} | grep -q "tpm2"; then
            echo "Enrolling TPM key for ${name} (${device})"
            ${pkgs.systemd}/bin/systemd-cryptenroll \
              --tpm2-device=auto \
              --tpm2-pcrs=0+7 \
              ${device} || echo "Failed to enroll ${name} - may need manual passphrase"
          else
            echo "TPM already enrolled for ${name}"
          fi
        '') config.tpm-unlock.devices);
      in ''
        set -euo pipefail
        ${enrollScript}
      '';
    };
  };
}
