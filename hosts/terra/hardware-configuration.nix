# terra: Lenovo laptop, Intel, single Samsung 990 PRO NVMe.
# From `nixos-generate-config --show-hardware-config` on the installed box
# (2026-09-17), keeping ONLY the hardware lines: the fileSystems and
# boot.initrd.luks entries it also prints are owned by disko.nix and
# modules/tpm-unlock.nix and must not be duplicated here.
{ config, lib, pkgs, modulesPath, ... }:

{
  imports = [ (modulesPath + "/installer/scan/not-detected.nix") ];

  boot.initrd.availableKernelModules = [ "xhci_pci" "nvme" "rtsx_pci_sdmmc" "usb_storage" "sd_mod" ];
  boot.initrd.kernelModules = [ ];
  boot.kernelModules = [ "kvm-intel" ];
  boot.extraModulePackages = [ ];

  nixpkgs.hostPlatform = lib.mkDefault "x86_64-linux";
  hardware.cpu.intel.updateMicrocode = lib.mkDefault config.hardware.enableRedistributableFirmware;
}
