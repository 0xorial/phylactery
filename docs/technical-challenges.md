# Technical challenges & gotchas

Hard problems hit while building the unattended LUKS + Secure Boot + TPM lifecycle
and its end-to-end test. Each entry: **symptom → root cause → fix**.

---

## TPM / LUKS unlock

### `keyFile=` and `tpm2-device=auto` are mutually exclusive
- **Symptom:** TPM unseal fails with `Invalid argument` at boot — even after the key
  file was deleted.
- **Cause:** systemd-cryptsetup rejects a crypttab line that has both a key file and
  `tpm2-device=auto`. The presence of the option, not the file, is what breaks it.
- **Fix:** two boot profiles (`modules/tpm-unlock.nix`). The steady-state default is a
  *clean* crypttab (TPM only); a `firstboot` specialisation adds the key file and is
  used only until the TPM is bound, then abandoned.

### Unattended first boot before any TPM token exists
- **Symptom:** the very first boot has no TPM binding yet, so it would prompt for a
  passphrase.
- **Cause:** the key must live *somewhere* the initrd can read without a passphrase,
  but `boot.initrd.secrets` bakes it into the Nix store and the signed UKI (so it can
  never be truly wiped) — and lanzaboote is dropping that mechanism anyway.
- **Fix:** stage the key as a plain file on the **unencrypted ESP** (`/boot/LUKSKEY.BIN`).
  The `firstboot` initrd mounts the ESP read-only and unlocks with it; `tpm-auto-enroll`
  wipes the file once the TPM is bound, so the cleartext key genuinely stops existing.

### FAT 8.3 filename for the ESP key
- **Symptom:** initrd couldn't find the key file even though it was on the ESP.
- **Cause:** the initrd's vfat driver reads only the FAT **short** directory entry;
  lowercase / long / dot-prefixed names exist solely as long-filename entries it may
  not resolve.
- **Fix:** require an UPPERCASE 8.3 name (`LUKSKEY.BIN`).

### Unstable PCR binding across boots
- **Symptom:** TPM refused to release the key after a kernel/UKI update.
- **Cause:** binding to measured-boot PCRs (e.g. 11) changes on every kernel/initrd
  change, so the policy no longer matched.
- **Fix:** bind **PCR7 only** (Secure Boot state). It survives kernel updates but still
  rejects a tampered/disabled SB chain. (`pcrs = "7"`, overridable to `"7+11"`.)

### systemd v256 auto-pcrlock breaks unseal
- **Symptom:** PCR7 matches, but unseal still returns `Invalid argument`.
- **Cause:** since v256 `systemd-cryptenroll` auto-binds to
  `/var/lib/systemd/pcrlock.json` if present — but that file isn't in the initrd.
- **Fix:** enroll with an explicit empty `--tpm2-pcrlock=` to disable the pcrlock policy
  and keep a plain PCR7 binding.

---

## Secure Boot

### Unsigned installer ISO won't boot under enforcing Secure Boot
- **Symptom:** enabling Secure Boot drops the firmware to the **UEFI Shell**; the ISO
  never boots.
- **Cause:** the NixOS installer ISO is not SB-signed; with SB enforcing the firmware
  finds nothing it trusts.
- **Fix (process):** install with SB **off**. SB is enabled *after* install — the
  installed system signs its UKIs (lanzaboote) and enrolls keys (`secureboot-enroll`),
  which only works with the firmware in **setup mode** (no Platform Key). UTM's
  "Secure Boot" toggle instead pre-loads Microsoft keys (user mode), which blocks both
  the ISO and self-enrollment — so full SB+TPM is verified via the e2e (empty OVMF
  VARS = setup mode), and UTM is run with SB off.

### TPM bind must be gated on Secure Boot
- **Symptom (avoided):** binding the key to PCR7 while SB is disabled would let the key
  be released on an untrusted boot chain.
- **Fix:** `tpm-auto-enroll` reads the `SecureBoot` EFI variable directly and refuses to
  bind until SB is enforcing; until then it keeps the ESP key + `firstboot` profile.

---

## ZFS / disk handoff

### Pool fails to import on first boot → emergency mode (the big one)
- **Symptom:** installed `terra` boots straight to emergency mode:
  `Failed to start Import ZFS pool "tank"`, and root is locked.
- **Cause:** `disko` creates the pool while running under the **ISO's hostid
  (`00000000`)** and the installer never exported it. The installed system boots with a
  *different* `hostId` (`a1b2c3d4` / `e5f6a7b8`), so ZFS refuses to import ("previously
  in use from another system") without `-f`, and `forceImport` is off.
- **Fix:** `installer.sh` `finalize_disk` runs `sync; umount -R /mnt; zpool export -a`
  right before reboot, clearing the owner lock so the first import is clean.
- **Why it hid for so long:** the e2e harness *itself* ran `zpool export -a` before
  rebooting, masking the missing installer step — and the e2e only ever ran `luna`, so
  `terra` was never booted at all. See the test-harness notes below.

### Stage-2 cryptsetup closes the data disks before ZFS imports (terra, 2-disk mirror)
- **Symptom:** the `tank` mirror couldn't assemble even with both LUKS volumes unlocked
  in initrd.
- **Cause:** after switch_root the main system's `systemd-cryptsetup@dataN` units try to
  "start" again, fail (already open), and on stop run `cryptsetup close` — closing
  `data1`/`data2` just before ZFS imports.
- **Fix:** override those units to a no-op when the mapper already exists
  (`hosts/terra/default.nix`), so they never close devices opened in the initrd.

---

## The installer (`bootstrap/installer.sh`)

### No NVRAM boot entry after a chroot install → boots the firmware menu
- **Symptom:** after install the machine rebooted into the firmware BootManagerMenu (or
  the ISO) instead of the new system.
- **Cause:** a chroot `nixos-install` registers no NVRAM boot entry — bootctl/lanzaboote
  can't write one without a live efivarfs — so there was nothing to "match", and
  guessing among existing entries landed on the firmware menu.
- **Fix:** `set_next_boot_to_esp` creates an explicit `NixOS` entry for the ESP's
  systemd-boot stub with `efibootmgr -c` (derives the ESP disk + partition from
  `/mnt/boot`) and sets it as `BootNext`.

### Selecting the `firstboot` profile as the boot default
- **Symptom:** first boot used the clean (TPM-only) profile with no TPM token → would
  prompt.
- **Cause:** the default loader entry must point at the `firstboot` specialisation, but
  lanzaboote ships entries as UKIs under `EFI/Linux/` (not just `loader/entries/`).
- **Fix:** detect the entry from both locations (`|| true` so a no-match never aborts
  under `set -e`/`pipefail`) and write `LoaderEntryDefault` directly.

### Local substituter wastes ~15s per fetch when unreachable
- **Symptom:** installs crawled in plain VMs.
- **Cause:** the installer unconditionally added the dev-host cache proxy
  (`<gateway>:15959`) as the top substituter; with nothing listening, every fetch waited
  for a connect timeout.
- **Fix:** `curl --connect-timeout 3` probes `nix-cache-info` first and only adds the
  proxy when it actually answers; otherwise it goes straight to cache.nixos.org.

---

## End-to-end test harness (`scripts/installer_e2e.py`)

The brief was a *real* end-to-end test: boot the actual ISO in QEMU (SB-capable OVMF +
emulated TPM via swtpm) and drive the **real interactive `installer.sh`** over the
serial console with `pexpect` — not a re-implementation.

### The harness masked the real bug
- **Symptom:** e2e green, real install broken.
- **Cause:** the harness exported the pool and fixed up boot entries *for* the installer,
  and only ran `luna`.
- **Fix:** the harness now **presses Enter and lets the installer do its own
  export + reboot**, added a real **2-disk `terra`** path, and asserts every pool is
  `ONLINE` at first boot so this class of failure fails loudly instead of as a vague SSH
  timeout. Both hosts now pass the full lifecycle.

### `cryptsetup luksFormat` hangs/thrashes under nested KVM
- **Symptom:** install stalled for minutes (vCPU pegged, no progress) during LUKS format.
- **Cause:** argon2id's RAM-scaled KDF mis-benchmarks under nested virtualisation.
- **Fix:** a **test-only** shim over the exact cryptsetup `diskoScript` calls forces fixed
  cheap argon2 params (`--pbkdf-force-iterations 4`). Product code (`disko.nix`) is
  untouched; the key is 128-bit random so KDF cost is moot anyway.

### `cryptsetup` blocks for minutes in `getrandom()`
- **Cause:** no hardware RNG in the guest; the CRNG seeds slowly.
- **Fix:** add `virtio-rng-pci` so entropy is host-backed.

### Reboot deadlock when ejecting the CD
- **Symptom:** the post-install reboot hung.
- **Cause:** the ISO's root *is* the CD squashfs; ejecting the CD and then running the
  ISO's `reboot` left no `shutdown` binary to exec.
- **Fix:** keep the CD inserted and let the installer reboot itself; `BootNext` steers
  the firmware to the disk regardless.

### `pexpect` passphrase capture
- **Symptom:** the recovery-passphrase regex didn't match.
- **Cause:** serial output uses `\r\r\n` line endings.
- **Fix:** tolerate variable carriage returns in the capture regex.

### Eval errors from live state in the source tree
- **Symptom:** `nix build` rejected the source.
- **Cause:** a live `qmp.sock` (a socket, not a regular file) in the working tree.
- **Fix:** keep VM state out of the build (excluded state dirs / sockets).

---

## Open follow-ups

- **Locked root in emergency mode:** if a boot ever fails, root is locked and the console
  is unusable — a failed boot is currently undebuggable. Add a hashed recovery password
  or emergency console access.
- **Full SB + TPM on UTM:** UTM doesn't cleanly expose firmware setup mode, so the full
  SB path is only exercised in the e2e. Document the manual OVMF "Device Manager →
  Secure Boot Configuration" enrollment steps if UTM SB testing is needed.
