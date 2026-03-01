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
    disko nixos-install-tools rsync gnutar gzip
    coreutils util-linux parted e2fsprogs dosfstools cryptsetup lvm2 zfs
    (writeShellScriptBin "installer" (builtins.readFile ./installer.sh))
  ]);
  environment.defaultPackages = lib.mkForce [];
  
  # Locale
  i18n.defaultLocale = lib.mkForce "C.UTF-8";
  i18n.supportedLocales = lib.mkForce [ "C.UTF-8/UTF-8" ];
  
  # Flakes
  nix.settings.experimental-features = [ "nix-command" "flakes" ];
  
  # Show IP on boot
  systemd.services.installer-prompt = {
    description = "Show installer prompt";
    wantedBy = [ "multi-user.target" ];
    after = [ "network.target" ];
    serviceConfig.Type = "oneshot";
    path = [ pkgs.iproute2 pkgs.gawk pkgs.coreutils ];
    script = ''
      n=0; myip=""
      while [ $n -lt 15 ] && [ -z "$myip" ]; do
        for iface in /sys/class/net/*; do
          name=$(basename "$iface"); [ "$name" = "lo" ] && continue
          myip=$(ip -4 addr show "$name" 2>/dev/null | awk '/inet / {split($2,a,"/"); print a[1]}')
          [ -n "$myip" ] && break
        done
        [ -z "$myip" ] && sleep 2; n=$((n + 1))
      done
      {
        echo ""; echo "========================================"
        echo "  NixOS Terra/Luna Installer"
        echo "========================================"
        [ -n "$myip" ] && echo "  SSH: ssh root@$myip (password: root)"
        echo "  Run 'installer' to start"
        echo "========================================"; echo ""
      } | tee /dev/ttyAMA0 /dev/tty1 2>/dev/null || true
    '';
  };
  
  # Disable unnecessary services
  services.udisks2.enable = false;
  security.polkit.enable = lib.mkForce false;
  programs.command-not-found.enable = false;
  
  # Fast compression
  isoImage.squashfsCompression = "zstd -Xcompression-level 1";
  isoImage.includeSystemBuildDependencies = false;
}
