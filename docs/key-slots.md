# Key slots of the encrypted volumes

A LUKS volume opens with any key that has a slot in its header. After an install
three keys exist, each with its own slot on every volume:

| Key | Usual slot | Where it is | How long |
|-----|-----------|-------------|----------|
| first-boot key, 32 random bytes | 0 | `LUKSKEY.BIN` on the unencrypted ESP | until boot 2 |
| recovery passphrase, 32 hex characters | 1 | on paper: printed once by the installer, written to no disk | permanent |
| TPM | 2 | sealed in the header, released by this machine's TPM under PCR 7; made on boot 2 | permanent |

The slot numbers are what a fresh install gets; nothing relies on them. The header
does not say what a slot's key is: a slot that a `systemd-tpm2` token points to is
the TPM's, the slot that is left is called the recovery slot.

`phylactery-luks-slots <device>` prints the state, the TPM slots and the others:

```
# phylactery-luks-slots /dev/disk/by-partlabel/sys
recovery_and_tpm 2 1
```

## What tpm-auto-enroll does on boot 2

Bind the TPM on every volume, check that every volume has a TPM slot and a
recovery slot, switch the boot default to the TPM-only profile, remove the
first-boot key's slot from every volume, overwrite and delete `LUKSKEY.BIN`, trim
the ESP. A copy of the file, or its bytes read back from the disk, opens nothing
after that. The order, and what a power loss between two steps leaves, is written
at the top of the tool in [modules/tpm-unlock.nix](../modules/tpm-unlock.nix).

It removes nothing while any volume lacks a recovery slot or a TPM slot. It then
fails, and its last journal line names the volume and the command:

```bash
cryptsetup luksAddKey --key-file /boot/LUKSKEY.BIN <device>   # asks for the new recovery passphrase
systemctl restart tpm-auto-enroll
```

## States

`tpm-unlock-status`, the banner above the login prompt and the status document
report `secured` only when every volume is in the first state.

| State | Slots | What to do |
|-------|-------|------------|
| `recovery_and_tpm` | one TPM slot, one other | nothing |
| `no_tpm` | no TPM slot | boot 1 and 2: `tpm-auto-enroll` binds it. Later: `tpm-enroll` |
| `extra_slot` | more than one of a kind | see below |
| `no_recovery` | TPM slots only | `systemd-cryptenroll --unlock-tpm2-device=auto --password <device>` |

**An extra slot.** Find the recovery slot, then remove the others that are not the
TPM's:

```bash
cryptsetup open --test-passphrase -v <device>    # type the recovery passphrase: "Key slot 1 unlocked."
cryptsetup luksKillSlot <device> <slot>          # asks for the recovery passphrase again
```

More than one TPM slot: `tpm-enroll --force` replaces all of them with one, on
every volume.

After any change of slots, an older LUKS header backup still opens with the keys
it was taken with: take new backups and destroy the old ones (#6).

## An install made before the two keys were separated

Until #13 the installer used one secret for both: the recovery passphrase itself
was in `LUKSKEY.BIN` on the ESP. Deleting that file did not erase it, so whoever
holds the disk may read the passphrase from the ESP. The slots do not show this:
such a volume has one TPM slot and one other, and reports `secured`.

**Already enrolled** (`LUKSKEY.BIN` is gone): replace the passphrase on every
volume. As root, with the current passphrase at hand:

1. Make a new passphrase and write it down before using it:

   ```bash
   od -An -tx1 -N16 /dev/urandom | tr -d ' \n'; echo
   ```

2. On every volume of `tpm-unlock.devices` (the mirror disk too):

   ```bash
   cryptsetup luksChangeKey <device>                # the current passphrase, then the new one twice
   cryptsetup open --test-passphrase -v <device>    # the new one: "Key slot N unlocked."
   cryptsetup open --test-passphrase <device>       # the old one: "No key available with this passphrase."
   ```

   The TPM slot is not touched; the box keeps booting unattended. Stopped halfway,
   some volumes open with the old passphrase and some with the new: keep both until
   the last check has passed on the last volume.

3. Take new LUKS header backups and destroy the old ones: an old backup still opens
   with the old passphrase (#6).

4. `fstrim -v /boot`. What is left of the old file on the ESP opens nothing now.

5. `systemctl restart tpm-unlock-status` passes: one TPM slot, one other, on every
   volume.

This replaces the passphrase, not the key the data is encrypted with. Someone who
already copied a header together with the old passphrase can still decrypt the disk;
only `cryptsetup reencrypt` ends that.

**Not enrolled yet** (`LUKSKEY.BIN` is still on the ESP): update to this version.
`tpm-auto-enroll` then finds that the file's key is the only one and stops with the
`luksAddKey` command above. Give it a new passphrase, on every volume, and restart
the unit; it removes the old one together with the file.
