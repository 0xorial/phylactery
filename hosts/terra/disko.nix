# Terra disk layout (with LUKS encryption):
# - disk1: boot (512M) + sys (50G, LUKS) + data1 (LUKS + ZFS)
# - disk2 (OPTIONAL): data2 (LUKS + ZFS mirror of data1)
#
# Disk IDs come from the phylactery.disks options (modules/phylactery.nix):
# the flake's own configs fill them from disks.json when the installer has
# written it; a consumer flake sets them directly.
{ config, lib, ... }:

let
  disks = config.phylactery.disks;

  # The installer's first-boot key: 32 bytes in /tmp/luks-password. It is
  # settings.keyFile and not passwordFile, because disko hands a passwordFile over
  # as "$(cat file)", which drops NUL bytes and trailing newlines, and the key ends in
  # both so that this shows in every install. disko would also
  # put settings.keyFile into boot.initrd.luks.devices, and a key file there breaks
  # the TPM unlock: so initrdUnlock is off, and tpm-unlock.devices (default.nix),
  # which must name every volume below, is what opens them in the initrd.
  # bootstrap/installer.sh adds the recovery passphrase as a second key slot.
  luks = {
    settings = { keyFile = "/tmp/luks-password"; allowDiscards = true; };
    initrdUnlock = false;
  };

  # The second disk is optional. With only `disk1` in disks.json, `tank` is a
  # single-device pool; `zpool attach` converts it to a mirror later, online and
  # without touching the data (docs/add-mirror-disk.md). Note a one-device
  # `mode = "mirror"` is NOT a degraded mirror - `zpool create tank mirror <one>`
  # fails outright - so the mode has to follow the disk count.
  #
  # Either way the mirror only ever covers /data: ESP and root live on disk1
  # alone, so losing disk1 still costs the system (not the pool).
  hasDisk2 = disks.disk2 != null;
in
{
  disko.devices = {
    disk = {
      disk1 = {
        type = "disk";
        device = "/dev/disk/by-id/${disks.disk1}";
        content = {
          type = "gpt";
          partitions = {
            ESP = {
              size = "512M";
              type = "EF00";
              content = {
                type = "filesystem";
                format = "vfat";
                mountpoint = "/boot";
                mountOptions = [ "umask=0077" ];
              };
            };
            sys = {
              size = "50G";
              label = "sys";
              content = {
                type = "luks";
                name = "sys-crypt";
                inherit (luks) settings initrdUnlock;
                content = {
                  type = "filesystem";
                  format = "ext4";
                  mountpoint = "/";
                };
              };
            };
            data1 = {
              size = "100%";
              label = "data1";
              content = {
                type = "luks";
                name = "data1-crypt";
                inherit (luks) settings initrdUnlock;
                content = {
                  type = "zfs";
                  pool = "tank";
                };
              };
            };
          };
        };
      };
    } // lib.optionalAttrs hasDisk2 {
      disk2 = {
        type = "disk";
        device = "/dev/disk/by-id/${disks.disk2}";
        content = {
          type = "gpt";
          partitions = {
            data2 = {
              size = "100%";
              label = "data2";
              content = {
                type = "luks";
                name = "data2-crypt";
                inherit (luks) settings initrdUnlock;
                content = {
                  type = "zfs";
                  pool = "tank";
                };
              };
            };
          };
        };
      };
    };
    
    zpool = {
      tank = {
        type = "zpool";
        mode = if hasDisk2 then "mirror" else "";
        rootFsOptions = {
          compression = "zstd";
          acltype = "posixacl";
          xattr = "sa";
          # legacy => ZFS does NOT auto-mount this; the systemd .mount unit that
          # disko generates from `mountpoint` owns it. Without this, both
          # zfs-mount.service and data.mount race to mount tank at /data; the
          # loser fails, local-fs.target fails, and the box drops to emergency.
          mountpoint = "legacy";
        };
        mountpoint = "/data";
        
        datasets = {
          docker = {
            type = "zfs_fs";
            mountpoint = "/data/docker";
            # Same reason as the pool root: mount via systemd only, no race.
            options.mountpoint = "legacy";
          };
        };
      };
    };
  };
}
