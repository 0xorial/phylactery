# NixOS Terra & Luna

Two-host NixOS setup with encrypted ZFS and TPM unlock.

## Hosts

### Terra (primary)
- 2 HDDs: sda (boot+sys+data), sdb (data mirror)
- ZFS mirror pool `tank` for data
- Docker with storage on ZFS
- Daily rsync backup to luna

### Luna (backup)
- Single disk: boot+sys+store
- ZFS pool `store` for backups
- Rsync daemon receiving terra backups

## Features
- **Secure Boot**: Auto-generated keys, signed boot via lanzaboote
- **TPM Unlock**: Auto-enrolls on first boot (PCR 0+7), password fallback
- **ZFS**: Compression, snapshots (sanoid), auto-scrub

## Installation

```bash
# Boot NixOS installer, then:
nix run github:nix-community/disko -- --mode disko ./hosts/terra/disko.nix
nixos-install --flake .#terra
```

First boot will automatically:
1. Create secure boot keys (`/etc/secureboot`)
2. Enroll TPM keys for all LUKS devices

## Testing

```bash
# One-time: start linux-builder in background
nix --extra-experimental-features "nix-command flakes" run nixpkgs#darwin.linux-builder &

# Run tests
./test/run-tests.sh
```

Tests: boot, SSH, Docker (terra), rsync daemon (luna), network, backup flow.

## Post-install

1. Add SSH keys to `hosts/*/default.nix`
2. Generate actual `hardware-configuration.nix` via `nixos-generate-config`
3. Set real `networking.hostId` (use `head -c 8 /etc/machine-id`)
4. Enroll secure boot keys in UEFI (one-time): `sbctl enroll-keys --microsoft`
