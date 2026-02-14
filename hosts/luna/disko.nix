# Luna disk layout:
# - disk1: boot (ESP) + sys (encrypted root) + store (ZFS)
#
# BEFORE DEPLOYING: Boot target from ISO, run `ls -la /dev/disk/by-id/`
# and replace the device path below with actual disk ID.
{ lib, ... }:

{
  disko.devices = {
    disk = {
      disk1 = {
        type = "disk";
        # TODO: Replace with actual disk ID, e.g.:
        # device = "/dev/disk/by-id/ata-Samsung_SSD_850_EVO_S1234567890";
        device = "/dev/disk/by-id/REPLACE_WITH_DISK_ID";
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
              size = "100G";
              content = {
                type = "luks";
                name = "sys-crypt";
                settings = {
                  allowDiscards = true;
                };
                content = {
                  type = "filesystem";
                  format = "ext4";
                  mountpoint = "/";
                };
              };
            };
            store = {
              size = "100%";
              content = {
                type = "luks";
                name = "store-crypt";
                settings = {
                  allowDiscards = true;
                };
                content = {
                  type = "zfs";
                  pool = "store";
                };
              };
            };
          };
        };
      };
    };
    
    zpool = {
      store = {
        type = "zpool";
        rootFsOptions = {
          compression = "zstd";
          "com.sun:auto-snapshot" = "true";
          acltype = "posixacl";
          xattr = "sa";
        };
        mountpoint = "/data";
        
        datasets = {
          backup = {
            type = "zfs_fs";
            mountpoint = "/data/backup";
          };
          "backup/terra" = {
            type = "zfs_fs";
            mountpoint = "/data/backup/terra";
          };
        };
      };
    };
  };
}

