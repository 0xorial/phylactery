# Key slots of the encrypted volumes

A LUKS volume opens with any key that has a slot in its header. After an install
three keys exist, each with its own slot on every volume:

| Key | Usual slot | Where it is | How long |
|-----|-----------|-------------|----------|
| first-boot key, 32 random bytes | 0 | `LUKSKEY.BIN` on the unencrypted ESP | until boot 2 |
| recovery passphrase, 32 hex characters | 1 | on paper: printed once by the installer, written to no disk | permanent |
| TPM | 2 | sealed in the header, released by this machine's TPM under the policy below; made on boot 2 | permanent |

The slot numbers are what a fresh install gets; nothing relies on them. The header
does not say what a slot's key is: a slot that a `systemd-tpm2` token points to is
the TPM's, the slot that is left is called the recovery slot.

`phylactery-luks-slots <device>` prints the state, the TPM slots and the others:

```
# phylactery-luks-slots /dev/disk/by-partlabel/sys
recovery_and_tpm 2 1
```

## When the TPM releases a key

The initrd opens the volumes one after the other, in the order of `tpm-unlock.order`,
the root's first. The TPM slot of a volume opens only when

- Secure Boot enforces the keys it was enrolled with (PCR 7),
- nothing was loaded beside the signed image (PCR 12 and 13 are zero), and
- the volumes opened before it are the enrolled ones (PCR 15).

Before the first unlock `phylactery-volume-check` decides which kind of boot this is.

**A checked boot:** the volume list, `EFI/phylactery/volumes` on the ESP, is there and
signed with the Secure Boot `db` key. After each unlock PCR 15 is extended with what was
opened and compared with the list. A volume that is not the enrolled one stops the boot
before anything is mounted: the console shows its name and the cause, and the machine
powers off after a minute.

**A boot that is not checked:** no list, a refused one, a missing disk, the `-firstboot`
entry. No TPM slot opens in it, and no volume is compared. The console says `THIS BOOT
DOES NOT CHECK ITS VOLUMES` and names them, then asks for the recovery passphrase.

A boot that finds something loaded beside the signed image (PCR 12 or 13 not zero) stops
before it asks for anything, whichever entry was chosen.

How it works and what was rejected: [modules/volume-check.nix](../modules/volume-check.nix)
and [the decision](../decisions/2026-12-22-volume-list-signed-on-the-esp.md).

Once the system is up, no TPM slot opens: `systemd-cryptenroll
--unlock-tpm2-device=auto` and `cryptsetup open --token-only` fail.

### When the machine asks for the passphrase

**A passphrase typed into a boot that is not checked is not protected.** Somebody who
held the machine can have put a disk of their own in it and deleted the list: the
machine then asks, and the passphrase goes to them. Type it when you know the cause:

| Cause | Tested |
|-------|--------|
| a disk is dead, missing or replaced | yes |
| the disk with the ESP is dead (a root on two disks) | yes |
| a new TPM or board | the TPM yes, a board no |
| new Secure Boot keys: the first boot with them always asks; run `tpm-enroll` in that boot | no |
| `tpm-unlock.order` or the set of volumes changed, and `tpm-enroll` did not run before the reboot | no |
| the `-firstboot` entry was chosen | yes |
| a generation whose volumes are not those of the list | no |
| a generation from before #12, after `tpm-enroll`: from the second volume on | no |
| `kexec` | no |

None of these: somebody else may have changed a disk. Do not type it. Take the disks to
a machine or a stick you trust.

When the cause is known: type it (a mistyped one is asked for again), run `tpm-enroll`
(`--force` when it says that everything fits), reboot.

**When a disk is dead, missing or replaced,** every entry starts with the passphrase; the
default one waits 90 seconds for the disk first. Then bring the disks in order
([add-mirror-disk.md](add-mirror-disk.md)), run `tpm-enroll` and reboot. A machine with a
missing disk does not start unattended.

**When the boot stops because of the TPM** (listed by the firmware and not working), the
`-firstboot` entry goes on without it and asks.

`tpm-enroll` tries the recovery passphrase on every volume before it changes anything,
then writes the list and gives every volume whose TPM slot does not fit it a new one.
It needs the `db` key (`tpm-unlock.signKeyFile`), which is on the encrypted root. It
refuses to run, and changes nothing, when

- the running boot's initrd is from before #12: reboot into the present system first;
- this boot measured no volume into PCR 15: the slots would not open in the next one;
- PCR 12 or 13 is not zero, or the ESP is not mounted;
- it is given names that are not the configured volumes in their order.

## What tpm-auto-enroll does on boot 2

Sign the volume list, bind the TPM on every volume, check that every volume has a TPM slot and a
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
report `secured` only when every volume is in the first state and the volumes of this
boot were checked.

| State | Slots | What to do |
|-------|-------|------------|
| `recovery_and_tpm` | one TPM slot, one other | nothing |
| `no_tpm` | no TPM slot | boot 1 and 2: `tpm-auto-enroll` binds it. Later: `tpm-enroll` |
| `extra_slot` | more than one of a kind | see below |
| `not_in_order` | one TPM slot, one other; the TPM's is not bound to PCR 15 | an install from before #12, see below |
| `no_recovery` | TPM slots only | see below |

What the initrd wrote about its check is in `/run/phylactery/volume-check` until the
next boot:

| State | Meaning | What to do |
|-------|---------|------------|
| `checked` | every volume is the enrolled one | nothing |
| `first_boot_profile` | the `-firstboot` entry was used | boots 1 and 2: nothing. After a disk change: `tpm-enroll`, reboot. Else: reboot |
| `not_recorded` | no volume list on the ESP | `tpm-enroll --force`, reboot |
| `esp_not_mounted` | the initrd did not mount the ESP | `journalctl -b -g phylactery-esp` has the cause; reboot |
| `list_not_used` | the list was refused; `reason` says why | `tpm-enroll --force`, reboot, if you know the reason: new Secure Boot keys, other volumes, kexec |
| `disk_missing` | no disk for the volumes in `reason` | put it back and reboot, or replace it ([add-mirror-disk.md](add-mirror-disk.md)) |
| `no_tpm` | this machine shows no TPM | check the firmware setup |
| `no_sha256_pcrs` | the TPM has no SHA-256 PCRs | check the firmware setup |
| `tpm_unusable` | the TPM is listed and does not work; `reason` says how | check the firmware setup, or a new board |
| `enrolled_since` | `tpm-enroll` ran after this boot | reboot |
| `checking` | the check did not reach the last volume | `journalctl -b -u 'phylactery-volume-check*'` |
| no file | the initrd is from before #12 | reboot into the present system |

**No recovery slot.** The TPM opens the volume only while the machine starts, so no
slot can be added to it later: copy the data off, then create the volume again (a half
of a mirror: as a new disk, [add-mirror-disk.md](add-mirror-disk.md)). Only a slot from
before #12, bound to PCR 7 alone, still opens in the running system:
`systemd-cryptenroll --unlock-tpm2-device=auto --password <device>`.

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

## An install made before the volumes were checked

Until #12 the TPM slots were bound to PCR 7 alone: whoever holds the machine can put a
volume of their own in the place of a real one, start the signed system with it, and
get the keys of the others from the TPM. After the update such an install boots
unattended as before; `tpm-unlock-status` fails and the banner says `NOT BOUND TO THE
DISKS`. With the recovery passphrase at hand, as root:

```bash
systemctl reboot                       # into the updated system; unattended as before
tpm-enroll                             # asks for the recovery passphrase
systemctl reboot
systemctl status tpm-unlock-status     # after the reboot: passed
```

The first reboot shows that this machine measures its volumes; `tpm-enroll` refuses
without it. Then take new LUKS header backups and destroy the old ones: an old header
still has the slot under PCR 7 alone.

The generations signed before the update ask for the passphrase at the second volume from
then on. They do not check the volumes: somebody who starts one of them with a root of
their own still gets the key of the real root volume from the TPM (#17).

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
