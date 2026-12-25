# Phylactery

> _A phylactery is the vessel that holds what must not be lost — destroy the body and it endures; from it, you return. Here it's your data: encrypted at rest, replicated, and provably recoverable, so it survives the loss of any single machine._

Two-host NixOS setup with encrypted ZFS and TPM unlock — `terra` (primary) and `luna` (backup).

## Quick start

First time? Run through the install in a VM before touching real hardware ([Testing](#testing)).
**Where do I get the ISO?** You build it. Put your SSH key in `keys/admin.pub` first — it's baked into the install. No prebuilt download yet.

1. **Prepare** (on a machine with Nix):
   ```bash
   git clone https://github.com/0xorial/phylactery.git && cd phylactery
   cp ~/.ssh/id_ed25519.pub keys/admin.pub
   ./scripts/build-iso.sh    # -> result.iso  (on Mac: needs Lima, see below)
   ```

2. **Install terra** (1-2 disks) or **luna** (1 disk): boot `result.iso` on the target — UEFI, TPM, Secure Boot in **setup mode**. The operator console opens; choose **Install the system**, then pick the host and map disks. A disk that holds something is erased, or keeps its partitions and gets phylactery's in its free space ([which disks can](docs/install-beside-data.md)). Save the recovery passphrase. Reboot when prompted, then twice more ([timeline](docs/install-enrollment-flow.md)).

| Boot | What happens |
| ---- | ------------ |
| 0 | Installer partitions, installs, reboots |
| 1 | SB keys enrolled (`systemctl status tpm-unlock-status` FAILED is normal) → reboot |
| 2 | TPM bound, ESP key removed from every volume and wiped → reboot |
| 3+ | TPM-only unlock |

3. **Install luna** after terra is up: repeat with a 1-disk machine, then wire replication ([post-install](#post-install)).

Gotchas: [docs/technical-challenges.md](docs/technical-challenges.md).

---

## Why

Self-hosting has a gap between resilience and security that commercial platforms solved long ago. Doing it properly needs two things:

- **Disk encryption by default.** Every serious manufacturer ships it out of the box (Apple FileVault, Microsoft BitLocker) — on Linux it's still DIY. This repo reproduces that "it just works" experience: every partition but the ESP LUKS-encrypted, Secure Boot with auto-enrolled keys, and TPM-based auto-unlock so the machines boot unattended. Against somebody who has the machine in hand: from boot 3 on the TPM releases the keys only to a boot under the enrolled Secure Boot keys, and each volume's only after the enrolled ones before it. Not covered: boots 0 to 2, when a key that opens every volume is on the ESP; a passphrase typed into a boot that did not check its volumes; a signed generation from before that check, until the Secure Boot keys are replaced ([how](docs/sb-rekey.md)) ([key slots](docs/key-slots.md)).
- **Real backups: 3-2-1.** Two local copies and one remote — and "serious" backups also mean integrity verification and recovery tests, not just copying files. ZFS is the foundation: checksummed blocks, atomic snapshots, and scrubs, with terra's mirror plus replication to luna as the local copies and a remote leg to follow.

## Hosts

### Terra (primary)

- 1 or 2 HDDs: boot+sys+data, plus an optional data mirror
- ZFS pool `tank` for data — mirrored with a second disk, single-device with one
  ([add the mirror later](docs/add-mirror-disk.md))
- Docker with storage on ZFS
- Daily ZFS replication to luna (sanoid snapshots + syncoid send/receive)

### Luna (backup)

- Single disk: boot+sys+store
- ZFS pool `store` for backups
- Receives terra's snapshots via `zfs receive` (unmounted, prune-only retention)

## Features

- **Secure Boot**: Auto-generated keys, signed boot via lanzaboote
- **TPM Unlock**: Unattended boot — a `firstboot` profile unlocks via an ESP key file until the TPM is bound; then the boot default is switched to a clean TPM-only profile, that key's slot is removed from every volume and the file is wiped. Recovery passphrase as fallback, never written to a disk since #13 ([key slots](docs/key-slots.md); [an install from before](docs/key-slots.md#an-install-made-before-the-two-keys-were-separated) has to replace it). The TPM releases a volume's key only under the enrolled Secure Boot keys and after the volumes before it; a boot with the signed volume list stops at a volume that is not the enrolled one, a boot without it needs the recovery passphrase and compares nothing
- **ZFS**: Live snapshotting (point-in-time copies while the pool stays online), compression, sanoid schedules, checksummed replication (syncoid), auto-scrub

## Operator console and status page

Booting the stick lands on the operator console (on the screen and on the
serial consoles alike): it lists the disks,
finds a Phylactery install by its partition labels, and offers the operations by
number. **Unlock with the recovery passphrase** opens every volume read-only and
imports the pools read-only; that is the recovery-passphrase check. **Verify
backups** restores the latest snapshot of a dataset into a RAM pool and compares
every file's checksum and every symbolic link with the source. **Install the system** opens the
installer (with an install on the machine, only after you type the name of
its disk). Nothing on the console writes to the disks except Install.

The stick also serves a read-only page on its address (`http://<stick ip>/`):
the same state the console shows, for a laptop browser. Operations are not
reachable from the page. An installed host writes the same document to
`/run/phylactery/status.json` every minute; `phylactery` over SSH prints it.
Details, tests and how to add a state: [status/README.md](status/README.md).

## Prerequisites

**Target hardware:** UEFI, TPM 2.0, Secure Boot capable. Firmware in setup mode before install. A TPM that the firmware lists must work in Linux and have its SHA-256 PCR bank on: the installer checks this before it erases anything.

**To build the ISO:**

| Tool | Why |
| ---- | --- |
| [Nix](https://nixos.org/download) with flakes | Build the installer ISO |
| [Lima](https://lima-vm.io) (`mynixos`) | Only on Mac — can't build Linux closures natively. **Building `x86_64-linux` needs Rosetta binfmt + `extra-platforms` inside that VM, configured outside this repo** ([gotcha](docs/technical-challenges.md#the-x86_64-iso-build-depends-on-undocumented-mynixos-vm-state)). From a hive container: [docs/build-from-hive.md](docs/build-from-hive.md) |
| `keys/admin.pub` | Your SSH pubkey, before `build-iso.sh` |

**Initrd emergency shell:** none on production hosts: the console says what failed, and
the machine powers off ([docs/key-slots.md](docs/key-slots.md#when-the-initrd-cannot-start-the-system)). It is open only in the `<host>-<system>-lab` configurations, which the
e2e installs - see `modules/common.nix` for why it must not ship to real hardware.

## Testing

**Try it on Mac without hardware:** [UTM](https://mac.getutm.app) + `./scripts/utm-new-vm.sh <name> ./result.iso` (use `DISK_COUNT=1` for luna). Optional: `./scripts/serve-cache.sh` to speed up the install.

```bash
./scripts/ci-prep.sh            # creates disks.json + throwaway admin.pub for flake check

# Mac + Lima — NixOS VM tests (~8 min)
./test/run-tests.sh

# Mac + Lima — full installer lifecycle (~15 min)
./scripts/installer-e2e.sh
E2E_HOST=terra ./scripts/installer-e2e.sh   # 2-disk layout

# Linux / devcontainer
nix flake check -L
./scripts/ci-installer-e2e.sh
```

**CI (GitHub Actions):** `nix flake check` on both arches + installer e2e on `aarch64-linux`.

Devcontainer (Colima/Docker + optional KVM): [.devcontainer/README.md](.devcontainer/README.md).

## Config volume (optional)

Per-site settings that would otherwise mean rebuilding the ISO. The easy way is
one stick: put the files in `config-volume/` and run `./scripts/make-stick.sh`
(same env as `build-iso.sh`), which appends a FAT32 partition labelled
`PHYLACTERY` to the ISO as a single `dd`-able image. A separate stick or
partition with the same label works too. At its root:

| File | Effect |
| ---- | ------ |
| `admin.pub` | Replaces `keys/admin.pub` - the SSH key(s) that can log into the installed box. Validated before any disk is touched. |
| `phylactery.conf` | `ip=192.168.1.10/24`, `gateway=`, `dns=192.168.1.1 1.1.1.1`, `interface=` (optional) - static network for **both** the installer ISO (so it is reachable headless without DHCP) and the installed system. `enroll_microsoft_keys=yes` for firmware whose option ROMs need Microsoft's UEFI CA. `cache=<mac-ip>:15959` points the install at `./scripts/serve-cache.sh` running on the Mac - on real hardware the default guess (the gateway) is the router, not the Mac. |

**Wi-Fi:** `wifi_name=` and `wifi_password=` in `phylactery.conf` join a WPA2 or WPA3 network,
for the installer and for the installed system (a cable, where there is one, is used first).
The value is the rest of the line, a `#` in it included. The password is in plain text on the
stick; on the installed system it is in `/etc/phylactery/wifi.conf`, for root only, and not in
the nix store. The machine's Wi-Fi card needs an image built with `FIRMWARE=1`. Without a
connection the installer says why: no card, name not in range, password refused.

The label is preferred; any filesystem carrying either file works. Values are
whitelisted, nothing is sourced. The generated `hosts/<host>/site.nix` and
`disks.json` are saved to `/etc/phylactery/` on the installed system - copy them
back into a fresh clone before rebuilding. Details: `bootstrap/config-volume.sh`.

## Use from your own flake

The hosts are exported as NixOS modules, so a private site flake can hold the
per-machine facts and nothing else - and evaluate from this repo's git tree,
with none of the files the installer writes:

```nix
{
  inputs.phylactery.url = "github:0xorial/phylactery";
  inputs.nixpkgs.follows = "phylactery/nixpkgs";

  outputs = { nixpkgs, phylactery, ... }: {
    nixosConfigurations.terra = nixpkgs.lib.nixosSystem {
      system = "x86_64-linux";
      modules = [
        phylactery.nixosModules.terra   # common + disko + lanzaboote + tpm-unlock + secure-boot
        {
          phylactery.disks.disk1 = "nvme-Samsung_SSD_990_PRO_2TB_S7PJNJ0L405655E";  # disk2 optional
          users.users.root.openssh.authorizedKeys.keys = [ "ssh-ed25519 AAAA... you@laptop" ];
        }
        ./site.nix            # static network, enrollMicrosoftKeys, ... - plain NixOS config
      ];
    };
  };
}
```

`phylactery.nixosModules.luna` and `.common` likewise; `phylactery.lib.mkHost`
is the flake's own wrapper (revision label, plus `disks.json`/`site.nix`/
`keys/admin.pub` from your tree when present). After an install the box keeps
the values it was installed with in `/etc/phylactery/`. A root with no SSH key
refuses to evaluate: console login is disabled on these hosts.

## Post-install

1. **Save the recovery passphrase** printed once at install time. An install made with an ISO built before #13, whatever its date, left it readable on the ESP: replace it ([why and how](docs/key-slots.md#an-install-made-before-the-two-keys-were-separated)). After the update the machine says so itself: the banner and `tpm-unlock-status` report `no record that the recovery passphrase was never on the ESP`
2. Replace placeholder `hosts/*/hardware-configuration.nix` via `nixos-generate-config`
3. Do **not** change `networking.hostId` after install - the ZFS pool is bound to it and a change makes the next boot refuse the import. Pick it before installing if you care
4. Wire up replication: terra prints a syncoid pubkey on first boot (`journalctl -u syncoid-keygen`) → add to `keys/syncoid.pub` → rebuild luna
5. An install from before #12, or one whose keys signed an image that must not start any more: replace the Secure Boot keys, `phylactery-sb-rekey` ([when and how](docs/sb-rekey.md))
6. For bare metal: set `secure-boot.enrollMicrosoftKeys = true` if firmware needs MS-signed option ROMs
