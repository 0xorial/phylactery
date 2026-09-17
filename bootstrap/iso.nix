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
  ]);
  environment.defaultPackages = lib.mkForce [];
  
  # Locale
  i18n.defaultLocale = lib.mkForce "C.UTF-8";
  i18n.supportedLocales = lib.mkForce [ "C.UTF-8/UTF-8" ];
  
  # Flakes
  nix.settings.experimental-features = [ "nix-command" "flakes" ];
  
  # Config volume: if removable media carries a phylactery.conf with `ip=`,
  # bring that static address up before sshd so a headless install is
  # reachable where there is no DHCP. No volume or no `ip=` is a no-op.
  # See bootstrap/config-volume.sh.
  systemd.services.phylactery-config-network = {
    description = "Static network from the Phylactery config volume";
    wantedBy = [ "multi-user.target" ];
    before = [ "sshd.service" ];
    after = [ "systemd-udevd.service" "local-fs.target" ];
    path = with pkgs; [ bash util-linux iproute2 coreutils gnugrep gawk ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
    };
    script = "exec ${configVolume}/bin/config-volume installer-network";
  };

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
