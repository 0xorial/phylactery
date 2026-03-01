# NixOS Terra/Luna - Requirements

## Hosts

### Terra (primary server)
- **Disk 1**: boot + sys + data
- **Disk 2**: data only
- **Data**: ZFS mirror (RAID1) across both disks
- **Docker**: installed, container volumes on ZFS

### Luna (backup server)
- **Disk 1**: boot + sys + store
- **Receives**: rsync backup from Terra every 24h

## Security

### Encryption
- All partitions encrypted with LUKS (except boot)
- TPM auto-unlock on boot
- Password fallback if TPM fails

### Secure Boot
- Boot partitions signed (lanzaboote)
- Keys enrolled automatically on first boot

## Deployment

### Single command deployment
- `./deploy.sh <host>` does everything
- Auto-detects target architecture
- Interactive disk selection

### Deployment sequence
1. **deploy.sh**: nixos-anywhere installs system, creates LUKS with temp password
2. **deploy.sh**: enrolls TPM keys (while disks still accessible with temp password)
3. **deploy.sh**: reboots target
4. **First boot**: TPM unlocks disks, system enrolls Secure Boot keys into firmware
5. **User**: enables Secure Boot in BIOS (one-time manual step)
6. **Second boot**: TPM re-enrolls with new PCR values (Secure Boot changes them), done

### Testing
- Must work on macOS (Lima VMs for aarch64-linux)
- Minimal ISO for bootstrapping targets

## Post-deployment

### Incremental updates
- `nixos-rebuild switch --flake .#<host> --target-host root@<ip>`
- System tracks git revision of config used to build it
