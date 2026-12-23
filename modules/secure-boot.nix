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

        efivars=/sys/firmware/efi/efivars
        if [ ! -d /sys/firmware/efi ]; then
          # BIOS boot (the plain VM checks): there is no firmware to enroll into.
          echo "Not booted via UEFI (no /sys/firmware/efi), skipping enrollment"
          exit 0
        fi

        # Check if Secure Boot is already active by reading the EFI variable
        # directly (1 = enforcing); robust against tool output formatting.
        # An unreadable variable stops the unit with od's error (set -e).
        sb_var=$efivars/SecureBoot-8be4df61-93ca-11d2-aa0d-00e098032b8c
        sb=""
        if [ -e "$sb_var" ]; then
          sb="$(od -An -tu1 -j4 "$sb_var" | tr -d '[:space:]')"
        fi
        setup_var=$efivars/SetupMode-8be4df61-93ca-11d2-aa0d-00e098032b8c
        setup=""
        if [ -e "$setup_var" ]; then
          setup="$(od -An -tu1 -j4 "$setup_var" | tr -d '[:space:]')"
        fi
        # Both 1: phylactery-sb-rekey deleted the platform key in this boot. The firmware
        # takes new keys then, and SecureBoot goes on reading 1 until the next start.
        if [ "$sb" = "1" ] && [ "$setup" != "1" ]; then
          echo "Secure Boot already enabled, skipping enrollment"
          exit 0
        fi

        # Check if keys exist
        if [ ! -d /var/lib/sbctl/keys ]; then
          echo "No Secure Boot keys found, skipping enrollment"
          exit 0
        fi

        # UEFI boot without a readable SetupMode variable: efivarfs is missing
        # or broken, and sbctl could not write the keys either.
        if [ ! -r "$setup_var" ]; then
          echo "Cannot read $setup_var (efivarfs not mounted or not readable); keys not enrolled" >&2
          exit 1
        fi

        # The kernel marks efivarfs files immutable so nothing deletes them by
        # accident; sbctl then fails with "File is immutable ... chattr -i".
        # Real firmware ships KEK/db/dbx pre-populated (vendor + Microsoft), so
        # on bare metal this bites every time; the VM tests never saw it.
        for v in PK-8be4df61-93ca-11d2-aa0d-00e098032b8c \
                 KEK-8be4df61-93ca-11d2-aa0d-00e098032b8c \
                 db-d719b2cb-3d3a-4596-a3bc-dad00e67656f \
                 dbx-d719b2cb-3d3a-4596-a3bc-dad00e67656f; do
          f=$efivars/$v
          if [ -e "$f" ]; then
            ${pkgs.e2fsprogs}/bin/chattr -i "$f" || {
              echo "chattr -i $f failed (error above); sbctl cannot write this variable" >&2
              exit 1
            }
          fi
        done

        echo "Enrolling Secure Boot keys into firmware (${enrollFlag})..."
        # sbctl's own output is printed LAST: phylactery-status classifies the
        # cause from the unit's last journal line (status/phylactery_status/unlock.py).
        rc=0
        out="$(${pkgs.sbctl}/bin/sbctl enroll-keys ${enrollFlag} 2>&1)" || rc=$?
        if [ "$rc" != 0 ]; then
          echo "sbctl enroll-keys ${enrollFlag} failed with exit $rc. Its output:" >&2
          printf '%s\n' "$out" >&2
          exit 1
        fi
        printf '%s\n' "$out"

        echo "Secure Boot keys enrolled successfully!"
        echo "Reboot to activate Secure Boot"
      '';
    };

    # Include sbctl for key management
    environment.systemPackages = [ pkgs.sbctl ];
  };
}
