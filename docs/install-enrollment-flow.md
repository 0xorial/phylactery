# Installation and enrollment flow

## Intended behaviour

### 1) Boot from ISO (install session)

- Run installer: partition (disko), create LUKS with a **known temporary password**, install NixOS.
- Optionally: **enroll Secure Boot keys into the BIOS** in this same session (so the firmware has our keys before we ever boot from disk). *Not yet implemented; see below.*
- LUKS is in place with that temporary password (functional equivalent of "empty passphrase" for one-time use).
- Copy the temporary password to `/boot/.luks-firstboot-pass` for use on first boot from disk.
- Reboot; next boot should be from disk (efibootmgr BootNext).

### 2) First boot from disk (2nd boot overall)

- User enters LUKS password (the temp password).
- **Secure Boot:** If keys are not yet in the BIOS, create them and enroll (activation script + `secureboot-enroll` service). User should enable Secure Boot in BIOS if not already.
- **TPM:**
  - **If Secure Boot is disabled** → do **not** enroll TPM. Tell the user: "Enable Secure Boot in BIOS, then reboot."
  - **If Secure Boot is enabled** → enroll TPM (PCR7) for LUKS using the password file, then remove the password file. Later boots auto-unlock via TPM.

So: LUKS has a temp password; SB keys are created and enrolled on first boot from disk; TPM is enrolled only when Secure Boot is already enabled.

---

## Current implementation

| Step | Behaviour |
|------|-----------|
| **From ISO** | Install only. LUKS with `nixos-temp-password`. Password copied to `/boot/.luks-firstboot-pass`. SB keys are **not** enrolled from ISO (would require sbctl on ISO + creating keys on installed root + signing ESP + enroll). |
| **1st boot from disk** | 1) User enters LUKS password. 2) Activation creates `/var/lib/sbctl/keys` if missing. 3) `secureboot-enroll` enrolls those keys into the BIOS. 4) `tpm-auto-enroll`: **if Secure Boot is disabled** → do not enroll TPM, tell user to enable SB and reboot; **if Secure Boot is enabled** → enroll TPM (PCR7), remove password file. |

---

## Summary

- **LUKS:** Temporary password during install; same password in `/boot/.luks-firstboot-pass` for one-time TPM enrollment.
- **Secure Boot:** Keys are created and enrolled on **first boot from disk** (not from ISO).
- **TPM:** Enrolled only when Secure Boot is enabled; otherwise user is told to enable SB and reboot.
