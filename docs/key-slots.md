# Key slots of the encrypted volumes

A LUKS volume opens with any key that has a slot in its header. After an install
three keys exist, each with its own slot on every volume:

| Key | Usual slot | Where it is | How long |
|-----|-----------|-------------|----------|
| first-boot key, 32 bytes, 30 of them random | 0 | `LUKSKEY.BIN` on the unencrypted ESP | until boot 2 |
| recovery passphrase, 32 hex characters | 1 | on paper: printed once by the installer, written to no disk | permanent |
| TPM | 2 | sealed in the header, released by this machine's TPM under the policy below; made on boot 2 | permanent |

The slot numbers are what a fresh install gets; nothing relies on them. The header
does not say what a slot's key is: a slot that a `systemd-tpm2` token points to is
the TPM's, the slot that is left is called the recovery slot. While `LUKSKEY.BIN` is on
the ESP the slot that is left can be the first-boot key's; the status page then calls it
`TPM and one other slot`. `tpm-auto-enroll` tries the file on every volume.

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
entry. PCR 15 is extended before the first unlock, and the boot goes on only when the TPM
gives the extended value back: no TPM slot opens in it. No volume is compared. The console
says `THIS BOOT DOES NOT CHECK ITS VOLUMES` and names them, then asks for the recovery
passphrase. A machine whose firmware lists no TPM starts the same way.

A boot that finds something loaded beside the signed image (PCR 12 or 13 not zero) stops
before it asks for anything, whichever entry was chosen.

A boot has one pass through the initrd: it reaches the root, or the machine powers off.
There is no shell and no second try, since the disks can be others by then.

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
| the TPM is switched off in the firmware setup | yes, a VM without one |
| new Secure Boot keys ([sb-rekey.md](sb-rekey.md)): the first start with them asks, and every one in setup mode; `phylactery-sb-rekey` says in which to go on | yes |
| `tpm-unlock.order` or the set of volumes changed, and `tpm-enroll` did not run before the reboot | no |
| the `-firstboot` entry was chosen | yes |
| a generation whose volumes are not those of the list | no |
| a generation from before #12, after `tpm-enroll`: from the second volume on | no |
| `kexec` | no |

None of these: somebody else may have changed a disk. Do not type it. Take the disks to
a machine or a stick you trust.

When the cause is known: type it (a mistyped one is asked for again), run `tpm-enroll`
(`--force` when it says that everything fits), reboot. The prompt has no time limit.

**When a disk is dead, missing or replaced,** every entry starts with the passphrase, after
waiting 90 seconds for the disk. Then bring the disks in order
([add-mirror-disk.md](add-mirror-disk.md)), run `tpm-enroll` and reboot. A machine with a
missing disk does not start unattended.

### When the boot stops because of the TPM

The firmware lists a TPM, and it does not answer, has no device in Linux, has no SHA-256
PCRs, or PCR 15 did not take a value. Every entry stops then, `-firstboot` too: a boot
that goes on without having extended PCR 15 leaves the TPM ready to give its keys to
whatever system starts, and somebody who holds the machine can bring that about. The ways
in, both with the recovery passphrase:

1. Switch the TPM off in the firmware setup (names differ: `Security Device Support`, `TPM
   Device`, `fTPM`, `PTT`). Every entry then asks for the passphrase, and the system runs as
   before; `tpm-unlock-status` fails with `no_tpm`. Switch it on again after the repair; if
   it is a new TPM, `tpm-enroll` and reboot. (Tested in a VM without a TPM. A firmware that
   lists a TPM it was told to switch off leaves only the second way.)
2. The installer stick: `Unlock` opens every volume read-only, `Shell` is a root shell. The
   stick is not signed: switch Secure Boot off for it, without deleting the keys.

`The TPM has no SHA-256 PCRs`: switch that PCR bank on in the firmware setup.

### When the initrd cannot start the system

`THE BOOT STOPS HERE. The initrd could not start the system` names the units that failed,
the last lines each wrote and the kernel's last errors, for example a root file system that
does not mount or a root pool that is not found. The machine powers off after a minute.

- After an update: an older entry of the boot menu.
- Else the installer stick, with the recovery passphrase (Secure Boot off for it, see
  above): repair as below, or the restore from luna.

**A repair on the stick.** `Unlock` opens the volumes and pools read-only: enough to read
and to copy, not to repair. In `Shell`, when `Unlock` ran before, first take back what it
opened:

```bash
umount -R /mnt/phylactery/sys
zpool export -a
ls /dev/mapper                                   # the volumes that are open
cryptsetup close <name>                          # each of them
```

Then open what the repair needs, writable. When the root is on two disks, both of its
volumes (`sys1` as `sys1-crypt`, `sys2` as `sys2-crypt`):

```bash
cryptsetup open /dev/disk/by-partlabel/sys sys-crypt     # asks for the recovery passphrase
```

An ext4 root:

```bash
fsck -f /dev/mapper/sys-crypt
```

A ZFS root (the pool `sys`), or another pool that does not import:

```bash
zpool import -f -N -d /dev/mapper sys
zpool status -v sys                              # what is wrong; then the repair
zpool export -a                                  # always, before the reboot
```

A pool that was imported here and not exported is refused at every start of the installed
system, by every boot entry: `cannot import 'sys': pool was previously in use from another
system`. The way out is the stick again: the import above, then the export.

### tpm-enroll

`tpm-enroll` tries the recovery passphrase on every volume before it changes anything,
then writes the list and gives every volume whose TPM slot does not fit it a new one.
It needs the `db` key (`tpm-unlock.signKeyFile`), which is on the encrypted root. It
refuses to run, and changes nothing, when

- the running boot's initrd is from before #12: reboot into the present system first;
- this boot measured no volume into PCR 15: the slots would not open in the next one;
- PCR 12 or 13 is not zero, or the ESP is not mounted;
- it is given names that are not the configured volumes in their order (`tpm-auto-enroll`
  refuses these too).

## What tpm-auto-enroll does on boot 2

Sign the volume list, bind the TPM on every volume, check that every volume has a TPM slot and a
recovery slot, switch the boot default to the TPM-only profile, remove the
first-boot key's slot from every volume, overwrite and delete `LUKSKEY.BIN`, trim
the ESP. A copy of the file, or its bytes read back from the disk, opens nothing
after that. An image of the disk taken before boot 2 is different: its LUKS headers still
have the slot, and with the file beside them it opens the volumes for good; only
`cryptsetup reencrypt` ends that. The order, and what a power loss between two steps leaves, is written
at the top of the tool in [modules/tpm-unlock.nix](../modules/tpm-unlock.nix).

It removes nothing while any volume lacks a recovery slot or a TPM slot. It then
fails, and its last journal line names the volume and the command:

```bash
cryptsetup luksAddKey --key-file /boot/LUKSKEY.BIN <device>   # asks for a NEW recovery passphrase, not the content of the file
systemctl restart tpm-auto-enroll tpm-unlock-status phylactery-console-status
```

## States

`tpm-unlock-status`, the banner above the login prompt and the status document
report `secured` only when every volume is in the first state, the volumes of this
boot were checked, the TPM slots open at the next start, and the record is there that the
recovery passphrase was never on the
ESP ([below](#an-install-made-before-the-two-keys-were-separated)). The page is read
again every minute. The banner and `tpm-unlock-status` say when they were read; after a
change that needs no reboot: `systemctl restart tpm-unlock-status phylactery-console-status`.

The stick reads neither the firmware nor how the last boot went, so it never says
`secured`: it says that the slots are right, or that the enrollment is not finished.

| State | Slots | What to do |
|-------|-------|------------|
| `recovery_and_tpm` | one TPM slot, one other | nothing |
| `no_tpm` | no TPM slot | boot 1 and 2: `tpm-auto-enroll` binds it. Later: `tpm-enroll` |
| `extra_slot` | more than one of a kind, or a FIDO2 or PKCS#11 key's in the place of the recovery slot | see below |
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
| `list_not_used` | the list was refused; `reason` says why | new Secure Boot keys: `phylactery-sb-rekey` ([sb-rekey.md](sb-rekey.md)). Other volumes, kexec: `tpm-enroll --force`, reboot. Else: "When the machine asks for the passphrase" |
| `disk_missing` | no disk for the volumes in `reason` | put it back and reboot, or replace it ([add-mirror-disk.md](add-mirror-disk.md)) |
| `no_tpm` | the firmware lists no TPM | check the firmware setup |
| `enrolled_since` | `tpm-enroll` ran after this boot | reboot |
| `checking` | the check did not reach the last volume | `journalctl -b -u 'phylactery-volume-check*'` |
| no file | the initrd is from before #12 | reboot into the present system |

A boot can have checked its volumes, opened with the passphrase, and the next one asks
again: after a new TPM. The banner says `THE NEXT START WAITS FOR THE PASSPHRASE` and names
the volumes, the page shows it under `Next start`. Run `tpm-enroll`, reboot.

While the Secure Boot keys are being replaced, the banner, `tpm-unlock-status` and the page
say that in place of every other state, and name `phylactery-sb-rekey`: it runs `tpm-enroll`
itself, at the point where the firmware holds the new keys alone. The slots are not compared
until then: `Next start` on the page says so, and the tool says which start asks.

`NO PLATFORM KEY` on the banner: a re-key was taken back with `--undo` after its first run had
deleted the platform key. The next start has Secure Boot off and asks:
`systemctl restart secureboot-enroll`, reboot. On a firmware that takes keys only at a start the restart
does nothing, that start enrolls them, and one more reboot ends it: the banner and `tpm-unlock-status` say which it is.
Before that reboot: "Factory Key Provision" in [sb-rekey.md](sb-rekey.md#when-the-firmware-refuses).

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
systemctl restart tpm-unlock-status phylactery-console-status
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
systemctl status tpm-unlock-status     # after the reboot: one line is left, `no record that the recovery passphrase was never on the ESP`
```

The first reboot shows that this machine measures its volumes; `tpm-enroll` refuses
without it. The line that is left is what the [next section](#an-install-made-before-the-two-keys-were-separated)
is about: every install from before #12 is from before #13 too. Any other line: look it up
under [States](#states) first. Then take new LUKS header backups and destroy the old ones: an old header
still has the slot under PCR 7 alone.

The generations signed before the update ask for the passphrase at the second volume from
then on. They do not check the volumes: somebody who starts one of them with a root of
their own still gets the key of the real root volume from the TPM. New Secure Boot keys end
that: `phylactery-sb-rekey` ([sb-rekey.md](sb-rekey.md)), once on every such install.

## An install made before the two keys were separated

Until #13 the installer used one secret for both: the recovery passphrase itself
was in `LUKSKEY.BIN` on the ESP. Deleting that file did not erase it, so whoever
holds the disk may read the passphrase from the ESP. The slots do not show this: such a
volume has one TPM slot and one other, like any. What tells is a file: the installer
writes `/etc/phylactery/recovery-passphrase-never-on-esp` since #13, and step 3 below
writes it too. Without it `tpm-unlock-status` fails, and it, the banner and the
status page say `no record that the recovery passphrase was never on the ESP`.

Such a machine is from before #12 too. Do the section above first: the header backups of
step 4 then hold the slots that stay.

**Finish the enrollment first** when `LUKSKEY.BIN` is still on the ESP, with the version
that is installed: get Secure Boot enforcing
([the usual cause](technical-challenges.md#key-enrollment-fails-on-real-firmware-efivars-are-immutable-first-bare-metal-install-2026-09-17)),
reboot. Until a TPM slot is there the boot default is the entry the installer chose, so
an update does not change which `tpm-auto-enroll` runs: the installed one binds the TPM
and deletes the file. Then replace the passphrase as below.

If the updated system runs instead, its `tpm-auto-enroll` recognises the file as the
passphrase (32 characters 0-9a-f), removes nothing and fails with these steps: run
`tpm-enroll` with the passphrase on paper, replace it as below, `systemctl restart
tpm-auto-enroll` (it wipes the file). While Secure Boot is off the unit passes and does
nothing.

**Replace the passphrase** on every volume. As root, with the current one at hand:

1. Make a new passphrase and write it down before using it:

   ```bash
   od -An -tx1 -N16 /dev/urandom | tr -d ' \n'; echo
   ```

2. On every volume of `tpm-unlock.devices` (the mirror disk too):

   ```bash
   cryptsetup luksChangeKey <device>    # the current passphrase, then the new one twice
   ```

   The TPM slot is not touched; the box keeps booting unattended. Stopped halfway,
   some volumes open with the old passphrase and some with the new: keep both until
   step 3 has passed.

3. Try both on every volume:

   ```bash
   phylactery-passphrase-replaced       # asks for the old one, then the new one
   systemctl restart tpm-unlock-status phylactery-console-status
   ```

   It names every volume that the old passphrase still opens or the new one does not,
   removes a record from before, and exits 1. When there is none it searches the raw ESP
   for the new passphrase. Found there, it is the one the installer left, and no record is
   written: the two answers were swapped, or step 2 was not done. Not found proves
   nothing, since the bytes can be gone after a trim. Else it writes the record. With
   volumes as arguments (`NAME=<device>`) it tries only these, and writes no record.

4. An old LUKS header still opens with the old passphrase (#6). Take a new backup of
   each volume and keep it on another machine:

   ```bash
   cryptsetup luksHeaderBackup <device> --header-backup-file <file>
   cryptsetup open --test-passphrase --header <old file> <device>    # does an old one open with the old passphrase?
   ```

   Destroy the old ones, also where a snapshot of the dataset they were on or a copy on
   luna still holds them. A mirror disk taken out of service earlier has an old header
   too: erase it (`cryptsetup erase <device>`) or destroy the disk.

5. Optional: `fstrim -v /boot`. What is left of the old file on the ESP opens nothing
   after step 3. `the discard operation is not supported` means that the disk has no
   trim; the replacement is complete without it.

**When the record is not true any more.** It is one file for the machine, and does not say
which volumes or key slots it was written for. Nothing notices when it comes to stand
beside others:

- the root, or `/etc`, was restored onto another install: the record is about the passphrase
  of the install it was made on;
- a LUKS header was restored from a backup: the passphrase from before step 2 may open that
  volume again.

After either: `rm /etc/phylactery/recovery-passphrase-never-on-esp`, then step 3. The old
passphrase is the one from before step 2, or that of the other install. When step 3 names a
volume, go through all steps. After a rollback of the root to before the record
(`no record` again, the volumes unchanged) step 3 alone writes it again.

This replaces the passphrase, not the key the data is encrypted with. Someone who
already copied a header together with the old passphrase can still decrypt the disk;
only `cryptsetup reencrypt` ends that.
