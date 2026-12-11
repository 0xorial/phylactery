{ config, lib, pkgs, ... }:

let
  # data2-crypt only exists when a second disk is declared
  # (phylactery.disks.disk2), so it must not be enrolled for TPM unlock (or get
  # a systemd-cryptsetup override) otherwise. Same switch disko.nix uses.
  hasDisk2 = config.phylactery.disks.disk2 != null;
in
{
  imports = [
    ./disko.nix
    ./hardware-configuration.nix
  ];

  networking.hostName = "terra";
  # Required for ZFS. Arbitrary, but it must never change after install: the
  # pool records the importing host's id, and a different one makes the next
  # boot refuse the import (emergency mode). Only uniqueness vs luna matters.
  networking.hostId = "a1b2c3d4";

  # terra is a laptop. Without this, closing the lid suspends the server.
  services.logind.settings.Login = {
    HandleLidSwitch = "ignore";
    HandleLidSwitchExternalPower = "ignore";
    HandleLidSwitchDocked = "ignore";
  };

  # TPM unlock for encrypted partitions
  tpm-unlock.devices = {
    sys-crypt = "/dev/disk/by-partlabel/sys";
    data1-crypt = "/dev/disk/by-partlabel/data1";
  } // lib.optionalAttrs hasDisk2 {
    data2-crypt = "/dev/disk/by-partlabel/data2";
  };
  # disko says /dev/mapper/sys-crypt, a link that another disk can take over (tpm-unlock.nix).
  # A consumer with a disk layout of its own (disko.enableConfig = false) names its own root.
  fileSystems."/".device = lib.mkIf config.disko.enableConfig (lib.mkForce "/dev/disk/by-vdev/sys-crypt");
  # The order of the unlocks, the root's volume first (modules/volume-check.nix).
  # A volume added at the end leaves the TPM slots of the others as they are.
  tpm-unlock.order = [ "sys-crypt" "data1-crypt" ] ++ lib.optional hasDisk2 "data2-crypt";

  # Initrd opens all three LUKS volumes; after switch_root the main system's cryptsetup
  # units run and try to "start" again – they fail (device already open) and on stop they
  # run cryptsetup close, which closes data1/data2 before ZFS can import. So: no-op when
  # the mapper already exists (opened in initrd), so we never stop/close and ZFS can import.
  # Generated from tpm-unlock.devices (minus the root volume, whose unit lives in initrd
  # only) so VM tests that override the device map to {} still evaluate.
  systemd.services = lib.mkMerge [
    (lib.mapAttrs' (name: device:
      lib.nameValuePair "systemd-cryptsetup@${name}" {
        serviceConfig.ExecStart = lib.mkForce [
          "${pkgs.bash}/bin/bash -c 'test -e /dev/mapper/${name} && exit 0; exec ${pkgs.cryptsetup}/bin/cryptsetup open ${device} ${name}'"
        ];
      }
    ) (lib.filterAttrs (name: _: name != "sys-crypt") config.tpm-unlock.devices))

    {
      # Use cachefile so "zpool import tank" is fast (no device scan). Set after each import.
      "zfs-import-tank".serviceConfig.ExecStartPost = [
        "${pkgs.zfs}/bin/zpool set cachefile=/etc/zfs/zpool.cache tank"
      ];

      # One-time replication key; the pubkey it prints goes into keys/syncoid.pub
      # (then rebuild luna). See README post-install steps.
      syncoid-keygen = {
        description = "Generate syncoid SSH replication key";
        wantedBy = [ "multi-user.target" ];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
        };
        script = ''
          if [ ! -f /var/lib/syncoid/id_ed25519 ]; then
            mkdir -p /var/lib/syncoid
            ${pkgs.openssh}/bin/ssh-keygen -t ed25519 -N "" -C "syncoid@terra" -f /var/lib/syncoid/id_ed25519
            chown -R syncoid:syncoid /var/lib/syncoid
            chmod 600 /var/lib/syncoid/id_ed25519
            echo "syncoid public key (add to keys/syncoid.pub, rebuild luna):"
            cat /var/lib/syncoid/id_ed25519.pub
          fi
        '';
      };
    }
  ];

  # Docker with ZFS storage
  virtualisation.docker = {
    enable = true;
    storageDriver = "overlay2";
    daemon.settings = {
      data-root = "/data/docker";
    };
  };

  # ZFS snapshots (sanoid): point-in-time history that replication carries to luna
  services.sanoid = {
    enable = true;
    extraArgs = [ "--verbose" ]; # log snapshot decisions to the journal
    datasets."tank/docker" = {
      autosnap = true;
      autoprune = true;
      hourly = 24;
      daily = 7;
      weekly = 4;
      monthly = 3;
    };
  };

  # ZFS replication to luna (syncoid): checksummed zfs send/receive of the
  # sanoid snapshots, daily. Received datasets stay unmounted on luna
  # (recv -u, canmount=noauto) so they can't shadow luna's own filesystems.
  services.syncoid = {
    enable = true;
    interval = "daily";
    sshKey = "/var/lib/syncoid/id_ed25519";
    commands."tank/docker" = {
      target = "root@luna:store/backup/terra";
      recursive = true;
      recvOptions = "u o canmount=noauto";
      extraArgs = [ "--sshoption=StrictHostKeyChecking=accept-new" ];
    };
  };

  # Extra packages for terra
  environment.systemPackages = with pkgs; [
    fastfetch
  ];

  users.users.root.openssh.authorizedKeys.keyFiles = config.phylactery.adminKeyFiles;
}
