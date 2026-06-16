# Installation and enrollment flow

The whole lifecycle is **unattended** on a healthy machine — no human types a
passphrase at the console. A strong random key is generated at install time; it is
the LUKS keyslot, the recovery passphrase (shown once), and the first-boot ESP key.
Once Secure Boot is enforcing and the TPM is bound, the cleartext ESP key is wiped
and every later boot unlocks via the TPM (PCR7).

---

## What is a "profile"?

A **profile** is a **NixOS specialisation** — not a separate install, not a user
account, not a VM. It is a variant of the *same* installed system with its **own
boot menu entry** and **own signed UKI** (under lanzaboote: `EFI/Linux/*.efi`).

Each profile ships a **different initrd** (early-boot environment). That initrd
decides *how* LUKS volumes unlock:

| Profile | Boot menu label (example) | Initrd unlock method |
|---------|---------------------------|----------------------|
| **`firstboot`** | `Generation 1-firstboot` | Reads `/boot/LUKSKEY.BIN` from the ESP |
| **Default (steady)** | `Generation 1` | TPM only (`tpm2-device=auto`, no key file) |

You need both because a `keyFile=` in the crypttab **permanently breaks** TPM
unseal on that profile (systemd returns `Invalid argument` even after the file
is deleted). So the key-file path exists only in `firstboot`; the long-term
profile never had a key file in its crypttab.

Defined in `modules/tpm-unlock.nix`. The installer sets **`firstboot` as the
boot default**; `tpm-auto-enroll` clears that override after TPM bind so later
boots use the default (steady) entry automatically.

---

## Boot-by-boot timeline

Counting from a cold install. **Do not toggle Secure Boot or reset UEFI variables
in the hypervisor between these boots** — that changes PCR7 and invalidates the
TPM binding (see `docs/technical-challenges.md`).

| Boot # | What runs | Profile | Secure Boot | `/boot/LUKSKEY.BIN` | TPM token | What happens this boot |
|--------|-----------|---------|-------------|---------------------|-----------|------------------------|
| **0** | Installer ISO | — | setup mode (required) | — | — | `installer.sh`: disko, `nixos-install`, stage key on ESP, set boot default to `firstboot`, export ZFS pool, reboot to disk. |
| **1** | Installed system (first disk boot) | **`firstboot`** | **not enforcing yet** | present | none | Initrd unlocks via ESP key (no prompt). `secureboot-enroll` writes SB keys into firmware. `tpm-auto-enroll` **skips** bind (SB off). `tpm-unlock-status` **FAILS** — expected. |
| **2** | Installed system | **`firstboot`** | **enforcing** (keys took effect on boot 1) | present | none until end of boot | Still unlocks via ESP key. `tpm-auto-enroll` **binds PCR7**, **wipes** `LUKSKEY.BIN`, clears boot default → steady profile. `tpm-unlock-status` should **pass**. |
| **3+** | Installed system | **default (steady)** | enforcing | **gone** | bound | Initrd TPM-only unlock (no prompt). Steady state reached. |

### How to tell which boot you are on

- **Serial / UKI stub:** `Secure Boot is not active!` → boot 1 (or SB enrollment
  failed). `Secure Boot is enabled` → boot 2+.
- **Boot menu:** if TPM is not bound yet, pick **`…-firstboot`**. After bind, let
  it default to plain **`Generation N`** (no `-firstboot` suffix).
- **`tpm-unlock-status`:** FAILED on boot 1 is normal. FAILED on boot 2 means
  enrollment did not complete — check `journalctl -u secureboot-enroll -u tpm-auto-enroll`.
- **Diagnostics:** `cat /var/lib/pcr-watch/boots.log` records PCR7 + SB vars each boot.

### User actions required

| When | Action |
|------|--------|
| Install time | Firmware in **Secure Boot setup mode** (no PK enrolled). Installer refuses otherwise. |
| After install | Reboot (installer prompts). No passphrase entry. |
| Boot 1 → 2 | **Reboot once** (normal restart; do not hard-reset UEFI vars). |
| Boot 2 → 3 | **Reboot once** after `tpm-unlock-status` passes. |
| If boot menu appears before TPM bind | Select **`firstboot`**, not the plain generation entry. |
| **Never** (until secured) | Toggle SB in UTM GUI, "Reset UEFI Variables", or enroll MS keys manually. |

---

## Intended behaviour (detail)

### Boot 0 — Install from ISO

- Run installer: partition (disko), create LUKS with a **strong random key**,
  `nixos-install` the full host config (terra/luna).
- Stage that key on the (unencrypted) ESP as `/boot/LUKSKEY.BIN`.
- Print the **recovery passphrase** once — store it safely (TPM/board replacement).
- Set the **`firstboot`** profile as boot default (`bootctl` / `LoaderEntryDefault`).
- Register a NVRAM boot entry (`efibootmgr`) and export any ZFS pool (`finalize_disk`).
- Reboot to disk.

### Boot 1 — First disk boot (unattended)

- Boots **`firstboot`**: initrd mounts ESP read-only, unlocks all LUKS volumes from
  `LUKSKEY.BIN` — no prompt.
- **`secureboot-enroll`:** enrolls local SB keys into firmware (setup mode only).
  SB is **not enforcing during this same boot** — that flips on the *next* power-on.
- **`tpm-auto-enroll`:** sees SB off → **does not bind**; keeps key and `firstboot` default.
- **`tpm-unlock-status`:** fails loudly (not secured yet) — **this is correct**.

### Boot 2 — SB enforcing; TPM bind (unattended)

- Still **`firstboot`** until `tpm-auto-enroll` clears the override at end of boot.
- SB now **enforcing** (enrolled keys from boot 1 took effect).
- Still unlocks via ESP key (TPM token did not exist at initrd time).
- **`tpm-auto-enroll`:** binds all LUKS devices to TPM (PCR7), deletes `LUKSKEY.BIN`,
  sets boot default to the clean steady profile.
- **`tpm-unlock-status`:** should pass (SB on, TPM bound, key gone).

### Boot 3+ — Steady state (unattended)

- Boots **default profile**: clean crypttab, TPM-only initrd unlock.
- Recovery passphrase keyslot remains for manual disaster recovery only.

---

## Why a key file on the ESP (and not `boot.initrd.secrets`)

`boot.initrd.secrets` bakes the key into the Nix store and the signed UKI, so it
could never be truly wiped on first boot, and lanzaboote does not support it. The
ESP key file lives only on the unencrypted FAT partition: deleting it genuinely
removes the cleartext key. Use an **uppercase 8.3** filename (`LUKSKEY.BIN`) so
the initrd vfat driver resolves it via the short directory entry.

---

## Safety invariants (tested)

- Installer **refuses** to run unless firmware is SB-capable and in **setup mode**
  (`require_secureboot_setup_mode` in `installer.sh`; negative test:
  `scripts/test_setupmode_guard.sh`).
- TPM is bound **only** when Secure Boot is enforcing
  (`checks.secureboot-enroll`, `checks.tpm-enroll-guard`).
- PCR7 binding survives kernel updates but rejects tampered/disabled SB
  (`checks.secureboot`, `checks.secureboot-tamper`).
- Full unattended lifecycle — ESP-key boots → TPM bind + key wipe → TPM-only boot
  — is exercised end-to-end (`checks.disk-encryption-lifecycle`, `scripts/installer_e2e.py`).

---

## Related docs

- **`docs/technical-challenges.md`** — symptoms, root causes, and fixes for every
  issue hit during development (UTM, ZFS, cache, OOM, etc.).
