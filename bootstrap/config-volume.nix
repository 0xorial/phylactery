# config-volume.sh as a command: installer.sh sources it, config-network.nix runs it.
pkgs: pkgs.writeShellScriptBin "config-volume" (builtins.readFile ./config-volume.sh)
