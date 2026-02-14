# Placeholder - replace with output of: nixos-generate-config --show-hardware-config
{ config, lib, pkgs, modulesPath, ... }:

{
  imports = [ (modulesPath + "/installer/scan/not-detected.nix") ];

  # Common kernel modules - covers both VM and bare metal
  boot.initrd.availableKernelModules = [ "xhci_pci" "ahci" "nvme" "usb_storage" "sd_mod" "virtio_pci" "virtio_blk" ];
  boot.initrd.kernelModules = [ ];
  boot.extraModulePackages = [ ];
}

