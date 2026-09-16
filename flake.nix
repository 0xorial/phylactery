{
  description = "Phylactery — encrypted-by-default NixOS hosts (terra + luna) with ZFS replication";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    
    disko = {
      url = "github:nix-community/disko";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    
    lanzaboote = {
      url = "github:nix-community/lanzaboote";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs = { self, nixpkgs, disko, lanzaboote, ... }@inputs: 
  let
    lib = nixpkgs.lib;
    
    # === ARCHITECTURE LIST (only place systems are defined) ===
    systems = [ "x86_64-linux" "aarch64-linux" ];
    
    # Generate attribute sets for all systems
    forAllSystems = f: lib.genAttrs systems f;
    
    # Helper to create a NixOS configuration for a given system.
    #
    # `lab = true` is the test-only variant: same host, but modules/common.nix
    # opens the initrd emergency shell so a failed unlock can be debugged from a
    # serial console. Production installs must use the plain configuration - that
    # shell would let anyone holding the hardware have the TPM unseal the disk.
    mkHost = { system, name, lab ? false }: lib.nixosSystem {
      inherit system;
      specialArgs = { inherit inputs lab; };
      modules = [
        disko.nixosModules.disko
        lanzaboote.nixosModules.lanzaboote
        ./hosts/${name}
        ./modules/common.nix
        # Track flake source revision
        {
          system.configurationRevision = self.rev or self.dirtyRev or "unknown";
          system.nixos.label = 
            if self ? rev then "git-${builtins.substring 0 7 self.rev}"
            else if self ? dirtyRev then "dirty-${builtins.substring 0 7 self.dirtyRev}"
            else "unknown";
        }
      ];
    };
    
    # Host names
    hosts = [ "terra" "luna" ];
    
    # Generate all host configurations for all systems.
    # Creates: terra-x86_64-linux, terra-aarch64-linux, luna-x86_64-linux, ...
    # plus a `-lab` variant of each (see mkHost) that the e2e harness installs.
    allHostConfigs = lib.listToAttrs (lib.flatten (
      map (host: map (system: [
        { name = "${host}-${system}";
          value = mkHost { inherit system; name = host; }; }
        { name = "${host}-${system}-lab";
          value = mkHost { inherit system; name = host; lab = true; }; }
      ]) systems) hosts
    ));
  in {
    nixosConfigurations = allHostConfigs;

    # Packages (generated for all systems)
    packages = forAllSystems (system: let
      # Self-contained installer ISO with embedded flake.
      #
      # bareMetal = false: lean, virtio-only, no firmware blobs (~540 MiB) - the
      #   image the e2e loop rebuilds constantly.
      # bareMetal = true:  stock hardware support + redistributable firmware, for
      #   installing on real machines. Built by `FIRMWARE=1 ./scripts/build-iso.sh`.
      # See bootstrap/iso.nix for why the distinction exists.
      mkInstallerIso = bareMetal: (lib.nixosSystem {
        inherit system;
        specialArgs = { inherit bareMetal; };
        modules = [
          ./bootstrap/iso.nix
          {
            # Embed the flake source into the ISO — but ONLY the files the
            # installer's `nix build .#nixosConfigurations.<host>` actually
            # needs. Embedding `./.` made ANY repo change (scripts/, test/,
            # docs/, README) rebuild the ISO; this allowlist scopes rebuilds
            # to changes that genuinely alter the installed system.
            environment.etc."nixos-installer".source = lib.fileset.toSource {
              root = ./.;
              fileset = lib.fileset.unions [
                ./flake.nix
                ./flake.lock
                ./modules
                ./keys
                ./bootstrap
                # hosts/ WITHOUT the per-host disks.json: the e2e bakes those
                # (virtio-disk1/2) and they must NOT enter the ISO, or the ISO
                # rebuilds per host and stops being shared. The installer writes
                # disks.json at install time (non-hermetic), and the hermetic
                # path uses the pre-built closure, so the ISO never needs it.
                (lib.fileset.fileFilter (f: f.name != "disks.json") ./hosts)
              ];
            };
          }
        ];
      }).config.system.build.isoImage;
    in {
      installerIso = mkInstallerIso false;
      installerIsoFirmware = mkInstallerIso true;

      # Alias for backwards compatibility
      minimalIso = self.packages.${system}.installerIso;
    });

    # Dev shell for the devcontainer/QEMU harness (see .devcontainer/README.md)
    devShells = forAllSystems (system: let
      pkgs = nixpkgs.legacyPackages.${system};
    in {
      default = pkgs.mkShell {
        packages = with pkgs; [ qemu swtpm ];
        # EFI firmware for scripts/boot-iso-qemu.sh
        QEMU_FW = pkgs.OVMF.fd;
      };
    });

    # Integration tests (generated for all systems)
    checks = forAllSystems (system: let
      pkgs = nixpkgs.legacyPackages.${system};
    in {
      integration = pkgs.testers.nixosTest {
        name = "terra-luna-integration";

        nodes = {
          terra = { config, pkgs, lib, ... }: {
            imports = [ 
              disko.nixosModules.disko
              lanzaboote.nixosModules.lanzaboote
              ./hosts/terra
              ./modules/common.nix
            ];
            
            disko.devices = lib.mkVMOverride { };
            tpm-unlock.devices = lib.mkVMOverride { };
            boot.lanzaboote.enable = lib.mkVMOverride false;
            boot.loader.systemd-boot.enable = lib.mkVMOverride true;
            boot.initrd.systemd.enable = lib.mkVMOverride false;
            
            virtualisation = {
              memorySize = 2048;
              cores = 2;
            };
          };

          luna = { config, pkgs, lib, ... }: {
            imports = [
              disko.nixosModules.disko
              lanzaboote.nixosModules.lanzaboote
              ./hosts/luna
              ./modules/common.nix
            ];
            
            disko.devices = lib.mkVMOverride { };
            tpm-unlock.devices = lib.mkVMOverride { };
            boot.lanzaboote.enable = lib.mkVMOverride false;
            boot.loader.systemd-boot.enable = lib.mkVMOverride true;
            boot.initrd.systemd.enable = lib.mkVMOverride false;
            
            virtualisation = {
              memorySize = 1024;
              cores = 1;
            };
          };
        };

        testScript = ''
          start_all()

          terra.wait_for_unit("multi-user.target")
          luna.wait_for_unit("multi-user.target")

          terra.wait_for_unit("sshd.service")
          luna.wait_for_unit("sshd.service")

          terra.wait_for_unit("docker.service")
          terra.succeed("docker info")

          terra.succeed("ping -c 1 luna")
          luna.succeed("ping -c 1 terra")

          # File-backed pools: the test VMs have no real data disks
          terra.succeed("truncate -s 512M /root/tank.img && zpool create tank /root/tank.img && zfs create tank/docker")
          luna.succeed("truncate -s 512M /root/store.img && zpool create store /root/store.img && zfs create store/backup")

          terra.succeed("echo 'integrity matters' > /tank/docker/file.txt")

          # sanoid takes the point-in-time snapshots (--wait: the unit is
          # Type=simple, so plain start returns before snapshots exist)
          terra.succeed("systemctl start --wait sanoid.service")
          terra.succeed("zfs list -t snapshot -o name | grep 'tank/docker@autosnap'")

          # One-time key exchange (mirrors the syncoid-keygen + keys/syncoid.pub flow)
          terra.succeed("systemctl start syncoid-keygen.service")
          pubkey = terra.succeed("cat /var/lib/syncoid/id_ed25519.pub").strip()
          luna.succeed(f"mkdir -p /root/.ssh && echo '{pubkey}' >> /root/.ssh/authorized_keys")

          # Replicate through the real systemd unit (--wait, same reason)
          terra.succeed("systemctl start --wait syncoid-tank-docker.service")

          # Verify: snapshots arrived, data restores readable, pool scrubs clean
          luna.succeed("zfs list -t snapshot -o name | grep 'store/backup/terra@'")
          luna.succeed("zfs set mountpoint=/mnt/restore store/backup/terra")
          luna.succeed("zfs mount store/backup/terra")
          luna.succeed("grep -q 'integrity matters' /mnt/restore/file.txt")
          luna.succeed("zpool scrub -w store")
          luna.succeed("zpool status store | grep -q 'No known data errors'")
        '';
      };
    } // import ./test/secure-boot.nix { inherit pkgs lanzaboote; });

  };
}
