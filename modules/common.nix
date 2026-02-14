{ config, lib, pkgs, ... }:

{
  imports = [
    # ./secure-boot.nix  # Disabled for now
    # ./tpm-unlock.nix   # Disabled for now
  ];
  
  # Use standard systemd-boot instead of lanzaboote
  boot.loader.systemd-boot.enable = true;
  boot.loader.efi.canTouchEfiVariables = true;

  # Basic system
  time.timeZone = "UTC";
  i18n.defaultLocale = "en_US.UTF-8";

  # Essential packages
  environment.systemPackages = with pkgs; [
    vim
    git
    htop
    rsync
  ];

  # SSH
  services.openssh = {
    enable = true;
    settings = {
      PasswordAuthentication = true;  # Allow password until keys are set up
      PermitRootLogin = "yes";
    };
  };

  # ZFS
  boot.supportedFilesystems = [ "zfs" ];
  boot.zfs.forceImportRoot = false;
  services.zfs.autoScrub.enable = true;
  services.zfs.trim.enable = true;

  system.stateVersion = "24.05";
}
