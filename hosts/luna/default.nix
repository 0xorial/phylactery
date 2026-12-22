{ config, lib, pkgs, ... }:

{
  imports = [
    ./disko.nix
    ./hardware-configuration.nix
  ];

  networking.hostName = "luna";
  networking.hostId = "e5f6a7b8"; # Required for ZFS

  # TPM unlock for encrypted partitions (auto-enrolls on first boot)
  tpm-unlock.devices = {
    sys-crypt = "/dev/disk/by-partlabel/sys";
    store-crypt = "/dev/disk/by-partlabel/store";
  };
  # disko says /dev/mapper/sys-crypt, a link that another disk can take over (tpm-unlock.nix).
  # A consumer with a disk layout of its own (disko.enableConfig = false) names its own root.
  fileSystems."/".device = lib.mkIf config.disko.enableConfig (lib.mkForce "/dev/disk/by-vdev/sys-crypt");
  # The order of the unlocks, the root's volume first (modules/volume-check.nix).
  tpm-unlock.order = [ "sys-crypt" "store-crypt" ];

  # Backups arrive as ZFS replication from terra (syncoid pushes over SSH as
  # root; key authorized below). The store/backup/terra dataset is created by
  # the first zfs receive — it must not pre-exist.
  #
  # Prune-only sanoid: no snapshots of our own (data only changes via receive),
  # but keep a longer history of terra's received snapshots than terra itself.
  services.sanoid = {
    enable = true;
    datasets."store/backup" = {
      recursive = true;
      autosnap = false;
      autoprune = true;
      hourly = 0;
      daily = 30;
      weekly = 8;
      monthly = 12;
    };
  };

  users.users.root.openssh.authorizedKeys.keyFiles =
    config.phylactery.adminKeyFiles ++ [ ../../keys/syncoid.pub ];
}
