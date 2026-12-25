# Options a site sets to instantiate a Phylactery host.
#
# Everything the host modules used to read from gitignored files at eval time
# (hosts/<host>/disks.json, keys/admin.pub, hosts/<host>/site.nix) now comes in
# through here, so the modules evaluate from a plain git checkout - e.g. as
# `phylactery.nixosModules.terra` in another flake. The flake's own
# nixosConfigurations fill these from those files when they exist (siteModule
# in flake.nix); a consumer sets them directly.
{ config, lib, ... }:

{
  options.phylactery = {
    disks = {
      disk1 = lib.mkOption {
        type = lib.types.str;
        example = "nvme-Samsung_SSD_990_PRO_2TB_S7PJNJ0L405655E";
        description = ''
          /dev/disk/by-id name of the boot + sys (+ data) disk. The installer
          writes it to disks.json at install time; a consumer flake sets it.
        '';
      };
      disk2 = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        example = "nvme-eui.0025384461407238";
        description = ''
          Optional second disk (terra only: the data mirror). null means a
          single-device pool; `zpool attach` can mirror it later
          (docs/add-mirror-disk.md).
        '';
      };
      beside = lib.mkOption {
        type = lib.types.listOf (lib.types.enum [ "disk1" "disk2" ]);
        default = [ ];
        example = [ "disk1" ];
        description = ''
          The disks that hold partitions of something else, which stay: the installer
          has made phylactery's partitions in the free space of these (#29), and
          disko formats those one by one. Any other disk is erased as a whole. Only
          the install reads this; the installed system is the same either way.
        '';
      };
    };

    lab = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Test-only. Opens the initrd emergency shell (unauthenticated root) so a
        failed unlock can be debugged from a serial console. Never on a real
        machine: that shell can ask the TPM to unseal the disk. The flake's
        `<host>-<system>-lab` configurations set it; the e2e installs those.
      '';
    };

    adminKeyFiles = lib.mkOption {
      type = lib.types.listOf lib.types.path;
      default = [ ];
      description = ''
        Public-key files authorized for root over SSH. The flake's own
        configurations point this at keys/admin.pub when the file exists; a
        consumer can set this or users.users.root.openssh.authorizedKeys.keys.
      '';
    };
  };

  config = {
    # Console login is disabled on these hosts. A root with no SSH key is a box
    # nobody can enter - refuse to build one.
    assertions = [{
      assertion = config.users.users.root.openssh.authorizedKeys.keys != [ ]
               || config.users.users.root.openssh.authorizedKeys.keyFiles != [ ];
      message = "phylactery: root has no SSH authorized key. Set users.users.root.openssh.authorizedKeys.keys (or phylactery.adminKeyFiles); console login is disabled, so this would install a machine nobody can log into.";
    }];
  };
}
