# Throwaway consumer of phylactery.nixosModules.*, used to prove the exported
# modules evaluate from a plain git tree (no disks.json / site.nix / admin.pub).
#
#   nix eval --no-write-lock-file --override-input phylactery path:/clean/checkout \
#     .#nixosConfigurations.terra.config.system.build.toplevel.drvPath
{
  inputs.phylactery.url = "github:0xorial/phylactery";
  inputs.nixpkgs.follows = "phylactery/nixpkgs";

  outputs = { nixpkgs, phylactery, ... }:
    let
      site = {
        users.users.root.openssh.authorizedKeys.keys = [
          "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA consumer-test"
        ];
      };
    in {
      nixosConfigurations = {
        terra = nixpkgs.lib.nixosSystem {
          system = "x86_64-linux";
          modules = [
            phylactery.nixosModules.terra
            { phylactery.disks.disk1 = "nvme-Samsung_SSD_990_PRO_2TB_S7PJNJ0L405655E"; }
            ./site.nix
            site
          ];
        };
        luna = nixpkgs.lib.nixosSystem {
          system = "x86_64-linux";
          modules = [
            phylactery.nixosModules.luna
            { phylactery.disks.disk1 = "ata-luna-disk"; }
            ./site.nix
            site
          ];
        };
      };
    };
}
