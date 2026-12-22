# Luna disk layout:
# - disk1: boot (ESP) + sys (encrypted root) + store (ZFS)
#
# Disk ID comes from phylactery.disks.disk1 (modules/phylactery.nix): filled
# from disks.json by the flake's own configs when the installer has written it,
# set directly by a consumer flake.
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
              size = "100G";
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
            store = {
              size = "100%";
              label = "store";
              content = {
                type = "luks";
                name = "store-crypt";
                inherit (luks) settings initrdUnlock;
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
          # legacy => ZFS does NOT auto-mount this; the systemd .mount unit that
          # disko generates from `mountpoint` owns it. Without this, both
          # zfs-mount.service and data.mount race to mount store at /data; the
          # loser fails, local-fs.target fails, and the box drops to emergency
          # (the e2e on x86 hit it in phase 3, 2026-09-28). Same as terra.
          mountpoint = "legacy";
        };
        mountpoint = "/data";
        
        datasets = {
          backup = {
            type = "zfs_fs";
            mountpoint = "/data/backup";
            # Same reason as the pool root: mount via systemd only, no race.
            options.mountpoint = "legacy";
          };
          # NOTE: backup/terra is intentionally NOT declared — syncoid creates
          # it on the first zfs receive, and receive fails if it pre-exists.
        };
      };
    };
  };
}

