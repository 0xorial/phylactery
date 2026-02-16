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

  # Show system config info (nixos-version shows this, or use: cat /etc/nixos-config-revision)
  environment.etc."nixos-config-revision".text = ''
    Config revision: ${config.system.configurationRevision or "unknown"}
    NixOS label: ${config.system.nixos.label or "unknown"}
    Built: ${builtins.toString builtins.currentTime or "unknown"}
  '';

  # SSH
  services.openssh = {
    enable = true;
    settings = {
      PasswordAuthentication = false;
      PermitRootLogin = "prohibit-password";
    };
  };

  # ZFS
  boot.supportedFilesystems = [ "zfs" ];
  boot.zfs.forceImportRoot = false;
  services.zfs.autoScrub.enable = true;
  services.zfs.trim.enable = true;

  system.stateVersion = "24.05";
}
