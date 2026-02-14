{ pkgs ? import <nixpkgs> {} }:

let
  flake = builtins.getFlake (toString ../..);
  inherit (flake.inputs) disko lanzaboote;
in

pkgs.testers.runNixOSTest {
  name = "terra-basic";
  
  # Show VM boot output
  interactive.nodes.terra = { };  # enables interactive mode for debugging
  
  nodes.terra = { pkgs, lib, ... }: {
    imports = [
      disko.nixosModules.disko
      lanzaboote.nixosModules.lanzaboote
      ../../hosts/terra/disko.nix
      ../../modules/common.nix
    ];
    
    # Inline terra config (without hardware-configuration.nix)
    networking.hostName = "terra";
    networking.hostId = "a1b2c3d4";
    
    virtualisation.docker = {
      enable = true;
      storageDriver = "overlay2";
      daemon.settings.data-root = "/data/docker3";
    };
    
    systemd.services.backup-to-luna = {
      description = "Backup docker data to luna";
      serviceConfig = {
        Type = "oneshot";
        ExecStart = "${pkgs.rsync}/bin/rsync -avz --delete /data/docker/ luna:/data/backup/terra/";
      };
    };
    
    systemd.timers.backup-to-luna = {
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnCalendar = "daily";
        Persistent = true;
        RandomizedDelaySec = "1h";
      };
    };
    
    # Override for VM testing
    disko.devices = lib.mkVMOverride { };
    tpm-unlock.devices = lib.mkVMOverride { };
    boot.lanzaboote.enable = lib.mkVMOverride false;
    boot.loader.systemd-boot.enable = lib.mkVMOverride true;
    boot.initrd.systemd.enable = lib.mkVMOverride false;
    
    virtualisation.memorySize = 2048;
    virtualisation.qemu.options = [ "-serial" "stdio" ];
  };

  testScript = ''
    # Enable real-time serial output
    serial_stdout_on()
    
    terra.wait_for_unit("multi-user.target")
    
    # Test Docker is running
    terra.wait_for_unit("docker.service")
    output = terra.succeed("docker info")
    assert "Server Version" in output, f"Docker not running properly: {output}"
    
    # Test backup timer exists
    terra.succeed("systemctl list-timers | grep backup-to-luna")
  '';
}
