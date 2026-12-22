# Phylactery - Requirements

Two-host NixOS setup (`terra` primary, `luna` backup).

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
- Unattended boot via two profiles: a `firstboot` specialisation (initrd unlocks
  via an ESP key file) until the TPM is bound, then a clean default profile
  (TPM-only crypttab) - a key file in the crypttab breaks the TPM2 unseal, so the
  steady state must be clean
- TPM auto-unlock on boot, bound to the Secure Boot state (PCR 7) and to the volumes
  opened before (PCR 15); a kernel update needs no new enrollment
- A boot with a signed volume list compares every volume with it, and one that was
  swapped stops the boot before anything is mounted (#12). A boot without one (no list,
  a missing disk, the `firstboot` profile) opens nothing from the TPM and compares
  nothing: it needs the recovery passphrase
- Recovery passphrase fallback if TPM fails; never written to a disk
- After enrollment every volume holds two key slots: recovery passphrase and TPM

### Secure Boot

- Boot partitions signed (lanzaboote)
- Keys enrolled automatically on first boot

### TPM enrollment sequence

1. Install with two random secrets, each with a key slot on every volume: a
   first-boot key, staged on the ESP as `LUKSKEY.BIN`, and the recovery
   passphrase, printed once; select the `firstboot` profile as the boot default
2. Reboot into installed system — unattended (firstboot profile unlocks via the ESP key file)
3. Enroll Secure Boot keys into firmware
4. Once Secure Boot is enforcing, sign the volume list, bind the TPM, clear the `firstboot`
   boot-entry override, remove the first-boot key's slot from every volume, and
   wipe `LUKSKEY.BIN`
5. Done - subsequent boots use the clean default profile and unlock via TPM
   (recovery passphrase as fallback)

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
