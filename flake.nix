{
  description = "NixOS configurations for terra and luna";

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
    
    # Helper to create a NixOS configuration for a given system
    mkHost = system: name: lib.nixosSystem {
      inherit system;
      specialArgs = { inherit inputs; };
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
    
    # Generate all host configurations for all systems
    # Creates: terra-x86_64-linux, terra-aarch64-linux, luna-x86_64-linux, etc.
    allHostConfigs = lib.listToAttrs (lib.flatten (
      map (host: map (system: {
        name = "${host}-${system}";
        value = mkHost system host;
      }) systems) hosts
    ));
  in {
    nixosConfigurations = allHostConfigs;

    # Packages (generated for all systems)
    packages = forAllSystems (system: {
      # Self-contained installer ISO with embedded flake
      installerIso = (lib.nixosSystem {
        inherit system;
        modules = [ 
          ./bootstrap/iso.nix
          {
            # Embed the flake source into the ISO
            environment.etc."nixos-installer".source = ./.;
          }
        ];
      }).config.system.build.isoImage;
      
      # Alias for backwards compatibility
      minimalIso = self.packages.${system}.installerIso;
    });

    # Integration tests (generated for all systems)
    checks = forAllSystems (system: {
      integration = nixpkgs.legacyPackages.${system}.testers.nixosTest {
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
          
          luna.wait_for_unit("rsyncd.service")
          
          terra.succeed("ping -c 1 luna")
          luna.succeed("ping -c 1 terra")
          
          terra.succeed("mkdir -p /data/docker/test")
          terra.succeed("echo 'test' > /data/docker/test/file.txt")
          luna.succeed("mkdir -p /data/backup/terra")
          terra.succeed("rsync -avz /data/docker/ luna:/data/backup/terra/")
          luna.succeed("test -f /data/backup/terra/test/file.txt")
        '';
      };
    });

  };
}
