# Adding the data mirror to terra later

terra installed with one disk has `tank` as a single-device pool. Converting it
to a mirror is an online operation: no reinstall, no downtime, no data move.

**What the mirror does and does not cover.** Only `/data`. The ESP and the
encrypted root live on disk1 alone, so losing disk1 still costs you the system
even afterwards — the pool is what survives. Until you do this, ZFS detects
corruption (checksums, scrub) but cannot repair it: there is no second copy.

**You need the recovery passphrase** printed at install time. There is no way to
add an encrypted disk to this pool without it.

**Do not reboot between steps 4 and 5.** Until the TPM is enrolled, the new
volume only opens with the passphrase, and a headless box waiting at a
passphrase prompt is a trip to the machine.

## 1. Identify the new disk

```bash
ls -l /dev/disk/by-id/
```

Take the stable `by-id` name (not `/dev/sdX`). Its data partition must be **at
least as large** as disk1's `data1`, or `zpool attach` refuses.

## 2. Partition it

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

## 5. Enroll the TPM, before rebooting

`tpm-auto-enroll` cannot do this for you. It enrolls using the first-boot key
staged on the ESP, and that key was removed once the original volumes were
bound ([key-slots.md](key-slots.md)). So enroll by hand; it will prompt for the
recovery passphrase:

```bash
systemd-cryptenroll --tpm2-device=auto --tpm2-pcrlock= --tpm2-pcrs=7 \
  /dev/disk/by-partlabel/data2
```

`--tpm2-pcrlock=` empty is **required**, not decoration. Since systemd v256
`cryptenroll` otherwise binds to `/var/lib/systemd/pcrlock.json`, which is not
in the initrd, and the volume then fails to unseal at boot with `Invalid
argument` even though PCR7 matches.

Verify that it holds the recovery slot and the TPM slot before going further:

```bash
phylactery-luks-slots /dev/disk/by-partlabel/data2    # recovery_and_tpm 1 0
```

## 6. Declare it, then rebuild

Add the disk to `hosts/terra/disks.json`:

```json
{
  "disk1": "<existing-disk-id>",
  "disk2": "<new-disk-id>"
}
```

That single key flips three things: the disk2 layout appears in
`hosts/terra/disko.nix`, the pool declaration becomes `mode = "mirror"`, and
`data2-crypt` joins `tpm-unlock.devices` so it unlocks unattended.

```bash
nixos-rebuild switch --flake .#terra-x86_64-linux --target-host root@terra
```

`disks.json` is gitignored, so keep a note of the ids somewhere — a rebuild from
a fresh clone needs them.

## 7. Confirm, then reboot

```bash
zpool status tank        # mirror-0 with two devices, resilver done
tpm-unlock-status        # should pass
```

Only reboot once the TPM token is present and the resilver has finished. After
the reboot, `zpool status` should come up ONLINE with no passphrase prompt.
