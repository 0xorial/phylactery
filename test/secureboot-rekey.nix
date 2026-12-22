# Ticket #17: after phylactery-sb-rekey the firmware refuses an image that was saved before it, and
# the machine is `secured` again. The two systems of volume-swap.nix, layout luna; the target
# carries what a host does for this: secure-boot.nix (the enrollment in setup mode), the tool,
# the status document. The script and what it catches: secureboot-rekey.py.
{ pkgs, lanzaboote }:

import ./volume-swap.nix {
  inherit pkgs lanzaboote;
  layout = "luna";
  name = "phylactery-secureboot-rekey";
  script = ./secureboot-rekey.py;
  extraModules = [
    ../modules/phylactery.nix
    ../modules/secure-boot.nix
    ../modules/sb-rekey.nix
    ../modules/status.nix
    {
      phylactery.status.role = "luna";
      users.users.root.openssh.authorizedKeys.keys = [ "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA test" ];
      environment.systemPackages = with pkgs; [ python3 openssl sbctl sbsigntool ];
    }
  ];
  # The generations after the first one. They differ outside the initrd only, so the ESP holds one
  # kernel and one initrd for all.
  extraSystems = target: pkgs.lib.mapAttrs (_: module: (target.extendModules { modules = [ module ]; }).config.system.build.toplevel) {
    second = { environment.etc."test-generation".text = "2"; };
    third = { environment.etc."test-generation".text = "3"; };
    lab = { phylactery.lab = true; };
  };
}
