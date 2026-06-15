{ pkgs, lib, modulesPath, ... }: 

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
  
  # No firmware
  hardware.enableRedistributableFirmware = lib.mkForce false;
  hardware.enableAllFirmware = lib.mkForce false;
  
  # Skip boot menu
  boot.loader.timeout = lib.mkForce 0;
  
  # VM modules only
  boot.initrd.includeDefaultModules = lib.mkForce false;
  boot.initrd.availableKernelModules = lib.mkForce [ 
    "virtio_pci" "virtio_blk" "virtio_scsi" "virtio_net" "virtio_mmio"
    "ext4" "vfat" "iso9660" "squashfs" "overlay"
    "usb_storage" "uas" "xhci_pci" "xhci_hcd" "ehci_pci" "ohci_pci"
    "sr_mod" "sd_mod" "cdrom"
    "tpm_tis" "tpm_crb"
  ];
  boot.initrd.kernelModules = lib.mkForce [ "dm_mod" "loop" "usb_storage" "sr_mod" ];
  boot.kernelModules = lib.mkForce [];
  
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
    (writeShellScriptBin "installer" (builtins.readFile ./installer.sh))
  ]);
  environment.defaultPackages = lib.mkForce [];
  
  # Locale
  i18n.defaultLocale = lib.mkForce "C.UTF-8";
  i18n.supportedLocales = lib.mkForce [ "C.UTF-8/UTF-8" ];
  
  # Flakes
  nix.settings.experimental-features = [ "nix-command" "flakes" ];
  
  # Auto-login root and run installer via custom agetty on serial console
  systemd.services."serial-getty@ttyAMA0" = {
    overrideStrategy = "asDropin";
    serviceConfig = {
      ExecStart = [
        ""
        "@${pkgs.util-linux}/sbin/agetty agetty --login-program ${pkgs.writeScript "installer-login" ''
          #!${pkgs.bashInteractive}/bin/bash
          exec /run/current-system/sw/bin/installer
        ''} --autologin root --noclear %I $TERM"
      ];
      Restart = "no";
    };
  };
  
  # Disable unnecessary services
  services.udisks2.enable = false;
  security.polkit.enable = lib.mkForce false;
  programs.command-not-found.enable = false;
  
  # Fast compression
  isoImage.squashfsCompression = "zstd -Xcompression-level 1";
  isoImage.includeSystemBuildDependencies = false;
}
