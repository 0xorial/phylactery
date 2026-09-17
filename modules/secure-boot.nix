# Declarative Secure Boot setup with lanzaboote
{ config, lib, pkgs, ... }:

let
  # `--microsoft` enrolls MS keys too; otherwise enroll only our keys (sbctl
  # gates the custom-only path behind this deliberately scary flag name).
  enrollFlag = if config.secure-boot.enrollMicrosoftKeys
    then "--microsoft"
    else "--yes-this-might-brick-my-machine";
in
{
  options.secure-boot.enrollMicrosoftKeys = lib.mkEnableOption ''
    enrolling Microsoft's Secure Boot keys alongside the local keys.
    Leave this off (default) so only locally-signed binaries are trusted, which
    keeps PCR7 meaningful (a Microsoft-signed bootloader/kernel can't be used to
    unlock the disk). Enable it only for hardware whose option ROMs (some
    discrete GPUs / NICs) are Microsoft-signed and won't initialise otherwise'';

  config = {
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

        # Check if Secure Boot is already active by reading the EFI variable
        # directly (1 = enforcing); robust against tool output formatting.
        sb_var=/sys/firmware/efi/efivars/SecureBoot-8be4df61-93ca-11d2-aa0d-00e098032b8c
        if [ "$(od -An -tu1 -j4 "$sb_var" 2>/dev/null | tr -d '[:space:]')" = "1" ]; then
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

        # The kernel marks efivarfs files immutable so nothing deletes them by
        # accident; sbctl then fails with "File is immutable ... chattr -i".
        # Real firmware ships KEK/db/dbx pre-populated (vendor + Microsoft), so
        # on bare metal this bites every time; the VM tests never saw it.
        for v in PK-8be4df61-93ca-11d2-aa0d-00e098032b8c \
                 KEK-8be4df61-93ca-11d2-aa0d-00e098032b8c \
                 db-d719b2cb-3d3a-4596-a3bc-dad00e67656f \
                 dbx-d719b2cb-3d3a-4596-a3bc-dad00e67656f; do
          f=/sys/firmware/efi/efivars/$v
          [ -e "$f" ] && ${pkgs.e2fsprogs}/bin/chattr -i "$f" 2>/dev/null || true
        done

        echo "Enrolling Secure Boot keys into firmware (${enrollFlag})..."
        ${pkgs.sbctl}/bin/sbctl enroll-keys ${enrollFlag} 2>&1 || {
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
  };
}
