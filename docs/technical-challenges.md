# Technical challenges & gotchas

Hard problems hit while building the unattended LUKS + Secure Boot + TPM lifecycle,
testing it in QEMU/UTM, and running real installs. Each entry: **symptom → root
cause → fix**.

See also **`docs/install-enrollment-flow.md`** for the boot-by-boot timeline and
what each "profile" means.

---

## TPM / LUKS unlock

### `keyFile=` and `tpm2-device=auto` are mutually exclusive
- **Symptom:** TPM unseal fails with `Invalid argument` at boot — even after the key
  file was deleted.
- **Cause:** with both configured, systemd-cryptsetup takes the key file for a
  TPM-sealed blob and never looks at the TPM slots in the header (read in 258.3,
  `attach_luks_or_plain_or_bitlk_by_tpm2`). That attempt fails with `Invalid
  argument`; it then uses the file as a plain key, and without a file asks for the
  passphrase. So this profile opens a volume through the file, bound or not, and
  never through the TPM (`disk-encryption-lifecycle` boots it on a bound volume).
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
  removes the key's slot from every volume and wipes the file once the TPM is bound.

### Deleting the ESP key did not retire it (#13)
- **Symptom:** none; found in the security review of 2026-11-14.
- **Cause:** the file on the ESP was the recovery passphrase itself, and deleting a FAT
  file leaves its bytes on the disk. Whoever held the disk could read the permanent
  passphrase from the unencrypted ESP.
- **Fix:** two secrets. The ESP gets a first-boot key of its own, whose slot is removed
  on boot 2, so a recovered copy opens nothing; the recovery passphrase is never written
  to a disk. `docs/key-slots.md`, with the steps for an install made before.

### disko's `passwordFile` cannot carry a binary key
- **Symptom:** none yet; read in disko 71a3fc9 while making the first-boot key binary.
- **Cause:** disko passes it as `--key-file <(echo -n "$(cat file)")`, and the shell drops
  NUL bytes and trailing newlines. About 1 of 8 random 32-byte keys is changed by that,
  and the volume would then not open with the file on the ESP.
- **Fix:** `settings.keyFile` with `initrdUnlock = false` in `hosts/*/disko.nix`; the
  initrd entries come from `tpm-unlock.devices` alone. The installer ends every key in a
  NUL byte and a newline, so a return to `passwordFile` stops each install and each e2e.

### FAT 8.3 filename for the ESP key
- **Symptom:** initrd couldn't find the key file even though it was on the ESP.
- **Cause:** the initrd's vfat driver reads only the FAT **short** directory entry;
  lowercase / long / dot-prefixed names exist solely as long-filename entries it may
  not resolve.
- **Fix:** require an UPPERCASE 8.3 name (`LUKSKEY.BIN`).

### Key enrollment fails on real firmware: efivars are immutable (first bare-metal install, 2026-09-17)
- **Symptom:** boot 1 ends at `terra login:` with nothing on screen. Over SSH,
  `journalctl -u secureboot-enroll` shows `‼ File is immutable:
  /sys/firmware/efi/efivars/KEK-…` and `…/db-…`, `You need to chattr -i files in
  efivarfs`, then `Key enrollment failed`. `bootctl status` stays `disabled (setup)`.
  `tpm-auto-enroll` skips (by design: no binding while Secure Boot is off), the
  cleartext key stays on the ESP, and every reboot lands on the fallback
  `firstboot` profile - unattended, working, **not secured**, and never advancing.
- **Cause:** the kernel sets the immutable attribute on efivarfs files so firmware
  variables cannot be deleted by accident. Real firmware ships `KEK`/`db`/`dbx`
  populated (vendor + Microsoft certs), so those files exist and `sbctl
  enroll-keys` is refused by the *filesystem* before the firmware's setup-mode
  permission is ever consulted. OVMF in the VM tests has those variables empty,
  so the unit never met this - it was tested on the one kind of machine that
  doesn't have the problem.
- **Fix:** `secureboot-enroll` now runs `chattr -i` on `PK`/`KEK`/`db`/`dbx`
  (where present) before `sbctl`. On an already-installed box, once, by hand:
  `chattr -i /sys/firmware/efi/efivars/{PK,KEK}-8be4df61-93ca-11d2-aa0d-00e098032b8c
  /sys/firmware/efi/efivars/{db,dbx}-d719b2cb-3d3a-4596-a3bc-dad00e67656f;
  systemctl restart secureboot-enroll`, then reboot.
- **The real lesson - there is no UI for enrollment failures.** The operator at
  the machine saw a login prompt and had no way to know boot 1 had failed, what
  failed, or what to do; the state lived in a journal reachable only over SSH,
  and console login is disabled. `phylactery-console-status` (banner above the
  login prompt) is the first step. Still needed: a proper status surface for the
  enrollment lifecycle - each boot's stage, what succeeded, what failed and the
  exact remedy - visible without SSH and without reading a journal. See "Open
  follow-ups".

### PCR7 changes when Secure Boot *state* changes (not random firmware churn)
- **Symptom:** after a manual hard reboot or toggling SB in UTM, boot prompts for
  passphrases; TPM unseal fails; emergency mode.
- **Cause:** PCR7 reflects **Secure Boot policy** (keys, enforcing flag, etc.). Toggling
  SB in the VM GUI, resetting UEFI variables, or enrolling different keys **changes
  PCR7**, so a key sealed to the old PCR7 will not release. This is correct TPM
  behaviour, not nondeterministic firmware noise.
- **Fix:** leave SB/UEFI alone after enrollment. Use a fresh VM in setup mode for
  reinstalls. Check `journalctl -u tpm-auto-enroll -u secureboot-enroll` and
  `tpm-unlock-status` when diagnosing PCR7-related failures.
- **Note:** the e2e test passed while UTM installs failed when users toggled SB between
  boots; e2e also used different firmware (AAVMF) until aligned with UTM's edk2.

### Unstable PCR binding across kernel/UKI updates (different issue)
- **Symptom:** TPM refused to release the key after a kernel/UKI update.
- **Cause:** binding to measured-boot PCRs (e.g. 11) changes on every kernel/initrd
  change.
- **Fix:** do not bind to the value of PCR 11. (A signed policy or systemd-pcrlock would
  follow the updates; lanzaboote at the pinned revision supports neither.) The slots are bound to PCR 7 (Secure Boot state),
  12 and 13 (zero: nothing loaded beside the signed image) and 15 (the volumes opened
  before), none of which a kernel update changes. Until #12 it was PCR 7 alone, which a
  swapped volume passes ([key-slots.md](key-slots.md)).

### systemd v256 auto-pcrlock breaks unseal
- **Symptom:** PCR7 matches, but unseal still returns `Invalid argument`.
- **Cause:** since v256 `systemd-cryptenroll` auto-binds to
  `/var/lib/systemd/pcrlock.json` if present — but that file isn't in the initrd.
- **Fix:** enroll with `--tpm2-pcrlock=` (empty) for a plain PCR binding.

### `tpm-unlock-status` FAILED on boot 1 looks like failure but isn't
- **Symptom:** `[FAILED] Assert LUKS reached the TPM + Secure Boot secured end-state`.
- **Cause:** by design on boot 1 — SB not enforcing yet, TPM not bound, key still on ESP.
- **Fix:** none; reboot to boot 2. Service should pass after SB enforcing + TPM bind.

---

## Secure Boot

### Installer requires setup mode (hard refuse)
- **Symptom:** installer exits before partitioning if SB is in user mode or absent.
- **Cause:** without setup mode the system can never enroll its own keys → can never
  reach the secured end-state (would stay on cleartext ESP key forever).
- **Fix:** firmware in setup mode at install time (empty PK). Override only with
  `INSTALLER_ALLOW_NO_SECUREBOOT=1`. Test: `scripts/test_setupmode_guard.sh`.

### UEFI shell on first boot — missing writable NVRAM (not SB blocking ISO)
- **Symptom:** fresh UTM VM drops to UEFI shell instead of booting the installer ISO;
  manual "Reset UEFI Variables" in UTM fixes it.
- **Cause:** without `Data/efi_vars.fd`, UTM does not attach a **writable** NVRAM store;
  OVMF cannot persist a CD boot entry and falls through to the shell. This is **not**
  the same as "SB enforcing rejected unsigned ISO" (that would be Security Violation).
- **Fix:** `scripts/utm-new-vm.sh` seeds `efi_vars.fd` from UTM's stock empty template
  (`edk2-arm-vars.fd` = setup mode, no MS keys).

### Unsigned installer ISO won't boot under enforcing Secure Boot
- **Symptom:** with SB **enforcing** and Microsoft keys enrolled, the ISO never boots.
- **Cause:** the installer ISO is not SB-signed.
- **Fix:** install with firmware in **setup mode** (SB not enforcing yet). The
  **installed** system enrolls its own keys on boot 1. Do **not** enable UTM's "Secure
  Boot" toggle (preloads MS keys = user mode).

### Silent failure if not in setup mode (historical)
- **Symptom:** `secureboot-enroll` skipped with no obvious error; system stayed on ESP key.
- **Fix:** `tpm-unlock-status` fails loudly until SB enforcing + TPM bound + key wiped
  + no key slot besides recovery and TPM.

### TPM bind must be gated on Secure Boot
- **Symptom (avoided):** binding while SB off would release the key on untrusted boots.
- **Fix:** `tpm-auto-enroll` reads the `SecureBoot` EFI variable and refuses to bind
  until enforcing; keeps ESP key + `firstboot` profile until then.

---

## ZFS / disk handoff

### Pool fails to import on first boot → emergency mode
- **Symptom:** `Failed to start Import ZFS pool "tank"`, locked root, emergency mode.
- **Cause:** disko creates the pool under the ISO hostid (`00000000`); installer did
  not export before reboot; installed `hostId` differs → ZFS refuses import.
- **Fix:** `finalize_disk` in `installer.sh`: `sync; umount -R /mnt; zpool export -a`
  before reboot.
- **Why it hid:** e2e harness exported the pool itself and only tested `luna` initially.

### ZFS dataset mount race on terra (`/data` unmounted → emergency)
- **Symptom:** pool imports ONLINE but `/data` fails to mount; `local-fs.target` fails.
- **Cause:** both `zfs-mount.service` and systemd `.mount` units tried to mount the
  same dataset (double-mount race).
- **Fix:** `mountpoint = "legacy"` on tank root and `tank/docker` in `hosts/terra/disko.nix`
  so only systemd mounts them.

### Stage-2 cryptsetup closes data disks before ZFS imports (terra)
- **Symptom:** mirror can't assemble despite initrd unlock.
- **Cause:** main-system `systemd-cryptsetup@dataN` closes mappers opened in initrd.
- **Fix:** no-op those units when mapper already exists (`hosts/terra/default.nix`).

---

## The installer (`bootstrap/installer.sh`)

### No NVRAM boot entry → firmware menu / ISO again
- **Cause:** chroot install alone doesn't register NVRAM entries.
- **Fix:** `set_next_boot_to_esp` via `efibootmgr -c` + `BootNext`.

### Selecting the `firstboot` profile as boot default
- **Cause:** lanzaboote uses UKIs under `EFI/Linux/`, not only `loader/entries/`.
- **Fix:** detect firstboot entry in both locations; write `LoaderEntryDefault`.

### Local substituter wastes ~15s per fetch when unreachable
- **Cause:** unconditional `<gateway>:15959` substituter with nothing listening.
- **Fix:** `curl` probe `nix-cache-info` first; skip if no answer.

### OOM / kill during `nix eval` on 4 GiB RAM
- **Symptom:** installer dies during `nix build …diskoScript` or `nixos-install --flake`
  on a 4 GiB VM; works on 8 GiB.
- **Cause:** full NixOS module evaluation of terra/luna (docker, ZFS, lanzaboote, TPM,
  specialisations) peaks ~1–2 GiB RAM **twice** per install, inside a live ISO with
  **no swap** (~2.8 GiB closure for terra). 4 GiB leaves no headroom.
- **Fix:** use **8 GiB for install** (`scripts/utm-new-vm.sh` default); run
  `scripts/serve-cache.sh` to avoid building from source; shrink RAM after install if
  desired. Future: swap/zram on installer ISO or eval-on-host + `nix copy`.

### `cryptsetup luksFormat` + argon2id under load
- **Symptom:** long hang during disko on low-RAM or nested virt.
- **Cause:** argon2id KDF is RAM-scaled; terra formats **three** LUKS volumes.
- **Mitigation:** 8 GiB RAM; virtio-rng (UTM enables RNG device).

---

## UTM / macOS host tooling

### QEMU `Invalid argument` BLOCK_IO_ERROR during install
- **Symptom:** UTM dialog: `drive… Invalid argument` while `cryptsetup luksFormat` runs;
  install may continue but is alarming.
- **Cause:** UTM attaches raw `.img` disks with `discard=unmap`; APFS hole-punch on
  unaligned TRIM from allowDiscards → `EINVAL`.
- **Fix:** `scripts/utm-new-vm.sh` creates **qcow2** disks (discard aligned to 64K clusters).

### Local Nix cache unreachable from UTM guest
- **Symptom:** installer always warns cache unreachable; slow installs.
- **Cause:** (1) `serve-cache.sh` not running; (2) macOS Application Firewall blocks
  inbound connections to Homebrew's `python3`.
- **Fix:** run `scripts/serve-cache.sh`; script allows python through firewall once.
  Guest reaches Mac at Shared Network gateway (`192.168.64.1` or `.65.1`:15959).

### The x86_64 ISO build depends on undocumented `mynixos` VM state
- **Symptom (waiting to happen):** `scripts/build-iso.sh` with `E2E_ARCH=x86_64-linux`
  fails with an unsupported-platform / "a 'x86_64-linux' with features {} is required"
  error on a Mac where it used to work.
- **Cause:** nothing in this repo makes an aarch64 Mac able to build `x86_64-linux`.
  That capability lives only in the Lima VM `mynixos` on the developer's machine.
  Measured 2026-09-17: nix 2.31.2, `extra-platforms = x86_64-linux` and
  `sandbox-paths = ... /run/binfmt /run/rosetta` in the guest's `nix.conf`, Rosetta
  binfmt registered by the guest itself (`/proc/sys/fs/binfmt_misc/rosetta`, flags OCF,
  interpreter `/run/binfmt/rosetta`; Lima's own binfmt is off), and an `x86_64-linux`
  `runCommand` reporting `uname -m` = `x86_64` inside the sandbox.
- **The VM is a pet.** NixOS 26.05, generation 1 from 2026-01-28, disko-installed,
  `/etc/nixos` empty, a custom two-line `lima-init`, and the flake it was built from
  is not on the Mac, in the guest's nix store, or anywhere Spotlight indexes. It
  cannot be rebuilt declaratively until that source is found or recreated. Recreate
  or lose the VM and the ability to build terra's installer disappears with it.
- **To rebuild the VM:** `limactl` with `vm-type: vz` + `rosetta: {enabled: true,
  binfmt: true}`, then `extra-platforms = x86_64-linux` in the guest's `nix.conf`.
  The VM is also usually **Stopped** — `limactl start mynixos` first.
- **Better fix:** drop Lima entirely. Every e2e path already builds in the
  devcontainer on colima (`installer-e2e.sh` uses `devcontainer exec`, `mac-e2e.sh`
  uses `docker exec`), so only `build-iso.sh`, `serve-cache.sh`,
  `rebuild-and-boot.sh` and `vm-check.sh` still need `limactl`. Enabling Rosetta on
  the colima VM (`--vm-type vz --vz-rosetta`; binfmt is a VM-kernel property, not a
  container one) plus `extra-platforms` in the container's nix config would let the
  container build both arches and retire `mynixos`.
- **Driving it from a hive container:** [build-from-hive.md](build-from-hive.md).

### `limactl start mynixos` waits 10 minutes, then `did not receive an event with the "running" status`
- **Symptom:** `limactl start` sits on `Waiting for the essential requirement 2 of 3:
  "user session is ready for ssh"` for the full timeout and ends with a `fatal` line,
  although `limactl list` says Running and SSH works after ~1 minute.
- **Cause:** Lima >= 2.1 probes readiness as the SSH user with
  `[ "$(cat /run/lima-ssh-ready 2>/dev/null)" = "$LIMA_CIDATA_IID" ]`. The VM's
  `lima-init` (not upstream nixos-lima's) copies `meta-data` into that file, root-only
  mode 0700, so the unprivileged read is empty and the content would be the Lima 1.x
  format anyway. Upstream nixos-lima made the same change on 2026-03-26.
- **Fix (2026-09-17):** a systemd drop-in in the guest,
  `/etc/systemd/system.control/lima-init.service.d/lima2-ssh-ready.conf`, whose
  `ExecStartPost` writes `LIMA_CIDATA_IID` from `/mnt/lima-cidata/lima.env` into
  `/run/lima-ssh-ready` and `/run/lima-boot-done` with mode 644. It lives in
  `system.control` because `/etc/systemd/system` on this NixOS is a symlink into the
  read-only store. Start now takes 18 s to READY. Revert:
  `limactl shell mynixos -- sudo rm -r /etc/systemd/system.control/lima-init.service.d`.

### The hive container "cannot reach the Mac" on 2222; no forwarder needed on colima
- **Symptom:** from the container, `host.docker.internal:2222` (192.168.5.2) is
  refused. `scripts/mac-open-mynixos.sh` was written to forward `0.0.0.0:2223` in
  response.
- **Cause:** the VM was stopped, so nothing listened. Lima's user-mode network NATs the
  gateway address 192.168.5.2 to the Mac's loopback, so the existing
  `127.0.0.1:2222` is reachable from containers directly (measured 2026-09-16, along
  with other loopback-only Mac ports such as ollama's 11434).
- **Fix:** start the VM and use `MYNIXOS_SSH_PORT=2222`; no forwarder process. Caveat:
  that NAT exposes every `127.0.0.1`-bound Mac service to every colima container.
  It is colima behaviour, not something this repo controls. A `DOCKER-USER`
  iptables rule inside the colima VM could restrict it to port 2222.

### The Mac home share is attached to `mynixos` but its mount fails
- **Symptom:** `/Users/timurseitosmanov` inside the VM is an empty directory;
  `Users-timurseitosmanov.mount` failed with `virtio-fs: tag <mount0> not found`.
- **Cause:** the guest's hand-written fstab expects the Lima 1.x tag `mount0`. Lima 2.x
  names virtio-fs tags via `limayaml.MountTag()`; this VM receives
  `lima-ca99ed217e0ba0ca` (see `/sys/fs/virtiofs/*/tag`). The guest never runs
  Lima's `boot.sh`, which would regenerate fstab.
- **Consequence:** `build-iso.sh` does not need it (tar over SSH). Security: the
  share is still attached read-write, and the Lima user has passwordless sudo, so
  anyone holding `.mynixos-key` can mount the whole Mac home with one command. The
  key is not a narrow grant. Either drop the mount from `~/.lima/mynixos/lima.yaml`
  (`mounts: []`) or fix the fstab tag; today it is unusable *and* exposed.

### `limactl shell` prints `cd: …/phylactery: No such file or directory`
- **Cause:** limactl tries to `cd` to the host CWD inside the guest (path doesn't exist).
- **Fix:** `--workdir /tmp` on all `limactl shell` calls in helper scripts.

### E2e used different firmware than UTM
- **Cause:** e2e defaulted to nixpkgs AAVMF; UTM uses `edk2-aarch64-secure-code.fd`.
- **Fix:** e2e defaults to UTM firmware when present; logs PCR7 per boot for comparison.

---

## End-to-end test harness (`scripts/installer_e2e.py`)

### The harness masked the real ZFS export bug
- **Fix:** harness lets installer `finalize_disk` + reboot; added terra 2-disk path;
  asserts pool ONLINE and `/data` mounted.

### `cryptsetup luksFormat` hangs under nested KVM (test only)
- **Fix:** test-only fast-KDF shim; product disko unchanged.

### `cryptsetup` blocks in `getrandom()` without RNG
- **Fix:** `virtio-rng-pci` in QEMU command line.

### Reboot deadlock when ejecting the CD
- **Cause:** ISO root is the squashfs CD.
- **Fix:** keep CD inserted; `BootNext` steers to disk.

### Other harness fixes
- Serial `\r\r\n` line endings broke pexpect regex.
- Live `qmp.sock` in repo broke `nix build` flake source.

---

## Security / recoverability (open)

### Initrd emergency shell without password
- **Was:** `boot.initrd.systemd.emergencyAccess = true` for everyone. The initrd is
  the context the TPM policy blesses, so an unauthenticated root shell there can ask the TPM
  to unseal (`cryptsetup open --token-only`) whenever emergency is reached for a
  non-crypto reason - a missing data disk is enough. The TPM measures which code
  runs, not who types at it, so a stolen machine goes from "boots but I can't log
  in" to full plaintext access.
- **Now:** gated on the `lab` module arg (`modules/common.nix`). Production
  `<host>-<system>` configs have no shell and power off instead (`modules/tpm-unlock.nix`:
  the locked-root prompt of systemd starts the initrd again on Enter); only
  `<host>-<system>-lab` opens the shell, and `scripts/e2e-prefetch.sh` installs
  that variant (`E2E_LAB=0` to test the production closure instead).
  `PHYLACTERY_LAB=1 installer` does the same for a hand-run VM install. A lab image signed with the
  keys of a production machine opens its disks, so a machine is one or the other: `/etc/phylactery/lab`
  ([sb-rekey.md](sb-rekey.md#lab-and-production)).
- **Note:** headless hosts never lost anything here - there is no console to read
  that shell from. If a console-recoverable production host is ever wanted, set a
  hash (`mkpasswd -m yescrypt`) rather than `true`; it ships in the initrd on the
  unencrypted ESP, so it wants a real passphrase.

### SSH access to installed system
- Root login is **key-only** (`keys/admin.pub` baked at install). Console login has
  no password. Recovery: recovery passphrase at LUKS prompt, or SSH with matching
  private key.

---

## Open follow-ups

- **Enrollment lifecycle UI.** Boot 1/2/3 must explain themselves at the machine:
  stage, what ran, what failed, the remedy - without SSH or a journal. The
  console banner covers the happy path and the known failures; it needs to
  become the primary surface (and to name specific failures like the immutable
  efivars case with their fix), not a fallback.
- Installer ISO: swap or zram so 4 GiB installs succeed.
- Optional: minimal install profile + `nixos-rebuild` to full config (lower install RAM).
