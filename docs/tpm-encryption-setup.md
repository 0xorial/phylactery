# TPM Encryption Setup

This document summarizes the implementation of LUKS encryption with TPM auto-unlock and Secure Boot (Lanzaboote) for the terra and luna hosts.

## Overview

The setup provides:
- Full disk encryption (LUKS) for all partitions except boot
- Automatic unlock via TPM2 on boot (no password required)
- Secure Boot via Lanzaboote (signs kernel and initrd)
- Fallback to password prompt if TPM unlock fails

## Architecture

```
Boot Flow:
UEFI → Lanzaboote (signed) → Linux Kernel → systemd initrd → TPM2 unlock → LUKS open → Mount root
                                                    ↓ (if TPM fails)
                                              Password prompt
```

## Files Changed

### Disk Configuration

**`hosts/terra/disko.nix`** - Added LUKS encryption:
- `sys` partition: 10G, LUKS → ext4, mounted at `/`
- `data1` partition: LUKS → ZFS pool "tank"
- `data2` partition: LUKS → ZFS pool "tank" (mirror)

**`hosts/luna/disko.nix`** - Added `passwordFile` for nixos-anywhere:
- `sys` partition: LUKS → ext4
- `store` partition: LUKS → ZFS

### TPM Unlock Module

**`modules/tpm-unlock.nix`**:
- Enables systemd initrd (`boot.initrd.systemd.enable = true`)
- Configures LUKS devices with `tpm2-device=auto` and `token-timeout=10`
- Adds TPM kernel modules (`tpm_tis`, `tpm_crb`)
- Includes `tpm-enroll` helper script for manual enrollment

### Secure Boot Module

**`modules/secure-boot.nix`**:
- Disables systemd-boot, enables Lanzaboote
- Sets PKI bundle location to `/var/lib/sbctl`
- Auto-creates secure boot keys via `sbctl create-keys`

### Deploy Script

**`deploy.sh`** - Added TPM enrollment after install:
1. Runs nixos-anywhere with `--phases "kexec,disko,install"` (skips reboot)
2. Unmounts `/mnt` and exports ZFS pools
3. Closes LUKS devices
4. Enrolls TPM keys using `systemd-cryptenroll`
5. Reboots

## Problems Encountered and Solutions

### 1. Lanzaboote Rust Build Failure

**Error:**
```
do not know how to unpack source archive /nix/store/...-unknown
```

**Cause:** Pinned lanzaboote v0.4.1 had outdated rust-overlay.

**Solution:** Updated to latest lanzaboote in `flake.nix`:
```nix
lanzaboote.url = "github:nix-community/lanzaboote";  # removed version pin
```

### 2. Secure Boot Keys Location Mismatch

**Error:**
```
Failed to read public key from /etc/secureboot/keys/db/db.pem: No such file or directory
```

**Cause:** `sbctl create-keys` creates keys in `/var/lib/sbctl/`, but lanzaboote was configured to look in `/etc/secureboot/`.

**Solution:** Changed `pkiBundle` in `secure-boot.nix`:
```nix
boot.lanzaboote.pkiBundle = "/var/lib/sbctl";
```

### 3. TPM Enrollment "Operation not permitted"

**Error:**
```
Unlocking via keyfile failed: Operation not permitted
```

**Cause:** LUKS devices were still open/mounted after nixos-anywhere install.

**Solution:** Added unmount/close steps before enrollment in `deploy.sh`:
```bash
ssh_target "umount -R /mnt; zpool export -a; true"
ssh_target "cryptsetup close data2-crypt; cryptsetup close data1-crypt; cryptsetup close sys-crypt"
```

### 4. Password Mismatch (Newline Issue)

**Error:**
```
No key available with this passphrase.
```

**Cause:** `echo` adds a trailing newline, but disko reads the password file without it. The LUKS password was created without newline, but enrollment tried with newline.

**Solution:** Use `printf '%s'` instead of `echo` for password files:
```bash
# Wrong (adds newline):
echo 'nixos-temp-password' > /tmp/luks-password

# Correct (no newline):
printf '%s' 'nixos-temp-password' > /tmp/luks-password
```

### 5. Auto-Enroll Service Hanging

**Error:** `tpm-auto-enroll` service stuck waiting for password input.

**Cause:** `systemd-cryptenroll` requires the existing LUKS password interactively; can't be automated without a password file.

**Solution:** Removed auto-enroll service, enrollment now happens in `deploy.sh` using `--unlock-key-file`:
```bash
systemd-cryptenroll --tpm2-device=auto --tpm2-pcrs=0+7 \
  --unlock-key-file=/tmp/luks-enroll-pass /dev/disk/by-partlabel/sys
```

### 6. Duplicate `environment.systemPackages`

**Error:**
```
attribute 'environment.systemPackages' already defined
```

**Cause:** Two separate `environment.systemPackages` declarations in `tpm-unlock.nix`.

**Solution:** Merged into single declaration:
```nix
environment.systemPackages = with pkgs; [
  tpm2-tools
  (writeShellScriptBin "tpm-enroll" ''...'')
];
```

## Boot Warnings (Non-Critical)

1. **`Secure Boot is not active!`** - VM firmware doesn't have Secure Boot enabled. Works on real hardware with Secure Boot enabled in BIOS.

2. **`kernel image not aligned on 64k boundary`** - ARM64 UEFI firmware quirk in UTM. Doesn't affect functionality.

## Testing

To test the full deployment flow:

1. Boot target VM from installer ISO
2. Run `./deploy.sh` from Lima
3. Select host (terra/luna) and disks
4. Wait for install and TPM enrollment
5. System reboots and unlocks automatically

## Manual TPM Enrollment

If needed after install, use the `tpm-enroll` script on the target:
```bash
sudo tpm-enroll
# Enter LUKS password when prompted
```

Or manually:
```bash
systemd-cryptenroll --tpm2-device=auto --tpm2-pcrs=0+7 /dev/disk/by-partlabel/sys
```
