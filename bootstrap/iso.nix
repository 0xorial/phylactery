# The installer ISO.
#
# `bareMetal` selects how much hardware support to carry. Default (false) is the
# lean, VM-shaped image the e2e loop rebuilds constantly. `FIRMWARE=1
# ./scripts/build-iso.sh` builds it with bareMetal = true for real hardware.
{ pkgs, lib, modulesPath, bareMetal ? false, ... }: 

let
  # Shared with installer.sh (which sources it) and run by the boot unit below.
  # Bound here because a systemd unit's PATH does not include the system
  # profile, so the unit must reference the store path, not `config-volume`.
  configVolume = pkgs.writeShellScriptBin "config-volume" (builtins.readFile ./config-volume.sh);

  # Console login programs for the getty overrides below.
  installerThenShell = pkgs.writeScript "installer-login" ''
    #!${pkgs.bashInteractive}/bin/bash
    /run/current-system/sw/bin/installer || true
    exec ${pkgs.bashInteractive}/bin/bash -l
  '';
  installerOnce = pkgs.writeScript "installer-login-once" ''
    #!${pkgs.bashInteractive}/bin/bash
    exec /run/current-system/sw/bin/installer
  '';
  # The operator console (status/phylactery_status/stick.py, ticket #11): scan,
  # unlock read-only, verify backups, Install (hands over to the installer).
  # On tty1 only: the serial consoles keep the installer as their login program
  # because the e2e harness (scripts/installer_e2e.py) drives its prompts there.
  statusPkg = pkgs.callPackage ../status/package.nix { };
  statusPage = pkgs.callPackage ../status/web/package.nix { };
  consoleThenShell = pkgs.writeScript "console-login" ''
    #!${pkgs.bashInteractive}/bin/bash
    export PATH=/run/current-system/sw/bin:$PATH
    phylactery --stick || echo "The console exited with $?; its log: journalctl -t phylactery. Root shell below; type phylactery --stick to return."
    exec ${pkgs.bashInteractive}/bin/bash -l
  '';
  installerConsole = login: restart: {
    overrideStrategy = "asDropin";
    serviceConfig = {
      ExecStart = [
        ""
        "@${pkgs.util-linux}/sbin/agetty agetty --login-program ${login} --autologin root --noclear %I $TERM"
      ];
      Restart = restart;
    };
  };
in
{
  imports = [
    "${modulesPath}/installer/cd-dvd/installation-cd-minimal.nix"
  ];

  # Strip documentation
  documentation.enable = false;
  documentation.man.enable = false;
  documentation.nixos.enable = false;
  fonts.fontconfig.enable = false;
  
  # Filesystem support
  boot.supportedFilesystems = lib.mkForce [ "vfat" "ext4" "zfs" ];
  networking.hostId = "00000000";
  
  # Hardware support. installation-cd-base.nix sets `hardware.enableAllHardware
  # = true`, which pulls in the ~1 GB linux-firmware set plus a boot-on-anything
  # initrd module list. Against virtio that is all dead weight, so the lean build
  # forces it back off and keeps the ISO ~540 MiB.
  #
  # On real hardware it is not dead weight: a NIC whose driver wants a firmware
  # blob never comes up without one, and on a headless box no NIC means no SSH
  # and no install. The blobs cannot be fetched later over the network they are
  # needed to bring up, so they have to be on the stick.
  #
  # The INSTALLED system is unaffected either way: hosts/*/hardware-configuration.nix
  # imports not-detected.nix, which sets enableRedistributableFirmware = true.
  hardware.enableRedistributableFirmware = lib.mkForce bareMetal;
  hardware.enableAllFirmware = lib.mkForce false; # unfree; redistributable is enough
  
  # Skip boot menu
  boot.loader.timeout = lib.mkForce 0;
  
  # VM modules only (lean build). bareMetal keeps the stock all-hardware list so
  # the ISO can find disks and NICs on machines we have never seen.
  boot.initrd.includeDefaultModules = lib.mkIf (!bareMetal) (lib.mkForce false);
  boot.initrd.availableKernelModules = lib.mkIf (!bareMetal) (lib.mkForce [ 
    "virtio_pci" "virtio_blk" "virtio_scsi" "virtio_net" "virtio_mmio"
    "ext4" "vfat" "iso9660" "squashfs" "overlay"
    "usb_storage" "uas" "xhci_pci" "xhci_hcd" "ehci_pci" "ohci_pci"
    "sr_mod" "sd_mod" "cdrom"
    "tpm_tis" "tpm_crb"
  ]);
  boot.initrd.kernelModules = lib.mkIf (!bareMetal) (lib.mkForce [ "dm_mod" "loop" "usb_storage" "sr_mod" ]);
  boot.kernelModules = lib.mkIf (!bareMetal) (lib.mkForce []);
  
  # SSH for remote access
  services.openssh = {
    enable = true;
    settings.PermitRootLogin = "yes";
  };
  users.users.root = {
    initialPassword = lib.mkForce "root";
    initialHashedPassword = lib.mkForce null;
  };
  
  # Network
  networking.useDHCP = lib.mkForce true;
  networking.networkmanager.enable = lib.mkForce false;
  networking.wireless.enable = lib.mkForce false;
  
  # Packages
  environment.systemPackages = lib.mkForce (with pkgs; [ 
    bashInteractive busybox iproute2 gnugrep gawk systemd nix git
    disko nixos-install-tools rsync gnutar gzip curl
    coreutils util-linux parted e2fsprogs dosfstools cryptsetup lvm2 zfs
    efibootmgr
    openssh   # ssh-keygen, to show the fingerprint of an admin.pub override
    (writeShellScriptBin "installer" (builtins.readFile ./installer.sh))
    configVolume
    statusPkg
  ]);
  environment.defaultPackages = lib.mkForce [];
  
  # Locale
  i18n.defaultLocale = lib.mkForce "C.UTF-8";
  i18n.supportedLocales = lib.mkForce [ "C.UTF-8/UTF-8" ];
  
  # Flakes
  nix.settings.experimental-features = [ "nix-command" "flakes" ];
  
  # Config volume: if removable media carries a phylactery.conf with `ip=`,
  # bring that static address up so a headless install is reachable where
  # there is no DHCP. No volume or no `ip=` is a no-op. Not ordered before
  # sshd on purpose: sshd binds 0.0.0.0, so an address added afterwards is
  # served just the same - and holding sshd behind the volume scan made the
  # installer menu appear before sshd was listening (the e2e's shim injection
  # then found nothing to connect to). See bootstrap/config-volume.sh.
  systemd.services.phylactery-config-network = {
    description = "Static network from the Phylactery config volume";
    wantedBy = [ "multi-user.target" ];
    after = [ "systemd-udevd.service" "local-fs.target" ];
    path = with pkgs; [ bash util-linux iproute2 coreutils gnugrep gawk ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
    };
    script = "exec ${configVolume}/bin/config-volume installer-network";
  };

  # Auto-login root and run the installer on the consoles a person or a
  # harness actually sits at. Each is a drop-in over the stock getty instance
  # (which would otherwise auto-login the unprivileged `nixos` user and show
  # the generic NixOS banner - the installer then refuses to run without sudo).
  #
  #   tty1      the screen: x86 laptops/desktops, ARM boards with a display
  #   ttyS0     x86 serial console
  #   ttyAMA0   ARM serial console - what the e2e harness drives
  #
  # Screen and x86 serial run the installer and then drop to a root shell, so
  # "exit to shell" and a crashed installer both leave a usable console. The
  # ARM serial keeps the original one-shot behaviour the e2e expects.
  systemd.services."getty@tty1" = installerConsole consoleThenShell "always";
  systemd.services."serial-getty@ttyS0" = installerConsole installerThenShell "always";
  systemd.services."serial-getty@ttyAMA0" = installerConsole installerOnce "no";

  # The read-only status page on the stick's address: the Svelte page plus the
  # document the console writes after every scan, unlock or operation.
  # Operations are not reachable from here (decisions/2026-11-03-stick-operator-console.md).
  services.nginx = {
    enable = true;
    virtualHosts."_" = {
      default = true;
      root = "${statusPage}";
      locations."= /status.json" = {
        alias = "/run/phylactery/status.json";
        extraConfig = "add_header Cache-Control no-store;";
      };
    };
  };
  networking.firewall.allowedTCPPorts = [ 80 ];

  # Disable unnecessary services
  services.udisks2.enable = false;
  security.polkit.enable = lib.mkForce false;
  programs.command-not-found.enable = false;
  
  # Fast compression
  isoImage.squashfsCompression = "zstd -Xcompression-level 1";
  isoImage.includeSystemBuildDependencies = false;
}
