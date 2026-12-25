# An install goes beside partitions that hold data

2026-12-25, ticket #29. The user: "how hard is it to add support for installing on drives that have another
partition and not touching it, installing just beside ?" On what the other partition holds: "Only data". After the
plan and the screen: "Build it".

## The finding

disko takes a disk as a whole. It numbers its partitions 1, 2, 3; where a number is taken it renames the partition
that has it, and formats what then carries the name `sys` or `data1` (disko 71a3fc9, `gpt.nix` and `luks.nix`).
`destroy = false` alone would have destroyed the data it was meant to keep.

## Chosen

- After the choice of a disk that is not empty, a screen with its partitions and the free space: install in the free
  space, erase the whole disk, or choose another disk. An empty disk gets no question.
- The installer makes the partitions (`bootstrap/partitions.py`), in the largest free block. disko gets each of them by its
  name and never the disk (`modules/disk-layout.nix`, `phylactery.disks.beside`). The installed system is the same both ways.
- `hosts/<host>/partitions.json` has the names, sizes and types, for disko and for the installer.
- Phylactery's partitions on such a disk have a partition UUID that starts with `5048594c`. Only those are replaced by a later
  install. The name does not count: a partition of somebody else can be called `sys`.
- After the table is written it is read back. Where the entry of another partition differs, the install stops before
  anything is formatted.
- The start and the end of each new partition are overwritten with zeros: disko does not format where it finds a
  LUKS header or a file system, and the free space can hold one of an earlier install.
- A partition name that the layout needs may exist once on the machine, also on disks that were not chosen: the system
  finds its volumes by these names. The installer names the other partition and stops. This holds for an install on a whole disk too.
- The same for the name of the ZFS pool. disko runs `zpool import -f tank` before it makes one (`zpool.nix`), so it would have opened a pool of somebody
  else with that name, on any disk of the machine, and put the system's datasets into it. Until now nothing stopped that in an install on a whole disk either.
- The search for the config volume (`bootstrap/config-volume.sh`) mounts every FAT and ext file system read-only, so also the
  partition that stays. An ext3 or ext4 that was not unmounted cleanly is written to by that: the mount replays its journal. It is now mounted with `noload`.
- The recovery passphrase goes to the volumes of the layout, by name. Before, it went to every LUKS partition of the disk.
- At least 10 GiB for the last partition (`data1`, `data2`, `store`): 60.5 GiB free for terra, 110.5 GiB for luna.

## Rejected

- To make a partition smaller. Free space is a condition.
- disko on the whole disk with `destroy = false`: the finding above.
- To mount, encrypt or back up the other partition.
- Another operating system on the disk: Secure Boot keys and the boot menu are a different job.
- A disk with an MBR table: it would have to be converted, which changes the table of somebody else.

## Later

An install on a whole disk leaves partitions without the mark, so a later install does not offer to replace only
those; it erases the disk, as before. The two-disk layout (#1) can use the same list of partitions.
