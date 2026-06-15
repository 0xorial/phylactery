# Installation and enrollment flow

The whole lifecycle is **unattended** - no human ever types a passphrase on a
healthy machine. A strong random key is generated at install time; it is the
LUKS keyslot (and the recovery passphrase) and the first-boot key, and it is
retired into the TPM once Secure Boot is enforcing.

## Intended behaviour

### 1) Boot from ISO (install session)

- Run installer: partition (disko), create LUKS with a **strong random key**, install NixOS.
- Stage that key on the (unencrypted) ESP as `/boot/LUKSKEY.BIN` so the initrd can
  read it on first boot. It is shown once as the **recovery passphrase** - write it down.
- Select the **`firstboot` profile** as the boot default (`bootctl set-default`)
  so the next boot uses the key-file crypttab, not the clean default profile.
- Reboot; next boot is from disk.

### 2) First boot from disk (2nd boot overall) - UNATTENDED

- The machine boots the **`firstboot` profile**: its initrd mounts the ESP
  read-only and unlocks every LUKS volume with `/boot/LUKSKEY.BIN` - no prompt
  (`modules/tpm-unlock.nix`).
- **Secure Boot:** if keys are not yet in the firmware, create and enroll them
  (activation script + `secureboot-enroll` service). Enable Secure Boot in the
  firmware if it is not already on.
- **TPM (`tpm-auto-enroll`):**
  - **Secure Boot disabled** → do **not** bind the TPM; keep `LUKSKEY.BIN` and
    the `firstboot` default. The machine still boots unattended via that key.
    Tells the user to enable SB and reboot.
  - **Secure Boot enabled** → bind the key to the TPM (PCR7), **wipe
    `/boot/LUKSKEY.BIN`**, and **clear the `firstboot` boot-entry override** so
    the next boot falls back to the clean default profile.

### 3) Every later boot - UNATTENDED

- The default (clean) profile boots: no `LUKSKEY.BIN`, no key file in the
  crypttab, so the initrd releases the key from the TPM (PCR7).
- The passphrase keyslot (the recovery key from step 1) stays as the only manual fallback.

---

## Two boot profiles (and why the steady state must be clean)

A `keyFile=` entry in the same crypttab line as `tpm2-device=auto` **breaks**
systemd-cryptsetup's TPM2 unseal - it returns `Invalid argument` whenever a key
file is configured, even after the file is deleted. So the key-file path can only
ever be used *before* the TPM is bound; the steady state must be a clean,
TPM-only crypttab. That is why `modules/tpm-unlock.nix` ships two profiles:

- **Default profile (steady state):** clean crypttab, `tpm2-device=auto` only, no
  key file. Unlocks via the TPM (PCR7).
- **`firstboot` specialisation:** the default profile *plus* the ESP key file and
  an initrd ESP mount, used only for the unattended boots before any TPM token
  exists. The installer makes it the boot default; `tpm-auto-enroll` clears that
  override after binding the TPM and wiping the key, so it is never used again.

## Why a key file on the ESP (and not `boot.initrd.secrets`)

`boot.initrd.secrets` bakes the key into the Nix store and the signed UKI, so it
could never be truly "wiped on first boot", and lanzaboote is removing it. The
ESP key file lives only on the ESP: deleting it genuinely removes the cleartext
key. The filename is an uppercase 8.3 name so the initrd's vfat driver reads it
from the short directory entry (FAT stores long/lowercase/dotted names only as a
long-filename entry the initrd may not resolve).

---

## Safety invariants (tested)

- TPM is bound **only** when Secure Boot is enforcing - never on an untrusted
  boot chain (`checks.secureboot-enroll`, `checks.tpm-enroll-guard`).
- PCR7 binding survives kernel updates but rejects a tampered/disabled SB state
  (`checks.secureboot`, `checks.secureboot-tamper`).
- The full unattended lifecycle - ESP-key first boot → TPM bind + key wipe →
  TPM-only boot - is exercised end to end (`checks.disk-encryption-lifecycle`).
