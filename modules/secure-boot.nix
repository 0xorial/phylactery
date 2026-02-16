# Declarative Secure Boot setup with lanzaboote
{ config, lib, pkgs, ... }:

{
  # Lanzaboote handles signing automatically
  boot.loader.systemd-boot.enable = lib.mkForce false;
  boot.lanzaboote = {
    enable = true;
    pkiBundle = "/var/lib/sbctl";  # sbctl's default location
  };
  boot.loader.efi.canTouchEfiVariables = true;

  # Auto-create secure boot keys on first boot if missing
  system.activationScripts.secureboot-keys = lib.stringAfter [ "users" ] ''
    if [ ! -d /var/lib/sbctl/keys ]; then
      ${pkgs.sbctl}/bin/sbctl create-keys
    fi
  '';

  # Include sbctl for key management
  environment.systemPackages = [ pkgs.sbctl ];
}

