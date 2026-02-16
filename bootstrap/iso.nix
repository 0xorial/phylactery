{ pkgs, lib, modulesPath, ... }: {
  imports = [
    "${modulesPath}/installer/cd-dvd/installation-cd-minimal.nix"
  ];

  # Strip documentation
  documentation.enable = false;
  documentation.man.enable = false;
  documentation.nixos.enable = false;
  fonts.fontconfig.enable = false;
  
  # Filesystem support (ZFS needed for disko)
  boot.supportedFilesystems = lib.mkForce [ "vfat" "ext4" "zfs" ];
  networking.hostId = "00000000";  # Required for ZFS
  
  # No firmware (saves ~500MB)
  hardware.enableRedistributableFirmware = lib.mkForce false;
  hardware.enableAllFirmware = lib.mkForce false;
  
  # Skip boot menu - boot immediately
  boot.loader.timeout = lib.mkForce 0;
  
  # CRITICAL: Only VM modules - skip all the hardware drivers
  boot.initrd.includeDefaultModules = lib.mkForce false;
  boot.initrd.availableKernelModules = lib.mkForce [ 
    "virtio_pci" "virtio_blk" "virtio_scsi" "virtio_net" "virtio_mmio"
    "ext4" "vfat" "iso9660" "squashfs" "overlay"
    # USB for UTM ISO boot
    "usb_storage" "uas" "xhci_pci" "xhci_hcd" "ehci_pci" "ohci_pci"
    # CD-ROM / SCSI for ISO
    "sr_mod" "sd_mod" "cdrom"
    # TPM support for VMs with virtual TPM
    "tpm_tis" "tpm_crb"
  ];
  # These MUST be loaded early for live ISO to work
  boot.initrd.kernelModules = lib.mkForce [ "dm_mod" "loop" "usb_storage" "sr_mod" ];
  boot.kernelModules = lib.mkForce [];
  
  # SSH
  services.openssh = {
    enable = true;
    settings.PermitRootLogin = "yes";
  };
  # Override the base ISO's initialHashedPassword with a simple password
  users.users.root = {
    initialPassword = lib.mkForce "root";
    initialHashedPassword = lib.mkForce null;
  };
  
  # Network
  networking.useDHCP = lib.mkForce true;
  networking.networkmanager.enable = lib.mkForce false;
  networking.wireless.enable = lib.mkForce false;
  
  # Packages needed for nixos-anywhere
  environment.systemPackages = lib.mkForce (with pkgs; [ 
    bashInteractive 
    busybox 
    iproute2 
    gnugrep
    gawk
    systemd  # for systemd-analyze
    nix      # required for nixos-anywhere
    git      # for fetching flakes
    # nixos-anywhere requirements
    disko
    nixos-install-tools  # nixos-install, nixos-generate-config, etc.
    rsync
    gnutar
    gzip
    coreutils
    util-linux
    parted
    e2fsprogs
    dosfstools
    cryptsetup
    lvm2
    zfs
  ]);
  environment.defaultPackages = lib.mkForce [];
  
  # Disable locale (avoid warnings, save space)
  i18n.defaultLocale = lib.mkForce "C.UTF-8";
  i18n.supportedLocales = lib.mkForce [ "C.UTF-8/UTF-8" ];
  
  # Enable flakes for nixos-anywhere
  nix.settings.experimental-features = [ "nix-command" "flakes" ];
  
  # Print IP address and disk info on boot - poll instead of blocking on network-online
  systemd.services.show-ip = {
    description = "Show IP address and disk info on console";
    wantedBy = [ "multi-user.target" ];
    after = [ "network.target" ];
    serviceConfig = {
      Type = "oneshot";
    };
    path = [ pkgs.iproute2 pkgs.gawk pkgs.coreutils pkgs.util-linux ];
    script = let
      showIpScript = pkgs.writeShellScript "show-ip" ''
        # Poll for IP (max 30 seconds)
        n=0
        myip=""
        while [ $n -lt 15 ] && [ -z "$myip" ]; do
          for iface in /sys/class/net/*; do
            name=$(basename "$iface")
            [ "$name" = "lo" ] && continue
            myip=$(${pkgs.iproute2}/bin/ip -4 addr show "$name" 2>/dev/null | ${pkgs.gawk}/bin/awk '/inet / {split($2,a,"/"); print a[1]}')
            [ -n "$myip" ] && break
          done
          [ -z "$myip" ] && sleep 2
          n=$((n + 1))
        done
        
        {
          echo ""
          echo "=========================================="
          if [ -n "$myip" ]; then
            echo "  SSH ready! Connect with:"
            echo "    ssh root@$myip"
          else
            echo "  No IP yet. Check with: ip addr"
          fi
          echo "  Password: root"
          echo "=========================================="
          echo ""
          echo "  Available disks:"
          echo "  ----------------"
          # Show disk info: name, size, model/serial
          ${pkgs.util-linux}/bin/lsblk -o NAME,SIZE,TYPE,MODEL,SERIAL -d 2>/dev/null | grep -v "loop\|sr\|rom" || true
          echo ""
          echo "  Disk IDs (use these in disko config):"
          echo "  --------------------------------------"
          # Show by-id paths for whole disks (not partitions), with their target device
          for id in /dev/disk/by-id/*; do
            # Skip partitions, wwn entries, and non-existent
            case "$id" in
              *-part*|*wwn*) continue ;;
            esac
            [ -e "$id" ] || continue
            target=$(readlink -f "$id" 2>/dev/null)
            # Only show if target is a whole disk (not partition)
            case "$target" in
              /dev/sd[a-z]|/dev/vd[a-z]|/dev/nvme[0-9]n[0-9]|/dev/hd[a-z])
                name=$(basename "$id")
                size=$(${pkgs.util-linux}/bin/lsblk -dno SIZE "$target" 2>/dev/null || echo "?")
                echo "    $name"
                echo "      -> $target ($size)"
                ;;
            esac
          done
          echo ""
          echo "  All partitions:"
          ${pkgs.util-linux}/bin/lsblk -o NAME,SIZE,TYPE,FSTYPE,MOUNTPOINT 2>/dev/null | grep -v "loop\|sr\|rom" || true
          echo "=========================================="
          echo ""
        } | tee /dev/ttyAMA0 /dev/tty1 2>/dev/null || true
      '';
    in "${showIpScript}";
  };
  
  # Disable services
  services.udisks2.enable = false;
  security.polkit.enable = lib.mkForce false;
  programs.command-not-found.enable = false;
  
  # Fast compression (bigger ISO, faster build)
  isoImage.squashfsCompression = "zstd -Xcompression-level 1";
  isoImage.includeSystemBuildDependencies = false;
}
