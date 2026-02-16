# Terra disk layout (with LUKS encryption):
# - disk1: boot (512M) + sys (10G, LUKS) + data1 (LUKS + ZFS)
# - disk2: data2 (LUKS + ZFS mirror of data1)
#
# Disk IDs are read from disks.json (updated by deploy.sh)
{ lib, ... }:

let
  disks = builtins.fromJSON (builtins.readFile ./disks.json);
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
              size = "10G";
              label = "sys";
              content = {
                type = "luks";
                name = "sys-crypt";
                passwordFile = "/tmp/luks-password";
                settings.allowDiscards = true;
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
                passwordFile = "/tmp/luks-password";
                settings.allowDiscards = true;
                content = {
                  type = "zfs";
                  pool = "tank";
                };
              };
            };
          };
        };
      };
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
                passwordFile = "/tmp/luks-password";
                settings.allowDiscards = true;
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
        mode = "mirror";
        rootFsOptions = {
          compression = "zstd";
          acltype = "posixacl";
          xattr = "sa";
        };
        mountpoint = "/data";
        
        datasets = {
          docker = {
            type = "zfs_fs";
            mountpoint = "/data/docker";
          };
        };
      };
    };
  };
}
