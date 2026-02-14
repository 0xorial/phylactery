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

  # Rsync daemon to receive backups from terra
  services.rsyncd = {
    enable = true;
    settings = {
      global = {
        "use chroot" = true;
        "max connections" = 4;
      };
      backup = {
        path = "/data/backup";
        "read only" = false;
        "hosts allow" = "terra.local 192.168.0.0/16 10.0.0.0/8";
      };
    };
  };

  # ZFS snapshots for backups
  services.sanoid = {
    enable = true;
    datasets."store/backup" = {
      autosnap = true;
      autoprune = true;
      hourly = 0;
      daily = 30;
      weekly = 8;
      monthly = 12;
    };
  };

  users.users.root.openssh.authorizedKeys.keys = [
    # Add your SSH public key here
  ];
}
