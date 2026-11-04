{ config, lib, pkgs, ... }:

{
  # Lanzaboote (Secure Boot) has Rust components; use Cachix to avoid building from source
  # Flakes on the installed host too. The installer ISO (bootstrap/iso.nix) and
  # the scripts enable them for their own nix calls, and nixos-rebuild --flake
  # injects the flags itself, so deploys never noticed - but a plain `nix` on
  # the box (an operator, an agent) failed with "nix-command is disabled".
  nix.settings.experimental-features = [ "nix-command" "flakes" ];
  nix.settings.extra-substituters = [ "https://lanzaboote.cachix.org" ];
  nix.settings.trusted-public-keys = [ "lanzaboote.cachix.org-1:Nt9//zGmqkg1k5iu+B3bkj3OmHKjSw9pvf3faffLLNk=" ];

  imports = [
    ./phylactery.nix
    ./secure-boot.nix
    ./tpm-unlock.nix
    ./status.nix
  ];
  
  # Note: secure-boot.nix sets boot.loader.systemd-boot.enable = false
  # and enables lanzaboote instead
  boot.loader.efi.canTouchEfiVariables = true;

  # Initrd emergency shell: LAB BUILDS ONLY.
  #
  # If the initrd can't unlock a volume, systemd drops to an emergency shell with
  # a locked root account, which is undebuggable from the console. Opening it up
  # helps a human diagnose a failed unlock - but it is also a hole, because the
  # initrd is exactly the context PCR7 blesses. Reach emergency for a NON-crypto
  # reason (a missing data disk is enough) while PCR7 still matches, and an
  # unauthenticated root shell can ask the TPM to unseal
  # (`cryptsetup open --token-only ...`). The TPM measures which code is running,
  # not who is typing at it, so it cannot tell an attacker from the real initrd.
  # That turns a stolen machine from "boots but I can't log in" into full
  # plaintext access, and TPM auto-unlock means no human has to be present.
  #
  # So production hosts keep the locked-root default, which blocks that path:
  # modifying the boot chain to get in changes PCR7, and then the TPM refuses to
  # unseal at all. Headless hosts lose nothing anyway - there is no console to
  # read that shell from. The `-lab` configurations (phylactery.lab = true)
  # open it for test installs, where a serial console is how a failed unlock
  # gets diagnosed.
  #
  # A middle option, if a console-recoverable production host is ever wanted:
  # gate it behind a password instead of opening it -
  #   boot.initrd.systemd.emergencyAccess = "$y$j9T$...";  # mkpasswd -m yescrypt
  # noting the hash ships in the initrd on the unencrypted ESP, so it is
  # extractable for offline attack and wants a real passphrase.
  boot.initrd.systemd.emergencyAccess = config.phylactery.lab;

  # The e2e drives the serial console. ARM's virt machine hands the kernel its
  # console itself; x86 has none unless asked, so a lab install there would show
  # neither the initrd's prompts, nor the emergency shell, nor the login on the
  # serial port. ttyS0 last = /dev/console (systemd status, emergency shell).
  boot.kernelParams = lib.mkIf (config.phylactery.lab && pkgs.stdenv.hostPlatform.isx86)
    [ "console=tty0" "console=ttyS0,115200" ];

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

  # Reachable by name on the LAN: `ssh root@<host>.local`. Without this the
  # only way to find a headless box is a ping sweep or the router's DHCP table.
  services.avahi = {
    enable = true;
    nssmdns4 = true;
    publish = {
      enable = true;
      addresses = true;
    };
  };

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
