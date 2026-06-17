# Phylactery

> *A phylactery is the vessel that holds what must not be lost — destroy the body and it endures; from it, you return. Here it's your data: encrypted at rest, replicated, and provably recoverable, so it survives the loss of any single machine.*

Two-host NixOS setup with encrypted ZFS and TPM unlock — `terra` (primary) and `luna` (backup).

## Quick start

**Goal:** boot the installer in a UTM VM and install `terra` (2-disk) or `luna` (1-disk).

```bash
git clone https://github.com/0xorial/phylactery.git && cd phylactery
./scripts/bootstrap-local.sh          # creates keys/admin.pub + disks.json stubs

./scripts/build-iso.sh                # needs Lima — see Prerequisites
./scripts/utm-new-vm.sh my-terra ./result.iso
# Boot the VM. In the installer shell:
./bootstrap/installer.sh terra
```

Then **reboot three times** (no passphrase at the console):

| Boot | What happens |
|------|----------------|
| 0 | Installer partitions, installs, reboots |
| 1 | SB keys enrolled (`tpm-unlock-status` FAILED is normal) → reboot |
| 2 | TPM bound, ESP key wiped → reboot |
| 3+ | Steady state — TPM-only unlock |

Full timeline: [docs/install-enrollment-flow.md](docs/install-enrollment-flow.md).  
Gotchas: [docs/technical-challenges.md](docs/technical-challenges.md).

For **luna** (single disk): `DISK_COUNT=1 ./scripts/utm-new-vm.sh my-luna ./result.iso` then `./bootstrap/installer.sh luna`.

**Faster installs:** run `./scripts/serve-cache.sh terra` on the Mac before booting the installer.

---

## Why

Self-hosting has a gap between resilience and security that commercial platforms solved long ago. Doing it properly needs two things:

- **Disk encryption by default.** Every serious manufacturer ships it out of the box (Apple FileVault, Microsoft BitLocker) — on Linux it's still DIY. This repo reproduces that "it just works" experience: all partitions LUKS-encrypted, Secure Boot with auto-enrolled keys, and TPM-based auto-unlock so the machines boot unattended. A passphrase is only asked for when the TPM or boot chain can't be trusted.
- **Real backups: 3-2-1.** Two local copies and one remote — and "serious" backups also mean integrity verification and recovery tests, not just copying files. ZFS is the foundation: checksummed blocks, atomic snapshots, and scrubs, with terra's mirror plus replication to luna as the local copies and a remote leg to follow.

## Hosts

### Terra (primary)
- 2 HDDs: boot+sys+data, data mirror
- ZFS mirror pool `tank` for data
- Docker with storage on ZFS
- Daily ZFS replication to luna (sanoid snapshots + syncoid send/receive)

### Luna (backup)
- Single disk: boot+sys+store
- ZFS pool `store` for backups
- Receives terra's snapshots via `zfs receive` (unmounted, prune-only retention)

## Features
- **Secure Boot**: Auto-generated keys, signed boot via lanzaboote
- **TPM Unlock**: Unattended boot — a `firstboot` profile unlocks via an ESP key file until the TPM is bound (PCR7), then the cleartext key is wiped and boot switches to a clean TPM-only profile; recovery passphrase as fallback
- **ZFS**: Compression, snapshots (sanoid), checksummed replication (syncoid), auto-scrub

## Prerequisites

| Tool | Why |
|------|-----|
| [Nix](https://nixos.org/download) with flakes | Build and test |
| [UTM](https://mac.getutm.app) | VM for install trials (Mac) |
| [Lima](https://lima-vm.io) VM named **`mynixos`** with Nix | Mac can't build `aarch64-linux` ISOs natively — `build-iso.sh` uses Lima |
| **8 GB+ RAM** for the VM | Installer eval OOMs at 4 GB |
| Firmware in **Secure Boot setup mode** | Installer refuses otherwise; `utm-new-vm.sh` seeds this |

After cloning, run `./scripts/bootstrap-local.sh` once — it creates `keys/admin.pub`
(your SSH key, or a throwaway for trials) and `hosts/*/disks.json` from the examples.
The installer also auto-detects disk IDs and rewrites `disks.json` during install.

**Lab-only:** initrd emergency access is enabled without a password for debuggability.
Set a yescrypt hash in `modules/common.nix` before any real deployment.

## Testing

```bash
./scripts/bootstrap-local.sh    # if you haven't already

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

## Post-install

1. **Save the recovery passphrase** printed once at install time
2. Replace placeholder `hosts/*/hardware-configuration.nix` via `nixos-generate-config`
3. Set real `networking.hostId` (`head -c 8 /etc/machine-id`)
4. Wire up replication: terra prints a syncoid pubkey on first boot (`journalctl -u syncoid-keygen`) → add to `keys/syncoid.pub` → rebuild luna
5. For bare metal: set `secure-boot.enrollMicrosoftKeys = true` if firmware needs MS-signed option ROMs
