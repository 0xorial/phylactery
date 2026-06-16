{ config, lib, pkgs, ... }:

{
  # Lanzaboote (Secure Boot) has Rust components; use Cachix to avoid building from source
  nix.settings.extra-substituters = [ "https://lanzaboote.cachix.org" ];
  nix.settings.trusted-public-keys = [ "lanzaboote.cachix.org-1:Nt9//zGmqkg1k5iu+B3bkj3OmHKjSw9pvf3faffLLNk=" ];

  imports = [
    ./secure-boot.nix
    ./tpm-unlock.nix
  ];
  
  # Note: secure-boot.nix sets boot.loader.systemd-boot.enable = false
  # and enables lanzaboote instead
  boot.loader.efi.canTouchEfiVariables = true;

  # Recoverability: if the initrd can't unlock a volume (e.g. a TPM unseal fails
  # after PCR7 changes, or a passphrase is mistyped), systemd would otherwise drop
  # to an emergency shell with a LOCKED root account - completely undebuggable. Let
  # root in there so a failed unlock can be diagnosed/recovered from the console.
  # Pre-unlock there is no decrypted data to leak; tampering with the boot chain
  # is still caught by Secure Boot + PCR7. Replace `true` with a `mkpasswd -m
  # yescrypt` hash to gate this shell behind a password.
  boot.initrd.systemd.emergencyAccess = true;

  # Basic system
  time.timeZone = "UTC";
  i18n.defaultLocale = "en_US.UTF-8";

  # Essential packages
  environment.systemPackages = with pkgs; [
    vim
    git
    htop
  ];

  # Show system config info (nixos-version shows this, or use: cat /etc/nixos-config-revision)
  environment.etc."nixos-config-revision".text = let
    rev = if config.system.configurationRevision != null 
          then config.system.configurationRevision 
          else "unknown";
    label = config.system.nixos.label;
  in ''
    Config revision: ${rev}
    NixOS label: ${label}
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
