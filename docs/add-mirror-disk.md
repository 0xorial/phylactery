# Adding the data mirror to terra later

terra installed with one disk has `tank` as a single-device pool. Converting it
to a mirror is an online operation: no reinstall, no downtime, no data move.

**What the mirror does and does not cover.** Only `/data`. The ESP and the
encrypted root live on disk1 alone, so losing disk1 still costs you the system
even afterwards — the pool is what survives. Until you do this, ZFS detects
corruption (checksums, scrub) but cannot repair it: there is no second copy.

**You need the recovery passphrase** printed at install time. There is no way to
add an encrypted disk to this pool without it.

**Do not reboot between steps 5 and 6.** The rebuilt system opens one volume more
than the volume list names; until `tpm-enroll` has written the new list, a boot asks
for the passphrase, and a headless box waiting at a passphrase prompt is a trip to
the machine.

## 1. Identify the new disk

```bash
ls -l /dev/disk/by-id/
```

Take the stable `by-id` name (not `/dev/sdX`). Its data partition must be **at
least as large** as disk1's `data1`, or `zpool attach` refuses.

## 2. Partition it

This erases the disk. On one that holds something else, leave out `--zap-all` and use
the next free number (`sgdisk -n 0:0:0 -c 0:data2`, which takes the largest free block), and add
`"beside": ["disk2"]` in step 5, so that disko's script does not have the disk.

The partition label must be exactly `data2` — the generated crypttab and
`tpm-unlock.devices` both find it as `/dev/disk/by-partlabel/data2`.

```bash
sgdisk --zap-all /dev/disk/by-id/<new-disk>
sgdisk -n 1:0:0 -c 1:data2 /dev/disk/by-id/<new-disk>
```

## 3. Encrypt it with the same passphrase

```bash
cryptsetup luksFormat --type luks2 /dev/disk/by-partlabel/data2
cryptsetup open /dev/disk/by-partlabel/data2 data2-crypt
```

## 4. Attach it to the pool

```bash
zpool attach tank data1-crypt /dev/mapper/data2-crypt
zpool status tank        # resilver progress; the pool stays usable throughout
```

`data1-crypt` is the existing vdev name as `zpool status` prints it — the LUKS
mapper, not the raw partition.

## 5. Declare it, then rebuild

Add the disk to `hosts/terra/disks.json`:

```json
{
  "disk1": "<existing-disk-id>",
  "disk2": "<new-disk-id>"
}
```

That single key flips four things: the disk2 layout appears in
`hosts/terra/disko.nix`, the pool declaration becomes `mode = "mirror"`, `data2-crypt`
joins `tpm-unlock.devices` so it unlocks unattended, and it becomes the last in
`tpm-unlock.order`, which leaves the TPM slots of the others valid.

```bash
nixos-rebuild switch --flake .#terra-x86_64-linux --target-host root@terra
```

`disks.json` is gitignored, so keep a note of the ids somewhere — a rebuild from
a fresh clone needs them.

## 6. Enroll the TPM, before rebooting

`tpm-auto-enroll` cannot do this for you: it enrolls with the first-boot key, which
was removed once the original volumes were bound ([key-slots.md](key-slots.md)). On
terra, after the rebuild; it asks for the recovery passphrase:

```bash
tpm-enroll
```

If it answers that this boot's initrd is from before the update, terra has not started
once with the volume check: reboot now, type the passphrase if it asks, and run it then.

It tries the passphrase on every volume before it changes anything, signs a volume
list that includes `data2-crypt`, and binds the volumes whose TPM slot does not fit
that list: here the new one alone. Verify:

```bash
phylactery-luks-slots /dev/disk/by-partlabel/data2    # recovery_and_tpm 1 0
```

From then on a generation from before step 5 asks for the passphrase when you boot
it: the list names a volume it does not open.

## 7. Confirm, then reboot

```bash
zpool status tank        # mirror-0 with two devices, resilver done
```

Only reboot once `tpm-enroll` has finished without an error and the resilver is done.
After the reboot, `zpool status` should come up ONLINE with no passphrase prompt, and
`systemctl status tpm-unlock-status` should have passed: until that boot it says that
the volumes were not checked since the enrollment.

## When a disk dies

The machine waits for the disk (90 seconds, systemd's default), says `NO DISK for` with the volume's name, and
asks for the recovery passphrase, without a time limit: a boot with a missing disk is not
checked and opens nothing from the TPM ([key-slots.md](key-slots.md)). It starts with the mirror degraded;
the import first tries 60 times to find the pool complete (fixed in NixOS's `zfs.nix`),
which took 200 seconds in a VM.

Replace the disk: steps 1 to 3, then

```bash
zpool status tank                                              # the name or number of the missing half
zpool replace tank <missing half> /dev/mapper/data2-crypt      # in place of `zpool attach`
tpm-enroll
systemctl reboot
```

The swap test does this from the boot of the `-firstboot` entry, on the layout with two
data disks. Or take the disk out of `disks.json`, rebuild, run `tpm-enroll`, and reboot
(not tested).
