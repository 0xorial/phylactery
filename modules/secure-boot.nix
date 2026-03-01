# Declarative Secure Boot setup with lanzaboote
{ config, lib, pkgs, ... }:

{
  # Lanzaboote handles signing automatically
  boot.loader.systemd-boot.enable = lib.mkForce false;
  boot.lanzaboote = {
    enable = true;
    pkiBundle = "/var/lib/sbctl";  # sbctl's default location
  };
  boot.loader.efi.canTouchEfiVariables = true;

  # Auto-create and enroll secure boot keys on first boot if missing
  system.activationScripts.secureboot-keys = lib.stringAfter [ "users" ] ''
    if [ ! -d /var/lib/sbctl/keys ]; then
      echo "Creating Secure Boot keys..."
      ${pkgs.sbctl}/bin/sbctl create-keys
    fi
  '';

  # Service to enroll keys into firmware (runs once after keys are created)
  systemd.services.secureboot-enroll = {
    description = "Enroll Secure Boot keys into firmware";
    wantedBy = [ "multi-user.target" ];
    after = [ "local-fs.target" ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
    };
    # Only run if keys exist but aren't enrolled yet
    script = ''
      set -euo pipefail
      
      # Check if Secure Boot is already active
      if ${pkgs.sbctl}/bin/sbctl status 2>/dev/null | grep -q "Secure Boot.*enabled"; then
        echo "Secure Boot already enabled, skipping enrollment"
        exit 0
      fi
      
      # Check if keys exist
      if [ ! -d /var/lib/sbctl/keys ]; then
        echo "No Secure Boot keys found, skipping enrollment"
        exit 0
      fi
      
      # Check if we're in setup mode (can enroll keys)
      if ! [ -f /sys/firmware/efi/efivars/SetupMode-* ] 2>/dev/null; then
        echo "EFI variables not accessible, skipping enrollment"
        exit 0
      fi
      
      # Try to enroll keys (include Microsoft keys for compatibility)
      echo "Enrolling Secure Boot keys into firmware..."
      ${pkgs.sbctl}/bin/sbctl enroll-keys --microsoft 2>&1 || {
        echo "Key enrollment failed - firmware may not support custom keys"
        echo "You may need to enroll keys manually via UEFI setup menu"
        exit 0
      }
      
      echo "Secure Boot keys enrolled successfully!"
      echo "Reboot to activate Secure Boot"
    '';
  };

  # Include sbctl for key management
  environment.systemPackages = [ pkgs.sbctl ];
}

