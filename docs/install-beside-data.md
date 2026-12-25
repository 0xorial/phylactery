# Install beside existing data

A disk that already has partitions can keep them: the installer puts phylactery's partitions into the free space.
It asks after the choice of the disk:

```text
nvme-Samsung_SSD_990_PRO_2TB_... (1863 GiB) is not empty:
  1  photos  ext4  800 GiB
  free: 1063 GiB

  1) Install in the free space. Not touched: 1.
     New: boot 0.5 GiB, sys 50 GiB, data1 1012.5 GiB
  2) Erase the whole disk, with everything on it
  3) Choose another disk
```

For terra's mirror disk it asks the same.

## Which disks can

| The disk | What the installer offers |
| -------- | ------------------------- |
| is empty | the whole disk, without a question |
| has a GPT table and enough free space in one block | 1, 2 and 3 |
| has too little free space in one block | 2 and 3, with the size that is needed: 60.5 GiB for terra, 110.5 GiB for luna, 10 GiB for terra's mirror disk |
| has an MBR table, or a file system without a partition table | 2 and 3 |
| has a partition with a name that phylactery needs (`disk-disk1-ESP`, `sys`, `data1`, `data2`, `store`) | 2 and 3; after a rename of that partition also 1. An earlier install on the whole disk has these names |
| has a ZFS pool with the name of phylactery's (`tank` for terra, `store` for luna) | 2 and 3; after a rename of that pool (`zpool import tank other`, `zpool export other`) also 1 |
| has phylactery's partitions from an earlier install beside data, finished or not | 1 replaces those and leaves the others |

The installer makes no partition smaller. Free space has to be there before.

The names have to be free on the whole machine. When a disk that was not chosen has a partition or a pool with one of
them, the installer names it and stops before anything is changed. A pool inside an encrypted volume that is not open does
not count.

## What is not done to the other partitions

They are not mounted, not encrypted and not backed up; the console on the stick shows their names and nothing more. Whoever takes the disk can read them,
unless they are encrypted by themselves. To use one on the installed system, add a `fileSystems` entry to the site's configuration.

Before the install, have a copy of the data elsewhere. The installer compares the partition table before and after and stops
where another entry changed; it is not a protection against a power cut or a failing disk.

## From your own flake

A rebuild does not need to know: the installed system is the same as on a whole disk. disko's script is not, and who runs it
by hand on such a disk needs the option, or the disk is erased:

```nix
phylactery.disks.beside = [ "disk1" ];
```

The installer writes it into `/etc/phylactery/disks.json` as `"beside": ["disk1"]`.
