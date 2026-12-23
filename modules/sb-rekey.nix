# phylactery-sb-rekey: replaces the Secure Boot keys, so that no image signed with the old ones
# starts any more (#17). The tool, its order and what an interruption leaves: sb-rekey.py.
# The owner's side: docs/sb-rekey.md. The new keys are enrolled by secureboot-enroll
# (secure-boot.nix), like those of an install; the tool restarts it.
{ config, lib, pkgs, ... }:

let
  lz = config.boot.lanzaboote;
  volumeCheck = import ./volume-check.nix { inherit pkgs; };
  luksSlots = import ./luks-slots.nix { inherit pkgs; };

  settings = pkgs.writeText "phylactery-sb-rekey.json" (builtins.toJSON {
    pki = lz.pkiBundle;
    db_key = lz.privateKeyFile;
    db_cert = lz.publicKeyFile;
    profile = "/nix/var/nix/profiles/system";
    marker = "/etc/phylactery/lab";
    esps = [ config.boot.loader.efi.efiSysMountPoint ] ++ lz.extraEfiSysMountPoints;
    install = pkgs.writeShellScript "lzbt-install" ''${lz.installCommand} "$@"'';
    volumes = map (name: [ name config.tpm-unlock.devices.${name} ]) config.tpm-unlock.order;
  });

  rekey = pkgs.writeShellApplication {
    name = "phylactery-sb-rekey";
    runtimeInputs = with pkgs; [ python3 sbctl sbsigntool e2fsprogs coreutils util-linux cryptsetup config.systemd.package config.nix.package volumeCheck.list luksSlots ];
    # tpm-enroll is the running system's.
    text = ''
      PATH="$PATH:/run/current-system/sw/bin"
      export ESP=${dirOf config.tpm-unlock.firstBootKeyFile}   # where phylactery-volume-list looks
      exec python3 -I ${./sb-rekey.py} ${settings} "$@"
    '';
  };
in
{
  config = lib.mkIf lz.enable {
    environment.systemPackages = [ rekey ];

    # What a system says about itself, for tools that look at other generations than the
    # running one. volume-check: its initrd checks the volumes (#12). lab: its initrd has a
    # shell, by phylactery.lab or by NixOS's option (labShell in tpm-unlock.nix is the same test).
    system.systemBuilderCommands = ''
      cat > $out/phylactery-build <<'E'
      volume-check=${if config.boot.initrd.systemd.services ? phylactery-volume-check then "1" else "0"}
      lab=${if config.phylactery.lab || config.boot.initrd.systemd.emergencyAccess == true then "1" else "0"}
      E
    '';

    # Before a switch signs an image or changes the boot loader.
    system.preSwitchChecks.phylactery-secure-boot-keys = ''${lib.getExe rekey} --check-switch "$1" "$2"'';
  };
}
