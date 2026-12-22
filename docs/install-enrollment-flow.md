# Installation and enrollment flow

## Boot-by-boot timeline

| Boot # | What runs | Boot entry | Secure Boot | `/boot/LUKSKEY.BIN` | TPM token | What happens this boot |
|--------|-----------|------------|-------------|---------------------|-----------|------------------------|
| **0** | Installer ISO | — | setup mode (required) | — | — | Installer: disko with a first-boot key, add the recovery passphrase to every volume, `nixos-install`, stage the first-boot key on the ESP, set default to `firstboot`, export ZFS pool, reboot to disk. |
| **1** | Installed system (first disk boot) | **`firstboot`** | **not enforcing yet** | present | none | Unlocks via ESP key (no prompt). SB keys written to firmware. TPM bind skipped (SB off). `tpm-unlock-status` **FAILS** — expected. |
| **2** | Installed system | **`firstboot`** | **enforcing** (keys took effect on boot 1) | present | none until end of boot | Unlocks via ESP key. The volume list signed and written to the ESP, TPM bound, boot default cleared, the first-boot key's slot removed from every volume, `LUKSKEY.BIN` wiped. `tpm-unlock-status` should **pass**. |
| **3+** | Installed system | **default** | enforcing | **gone** | bound | TPM-only unlock (no prompt); every volume checked against the list. Done. |

### How to tell which boot you are on

- **Serial / UKI stub:** `Secure Boot is not active!` → boot 1 (or SB enrollment
  failed). `Secure Boot is enabled` → boot 2+.
- **Boot menu:** if TPM is not bound yet, pick **`…-firstboot`**. After bind, let
  it default to plain **`Generation N`** (no `-firstboot` suffix).
- **`tpm-unlock-status`:** FAILED on boot 1 is normal. FAILED later:
  `journalctl -u tpm-unlock-status` names the cause: a volume without a TPM slot, an
  extra key slot, no recovery slot, volumes that this boot did not check, or no record
  that the recovery passphrase was never on the ESP ([key-slots.md](key-slots.md)). When
  the enrollment did not complete: `journalctl -u secureboot-enroll -u tpm-auto-enroll`.

### User actions required

| When | Action |
|------|--------|
| Install time | Secure Boot in setup mode. Pick host and disks. Save the recovery passphrase: it is shown once and stored nowhere. |
| After install | Type the last 4 characters of the recovery passphrase; the installer then reboots. |
| Boot 1 → 2 | Reboot once. |
| Boot 2 → 3 | Reboot once after `tpm-unlock-status` passes. |
| Boot menu before TPM bind | Choose the `-firstboot` entry. |

---

## Related docs

- **`docs/key-slots.md`** — the three keys and their slots, the states and their
  remedies, replacing the passphrase on an install made before #13.
- **`docs/technical-challenges.md`** — implementation details, troubleshooting
  (profiles, crypttab, UTM, ZFS, cache, OOM, etc.).
