{ config, lib, pkgs, ... }:

{
  imports = [
    ./disko.nix
    ./hardware-configuration.nix
  ];

  networking.hostName = "terra";
  networking.hostId = "a1b2c3d4"; # Required for ZFS - generate with: head -c 8 /etc/machine-id

  # No encryption for now
  # tpm-unlock.devices = { };

  # Docker with ZFS storage
  virtualisation.docker = {
    enable = true;
    storageDriver = "overlay2";
    daemon.settings = {
      data-root = "/data/docker";
    };
  };

  # # Rsync backup to luna
  # systemd.services.backup-to-luna = {
  #   description = "Backup docker data to luna";
  #   serviceConfig = {
  #     Type = "oneshot";
  #     ExecStart = "${pkgs.rsync}/bin/rsync -avz --delete /data/docker/ luna:/data/backup/terra/";
  #   };
  # };

  # systemd.timers.backup-to-luna = {
  #   wantedBy = [ "timers.target" ];
  #   timerConfig = {
  #     OnCalendar = "daily";
  #     Persistent = true;
  #     RandomizedDelaySec = "1h";
  #   };
  # };

  # # ZFS snapshots before backup
  # services.sanoid = {
  #   enable = true;
  #   datasets."tank/docker" = {
  #     autosnap = true;
  #     autoprune = true;
  #     hourly = 24;
  #     daily = 7;
  #     weekly = 4;
  #     monthly = 3;
  #   };
  # };

  users.users.root.openssh.authorizedKeys.keys = [
    # Add your SSH public key here
  ];
}
