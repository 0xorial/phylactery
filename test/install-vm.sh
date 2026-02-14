#!/usr/bin/env bash
# Run inside NixOS installer to set up test runner VM
set -euo pipefail

echo "=== NixOS Test Runner VM Setup ==="

# Get SSH key from user
echo ""
echo "Paste your SSH public key (from test/.vm/id_ed25519.pub):"
read -r SSH_PUBKEY

# Partition with disko-style commands
echo "Partitioning /dev/vda..."
sudo parted /dev/vda -- mklabel gpt
sudo parted /dev/vda -- mkpart ESP fat32 1MB 512MB
sudo parted /dev/vda -- set 1 esp on  
sudo parted /dev/vda -- mkpart primary ext4 512MB 100%

echo "Formatting..."
sudo mkfs.fat -F 32 -n boot /dev/vda1
sudo mkfs.ext4 -L nixos /dev/vda2

echo "Mounting..."
sudo mount /dev/vda2 /mnt
sudo mkdir -p /mnt/boot
sudo mount /dev/vda1 /mnt/boot

# Generate hardware config
sudo nixos-generate-config --root /mnt

# Write config
echo "Writing configuration..."
sudo tee /mnt/etc/nixos/configuration.nix > /dev/null << EOF
{ config, pkgs, modulesPath, ... }:

{
  imports = [
    (modulesPath + "/profiles/qemu-guest.nix")
    ./hardware-configuration.nix
  ];

  boot.loader.systemd-boot.enable = true;
  boot.loader.efi.canTouchEfiVariables = true;

  networking.hostName = "nixos-test-runner";
  networking.useDHCP = true;

  boot.kernelModules = [ "kvm-intel" "kvm-amd" ];

  nix.settings.experimental-features = [ "nix-command" "flakes" ];
  nix.settings.trusted-users = [ "root" "nixos" ];

  users.users.nixos = {
    isNormalUser = true;
    extraGroups = [ "wheel" "kvm" ];
    initialPassword = "nixos";
    openssh.authorizedKeys.keys = [ "$SSH_PUBKEY" ];
  };
  security.sudo.wheelNeedsPassword = false;

  services.openssh = {
    enable = true;
    settings.PasswordAuthentication = false;
  };

  services.qemuGuest.enable = true;

  environment.systemPackages = with pkgs; [ git vim htop rsync ];

  system.stateVersion = "24.05";
}
EOF

echo "Installing NixOS..."
sudo nixos-install --no-root-passwd

echo ""
echo "=== Done! ==="
echo "1. Run: sudo reboot"
echo "2. Remove the ISO from UTM"
echo "3. Run ./test/run-tests.sh from your Mac"

