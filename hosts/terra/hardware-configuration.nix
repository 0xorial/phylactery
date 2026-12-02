# terra: Lenovo laptop, Intel, single Samsung 990 PRO NVMe.
# From `nixos-generate-config --show-hardware-config` on the installed box
# (2026-09-17), keeping ONLY the hardware lines: the fileSystems and
# boot.initrd.luks entries it also prints are owned by disko.nix and
# modules/tpm-unlock.nix and must not be duplicated here.
#
# Not kept either: `nixpkgs.hostPlatform`. The platform comes from the flake's
# `system` (or a consumer's), because the same host is installed on aarch64 VMs
# by the e2e - pinning x86_64 here silently made terra-aarch64-linux an x86_64
# system. The Intel-only bits are guarded for the same reason.
{ config, lib, pkgs, modulesPath, ... }:

let
  isX86 = pkgs.stdenv.hostPlatform.isx86_64;
in
{
  imports = [ (modulesPath + "/installer/scan/not-detected.nix") ];

  # virtio_pci/virtio_blk: the installer e2e boots terra in qemu on virtio disks
  # (as luna's list has them); on the P51 they find no device and stay unloaded.
  boot.initrd.availableKernelModules = [ "xhci_pci" "nvme" "usb_storage" "sd_mod" "virtio_pci" "virtio_blk" ];
  boot.initrd.kernelModules = [ ];
  boot.kernelModules = lib.optional isX86 "kvm-intel";
  boot.extraModulePackages = [ ];

  hardware.cpu.intel.updateMicrocode = lib.mkDefault (isX86 && config.hardware.enableRedistributableFirmware);
}
