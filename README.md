# NixOS Terra & Luna

Two-host NixOS setup with encrypted ZFS and TPM unlock.

## Why

Self-hosting has a gap between resilience and security that commercial platforms solved long ago. Doing it properly needs two things:

- **Disk encryption by default.** Every serious manufacturer ships it out of the box (Apple FileVault, Microsoft BitLocker) — on Linux it's still DIY. This repo reproduces that "it just works" experience: all partitions LUKS-encrypted, Secure Boot with auto-enrolled keys, and TPM-based auto-unlock so the machines boot unattended. A passphrase is only asked for when the TPM or boot chain can't be trusted.
- **Real backups: 3-2-1.** Two local copies and one remote — and "serious" backups also mean integrity verification and recovery tests, not just copying files. ZFS is the foundation: checksummed blocks, atomic snapshots, and scrubs, with terra's mirror plus replication to luna as the local copies and a remote leg to follow.

## Hosts

### Terra (primary)
- 2 HDDs: sda (boot+sys+data), sdb (data mirror)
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

## Installation

**Prerequisites:** copy `keys/admin.pub` from your SSH public key and create
`hosts/<host>/disks.json` from `disks.json.example` (or let the installer detect
disk IDs — it writes `disks.json` automatically).

```bash
cp ~/.ssh/id_ed25519.pub keys/admin.pub
cp hosts/terra/disks.json.example hosts/terra/disks.json   # optional before install

# Build ISO (Linux builder / Lima), create UTM VM, boot installer
./scripts/build-iso.sh
./scripts/utm-new-vm.sh terra
# Attach result.iso, boot with Secure Boot in setup mode, then in the live env:
./bootstrap/installer.sh terra
```

Optional: run `./scripts/serve-cache.sh terra` on the host before booting the
installer to serve the closure locally.

First boot is unattended (the `firstboot` profile unlocks via the ESP key file) and will automatically:
1. Create and enroll Secure Boot keys
2. Once Secure Boot is enforcing, bind the LUKS key to the TPM (PCR7), wipe the ESP key file, and switch the boot default to the clean TPM-only profile

See [docs/install-enrollment-flow.md](docs/install-enrollment-flow.md) for the full boot-by-boot timeline.

**Lab-only:** initrd emergency access is enabled without a password for debuggability.
Set a yescrypt hash in `modules/common.nix` before any real deployment.

## Testing

```bash
# One-time: start linux-builder in background
nix --extra-experimental-features "nix-command flakes" run nixpkgs#darwin.linux-builder &

# Run tests
./test/run-tests.sh
```

Tests: boot, SSH, Docker (terra), network, and the full backup flow — sanoid
snapshot → syncoid replication to luna → restore-mount and read back the data →
scrub the backup pool.

### Dev harness (devcontainer)

A containerized Linux environment with nix, QEMU, and swtpm for building and
boot-testing the ISO locally (including an emulated TPM) — see
[.devcontainer/README.md](.devcontainer/README.md).

## Post-install

1. Add SSH keys to `keys/admin.pub` (used at install time for root access)
2. Generate actual `hardware-configuration.nix` via `nixos-generate-config`
3. Set real `networking.hostId` (use `head -c 8 /etc/machine-id`)
4. Secure Boot keys are auto-enrolled on first boot (local keys only by default;
   set `secure-boot.enrollMicrosoftKeys = true` if your hardware needs MS-signed
   option ROMs). To enroll manually: `sbctl enroll-keys --yes-this-might-brick-my-machine`
5. Wire up replication: terra's first boot generates an SSH key and prints the
   pubkey (`journalctl -u syncoid-keygen`); put it in `keys/syncoid.pub` and
   rebuild luna
