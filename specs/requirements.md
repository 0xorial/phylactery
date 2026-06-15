# NixOS Terra/Luna - Requirements

## Hosts

### Terra (primary server)

- **Disk 1**: boot + sys + data
- **Disk 2**: data only
- **Data**: ZFS mirror (RAID1) across both disks
- **Docker**: installed, container volumes on ZFS

### Luna (backup server)

- **Disk 1**: boot + sys + store
- **Receives**: ZFS replication (zfs send/receive via syncoid) from Terra every
  24h — rsync was rejected: it has no end-to-end integrity story and destroys
  point-in-time history

## Security

### Encryption

- All partitions encrypted with LUKS (except boot)
- TPM auto-unlock on boot (bound to PCR7 only - Secure Boot state)
- Password fallback if TPM fails

### Secure Boot

- Boot partitions signed (lanzaboote)
- Keys enrolled automatically on first boot

### TPM enrollment sequence

1. Install with temporary LUKS password
2. Reboot into installed system (password prompt)
3. Enroll Secure Boot keys into firmware
4. Enroll TPM with PCR7
5. Done - subsequent boots unlock via TPM

## Deployment

We will have all deployment logic in the installer in our bootstrap.iso.
On boot it will first check if it is a reboot after the installation. (Installation might require a reboot to be able to perform erollment of TPM unlock keys to LUKS)
If it is, it will finilize installation (if needed) and load installed OS.
If not it will ask user (or autoguess based on number of HDDs and tell user) if it's terra or luna. If it is terra it will also ask to map the drives. It should also have a way to "exit" into standard installer iso shell.

### Testing

- Must work on macOS (Lima VMs for aarch64-linux)
- Minimal ISO for bootstrapping targets

## Post-deployment

### Incremental updates

- `nixos-rebuild switch --flake .#<host> --target-host root@<ip>`
- System tracks git revision of config used to build it
