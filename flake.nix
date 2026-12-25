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
    
    # Reusable host modules. Each is self-contained - it pulls in the disko and
    # lanzaboote modules it needs - so a consumer flake lists exactly one:
    #   modules = [ phylactery.nixosModules.terra { phylactery.disks.disk1 = "..."; } ... ];
    # The site-specific inputs are options (modules/phylactery.nix); nothing
    # here reads a gitignored file, so these evaluate from a plain git source.
    hostModule = name: {
      imports = [
        disko.nixosModules.disko
        lanzaboote.nixosModules.lanzaboote
        ./modules/common.nix
        ./hosts/${name}
      ];
    };

    # What the flake's OWN configurations add on top: the install-time files the
    # installer writes into its working copy of this tree. They are gitignored -
    # absent from a git source, present in the installer's, the e2e's and
    # deploy.sh's path-based copies - so each is read only when it exists.
    siteModule = name: { lib, ... }:
      let
        disksFile = ./hosts/${name}/disks.json;
        siteFile = ./hosts/${name}/site.nix;
        adminKey = ./keys/admin.pub;
        disks = builtins.fromJSON (builtins.readFile disksFile);
      in {
        imports = lib.optional (builtins.pathExists siteFile) siteFile;
        config = lib.mkMerge [
          (lib.mkIf (builtins.pathExists disksFile) {
            phylactery.disks = {
              disk1 = disks.disk1;
              disk2 = if (disks ? disk2) && disks.disk2 != "" then disks.disk2 else null;
              beside = disks.beside or [ ];
            };
          })
          { phylactery.adminKeyFiles = lib.optional (builtins.pathExists adminKey) adminKey; }
        ];
      };

    # Track flake source revision
    revisionModule = {
      system.configurationRevision = self.rev or self.dirtyRev or "unknown";
      system.nixos.label =
        if self ? rev then "git-${builtins.substring 0 7 self.rev}"
        else if self ? dirtyRev then "dirty-${builtins.substring 0 7 self.dirtyRev}"
        else "unknown";
    };

    # The flake's own configurations (also exported as lib.mkHost).
    #
    # `lab = true` is the test-only variant (phylactery.lab): same host, but the
    # initrd emergency shell is open so a failed unlock can be debugged from a
    # serial console. Production installs must use the plain configuration - that
    # shell would let anyone holding the hardware have the TPM unseal the disk.
    mkHost = { system, name, lab ? false, modules ? [ ] }: lib.nixosSystem {
      inherit system;
      specialArgs = { inherit inputs; };
      modules = [ (hostModule name) (siteModule name) revisionModule { phylactery.lab = lab; } ] ++ modules;
    };

    # The part of this tree that the ISO carries (/etc/nixos-installer): ONLY the files the
    # installer's `nix build .#nixosConfigurations.<host>` needs. With `./.` any change
    # (scripts/, test/, docs/, README) rebuilt the ISO. The e2e installs a system built
    # outside the guest and never evaluates this copy: the check installer-source does.
    installerSource = lib.fileset.toSource {
      root = ./.;
      fileset = lib.fileset.unions [
        ./flake.nix
        ./flake.lock
        ./modules
        ./keys
        ./bootstrap
        # modules/status.nix builds its package from here; the page and the tests are not in it.
        (lib.fileset.difference ./status (lib.fileset.unions [ ./status/web ./status/tests ]))
        # hosts/ WITHOUT the per-host disks.json: the e2e bakes those (virtio-disk1/2) and
        # they must NOT enter the ISO, or the ISO rebuilds per host and stops being shared.
        # The installer writes disks.json at install time (non-hermetic), and the hermetic
        # path uses the pre-built closure, so the ISO never needs it.
        (lib.fileset.fileFilter (f: f.name != "disks.json") ./hosts)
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

    # For other flakes: see README "Use from your own flake".
    nixosModules = {
      common = {
        imports = [
          disko.nixosModules.disko
          lanzaboote.nixosModules.lanzaboote
          ./modules/common.nix
        ];
      };
      terra = hostModule "terra";
      luna = hostModule "luna";
    };
    lib = { inherit mkHost; };

    # Packages (generated for all systems)
    packages = forAllSystems (system: let
      pkgs = nixpkgs.legacyPackages.${system};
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
            environment.etc."nixos-installer".source = installerSource;
          }
        ];
      }).config.system.build.isoImage;
    in {
      installerIso = mkInstallerIso false;
      installerIsoFirmware = mkInstallerIso true;

      # Alias for backwards compatibility
      minimalIso = self.packages.${system}.installerIso;

      # The status slice (ticket #11): the probe + console, and the Svelte page
      # with its state gallery (dist/gallery.html).
      phylactery-status = pkgs.callPackage ./status/package.nix { };
      status-page = pkgs.callPackage ./status/web/package.nix { };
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
      # What modules/tpm-unlock.nix gives a system with two volumes, images in unlockDir.
      unlockDir = "/tmp/phylactery-volume-tools";
      unlock = (lib.nixosSystem {
        inherit system;
        modules = [ ./modules/tpm-unlock.nix {
          system.stateVersion = "25.05";
          tpm-unlock.devices = { sys-crypt = "${unlockDir}/sys"; data1-crypt = "${unlockDir}/data1"; };
          tpm-unlock.order = [ "sys-crypt" "data1-crypt" ];
        } ];
      }).config;
    in {
      # The console banner and tpm-unlock-status on the same cases: read gaps, the
      # regular stages, every state of the slots and of the volume check.
      console-banner = let
        args = { inherit pkgs; keyFile = "/boot/LUKSKEY.BIN"; recordFile = "/etc/phylactery/record"; };
        banner = import ./modules/console-banner.nix args;
        status = import ./modules/unlock-status.nix args;
      in pkgs.runCommand "phylactery-console-banner-test" {} ''
        bash ${./test/console-banner-test.sh} ${banner}/bin/phylactery-console-banner ${status}/bin/phylactery-unlock-status
        touch $out
      '';

      # scripts/deploy.sh: the exit code and the output of nixos-rebuild on the host.
      deploy-script = pkgs.runCommand "phylactery-deploy-script-test" {} ''
        bash ${./test/deploy-test.sh} ${./scripts/deploy.sh}
        touch $out
      '';

      # The tools that take volumes as arguments: a part of them, swapped answers.
      volume-tools = let
        tool = name: lib.getExe (lib.findFirst (p: lib.getName p == name) (throw "tpm-unlock.nix has no ${name}") unlock.environment.systemPackages);
      in pkgs.runCommand "phylactery-volume-tools" { nativeBuildInputs = [ pkgs.cryptsetup ]; } ''
        bash ${./test/volume-tools-test.sh} ${unlockDir} ${tool "phylactery-passphrase-replaced"} ${tool "tpm-auto-enroll"} ${tool "tpm-enroll"}
        touch $out
      '';

      # What the initrd says when it cannot start the system, from a stored journal.
      emergency-text = let
        runDir = "/tmp/phylactery-emergency-text";
        volumeCheck = import ./modules/volume-check.nix { inherit pkgs runDir; };
      in pkgs.runCommand "phylactery-emergency-text" { nativeBuildInputs = [ pkgs.systemd ]; } ''
        PATH="$PATH:${pkgs.systemd}/lib/systemd"
        bash ${./test/emergency-text-test.sh} ${volumeCheck.check}/bin/phylactery-volume-check ${runDir}
        touch $out
      '';

      # No shell line in bootstrap/ or modules/ discards an error and its exit
      # code without a `# discard-ok: <reason>` on the line (#22).
      discarded-errors = pkgs.runCommand "phylactery-discarded-errors" {
        src = lib.fileset.toSource {
          root = ./.;
          fileset = lib.fileset.unions [ ./scripts/check-discarded-errors.sh ./bootstrap ./modules ];
        };
      } ''
        cd $src && bash scripts/check-discarded-errors.sh bootstrap modules
        touch $out
      '';

      # phylactery-sb-rekey (#17): its order, cut at every step, with stubs around it.
      sb-rekey = pkgs.runCommand "phylactery-sb-rekey-test" {
        nativeBuildInputs = with pkgs; [ (python3.withPackages (p: [ p.pytest p.pytest-xdist ])) openssl sbsigntool util-linux binutils-unwrapped nix ];
      } ''
        export SB_REKEY=${./modules/sb-rekey.py} EFI_BINARY="$(echo ${pkgs.systemd}/lib/systemd/boot/efi/systemd-boot*.efi)"
        cp ${./test/test_sb_rekey.py} test_sb_rekey.py
        PYTHONDONTWRITEBYTECODE=1 pytest -q -p no:cacheprovider -n 4 --durations=3 test_sb_rekey.py
        touch $out
      '';

      # bootstrap/partitions.py (#29): each state of a disk, and what stays as it was, on disk images.
      partitions = pkgs.runCommand "phylactery-partitions-test" {
        nativeBuildInputs = with pkgs; [ (python3.withPackages (p: [ p.pytest p.pytest-xdist ])) util-linux e2fsprogs cryptsetup ];
      } ''
        export PARTITIONS=${./bootstrap/partitions.py} HOSTS=${lib.fileset.toSource { root = ./hosts; fileset = lib.fileset.fileFilter (f: f.name == "partitions.json") ./hosts; }}
        cp ${./test/test_partitions.py} test_partitions.py
        PYTHONDONTWRITEBYTECODE=1 pytest -q -p no:cacheprovider -n 4 test_partitions.py
        touch $out
      '';

      # What disko does to a disk of phylactery.disks.beside (#29): its script has neither the disk nor a
      # command that writes a partition table, and the installed system is the one of a whole disk.
      disk-layout = let
        eval = name: disks: (lib.nixosSystem {
          inherit system;
          modules = [ (hostModule name) { phylactery.disks = { disk1 = "virtio-one"; } // disks;
            users.users.root.openssh.authorizedKeys.keys = [ "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA evaluation" ]; } ];
        }).config.system.build;
        script = name: disks: (eval name disks).diskoScript;
        two = { disk2 = "virtio-two"; };
        same = map (name: (eval name { }).toplevel.drvPath == (eval name { beside = [ "disk1" ]; }).toplevel.drvPath) [ "terra" "luna" ];
      in assert lib.assertMsg (same == [ true true ]) "the installed system depends on phylactery.disks.beside: ${builtins.toJSON same}";
        pkgs.runCommand "phylactery-disk-layout" { } ''
          has() { grep -qE -- "$2" "$1" || { echo "$1 lacks: $2"; exit 1; }; }
          has_not() { ! grep -nE -- "$2" "$1" || { echo "$1 has: $2"; exit 1; }; }
          tables='^[^#]*(sgdisk|sfdisk|parted|wipefs) '
          for s in ${script "terra" (two // { beside = [ "disk1" "disk2" ]; })} ${script "luna" { beside = [ "disk1" ]; }}; do
            has_not $s 'virtio-|by-id'
            has_not $s "$tables"
            has $s 'luksFormat "/dev/disk/by-partlabel/sys"'
            has $s '/dev/disk/by-partlabel/disk-disk1-ESP'
            has $s '^ *for dev in *;'   # the disks that disko erases first: none
          done
          # one of the two stays
          has_not ${script "terra" (two // { beside = [ "disk1" ]; })} virtio-one
          has ${script "terra" (two // { beside = [ "disk1" ]; })} virtio-two
          has ${script "terra" (two // { beside = [ "disk2" ]; })} virtio-one
          has_not ${script "terra" (two // { beside = [ "disk2" ]; })} virtio-two
          # a whole disk, and that the patterns find what they look for
          has ${script "luna" { }} virtio-one
          has ${script "luna" { }} "$tables"
          has ${script "luna" { }} '^ *for dev in /dev/disk/by-id/virtio-one *;'
          touch $out
        '';

      # What the installer does between disko and the reboot, with stubs.
      installer-functions = pkgs.runCommand "phylactery-installer-functions" {
        nativeBuildInputs = [ pkgs.util-linux pkgs.procps ];
      } ''
        bash ${./test/installer-test.sh} ${./bootstrap/installer.sh} ${toString unlock.boot.initrd.availableKernelModules}
        touch $out
      '';

      # bootstrap/config-volume.sh: the Wi-Fi keys of phylactery.conf (#31).
      config-volume = pkgs.runCommand "phylactery-config-volume-test" { } ''
        bash ${./test/config-volume-test.sh} ${./bootstrap/config-volume.sh}
        touch $out
      '';

      # Evaluation only: both hosts from the files on the ISO and nothing else, as the
      # installer does it. status/ was not among them, and the first install on hardware
      # stopped after the disk was partitioned (#32).
      installer-source = let
        onIso = (import "${installerSource}/flake.nix").outputs (inputs // {
          self = onIso // { outPath = installerSource; };
        });
        toplevel = name: (onIso.lib.mkHost {
          inherit system name;
          modules = [ {
            phylactery.disks.disk1 = "virtio-test";
            phylactery.wifi.enable = true;
            users.users.root.openssh.authorizedKeys.keys = [ "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA evaluation" ];
          } ];
        }).config.system.build.toplevel.drvPath;
      in pkgs.writeText "phylactery-installer-source"
        (lib.concatMapStrings (name: builtins.unsafeDiscardStringContext (toplevel name) + "\n") hosts);

      # Evaluation only. A consumer with a disk layout of its own, a ZFS root on two disks:
      # the host module leaves its root device alone, and no assertion fails. And LVM starts
      # no volume group by itself, in the initrd and in the running system.
      consumer-evaluation = let
        eval = name: site: (lib.nixosSystem {
          inherit system;
          modules = [ (hostModule name) site {
            phylactery.disks.disk1 = "virtio-test";
            users.users.root.openssh.authorizedKeys.keys = [ "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA evaluation" ];
          } ];
        }).config;
        own = eval "terra" {
          disko.enableConfig = false;
          fileSystems = {
            "/" = { device = "sys/root"; fsType = "zfs"; };
            "/boot" = { device = "/dev/disk/by-partlabel/disk-disk1-ESP"; fsType = "vfat"; };
            "/data" = { device = "tank"; fsType = "zfs"; };
          };
          tpm-unlock.devices = lib.mkForce (lib.genAttrs [ "sys1-crypt" "sys2-crypt" "data1-crypt" ] (v: "/dev/disk/by-partlabel/${lib.removeSuffix "-crypt" v}"));
          tpm-unlock.order = lib.mkForce [ "sys1-crypt" "sys2-crypt" "data1-crypt" ];
        };
        facts = c: {
          root = c.fileSystems."/".device;
          failed = map (a: a.message) (lib.filter (a: !a.assertion) c.assertions);
          lvm = map (lib.hasInfix "activation/auto_activation_volume_list = []")
            [ c.boot.initrd.systemd.contents."/etc/lvm/lvm.conf".text c.environment.etc."lvm/lvm.conf".text ];
        };
        # A shell in the initrd makes a lab system, whichever option opened it (modules/sb-rekey.py).
        lab = c: lib.hasInfix "lab=1" c.system.systemBuilderCommands;
        want = root: { inherit root; failed = [ ]; lvm = [ true true ]; };
        luna = eval "luna" { };
        found = { own = facts own; terra = facts (eval "terra" { }); luna = facts luna;
          wifi = facts (eval "luna" { phylactery.wifi.enable = true; });
          lab = map lab [ luna (eval "luna" { phylactery.lab = true; }) (eval "luna" { boot.initrd.systemd.emergencyAccess = lib.mkForce true; }) ]; };
        expected = { own = want "sys/root"; terra = want "/dev/disk/by-vdev/sys-crypt"; luna = want "/dev/disk/by-vdev/sys-crypt";
          wifi = want "/dev/disk/by-vdev/sys-crypt";
          lab = [ false true true ]; };
      in if found == expected then pkgs.writeText "phylactery-consumer-evaluation" (builtins.toJSON found)
        else throw "consumer-evaluation: found ${builtins.toJSON found}, expected ${builtins.toJSON expected}";

      # status/: schema, texts, fixtures, readers and the console renderer.
      status-tests = pkgs.runCommand "phylactery-status-tests" {
        nativeBuildInputs = [ (pkgs.python3.withPackages (p: [ p.jsonschema p.pytest ])) ];
        src = lib.fileset.toSource {
          root = ./.;
          fileset = lib.fileset.unions [ ./status/pyproject.toml ./status/phylactery_status ./status/schema ./status/texts.json ./status/tests ./test/fixtures/status ];
        };
      } ''
        cp -r $src source && chmod -R u+w source && cd source/status
        PYTHONDONTWRITEBYTECODE=1 pytest -q -p no:cacheprovider tests
        touch $out
      '';

      integration = pkgs.testers.nixosTest {
        name = "terra-luna-integration";

        nodes = {
          terra = { config, pkgs, lib, ... }: {
            imports = [ self.nixosModules.terra ];
            phylactery.disks.disk1 = "virtio-test";
            users.users.root.openssh.authorizedKeys.keys = [ "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA nixos-test" ];
            
            disko.devices = lib.mkVMOverride { };
            tpm-unlock.devices = lib.mkVMOverride { };
            tpm-unlock.order = lib.mkVMOverride [ ];
            boot.lanzaboote.enable = lib.mkVMOverride false;
            boot.loader.systemd-boot.enable = lib.mkVMOverride true;
            boot.initrd.systemd.enable = lib.mkVMOverride false;
            environment.systemPackages = [ pkgs.jq ];
            
            virtualisation = {
              memorySize = 2048;
              cores = 2;
            };
          };

          luna = { config, pkgs, lib, ... }: {
            imports = [ self.nixosModules.luna ];
            phylactery.disks.disk1 = "virtio-test";
            users.users.root.openssh.authorizedKeys.keys = [ "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA nixos-test" ];
            
            disko.devices = lib.mkVMOverride { };
            tpm-unlock.devices = lib.mkVMOverride { };
            tpm-unlock.order = lib.mkVMOverride [ ];
            boot.lanzaboote.enable = lib.mkVMOverride false;
            boot.loader.systemd-boot.enable = lib.mkVMOverride true;
            boot.initrd.systemd.enable = lib.mkVMOverride false;
            environment.systemPackages = [ pkgs.jq ];
            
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

          # The status document (status/, #11): the probe writes a document that
          # validates, built from this host's real pools, snapshots and
          # replication, and `phylactery` renders it. `phylactery` exits 1 on a
          # document that does not match the schema.
          with subtest("status document on terra: pools, snapshots, replication as they are"):
              terra.succeed("systemctl start phylactery-status.service")
              doc = terra.succeed("cat /run/phylactery/status.json")
              print(doc)
              terra.succeed("jq -e '.probe.state != \"failed\"' /run/phylactery/status.json")
              terra.succeed("jq -e '.pools.items[] | select(.name == \"tank\") | .state == \"ONLINE\"' /run/phylactery/status.json")
              terra.succeed("jq -e '.snapshots.items[] | select(.dataset == \"tank/docker\") | .age == \"within\" and .count >= 1' /run/phylactery/status.json")
              terra.succeed("jq -e '.replication.role == \"sender\" and (.replication.jobs[0].last_result == \"success\")' /run/phylactery/status.json")
              out = terra.succeed("phylactery")
              print(out)
              assert "Disk unlock" in out and "Pool tank" in out, out
          with subtest("status document on luna: receiver"):
              luna.succeed("systemctl start phylactery-status.service")
              luna.succeed("jq -e '.replication.role == \"receiver\" and (.replication.received[0].count >= 1)' /run/phylactery/status.json")
              luna.succeed("phylactery >/dev/null")
        '';
      };
    } // import ./test/secure-boot.nix { inherit pkgs lanzaboote; }
      # Volumes swapped on the disk of a signed system (#12), per disk layout.
      // lib.listToAttrs (map (layout: lib.nameValuePair "volume-swap-${layout}"
        (import ./test/volume-swap.nix { inherit pkgs lanzaboote layout; })) [ "luna" "terra" "mirror" ])
      # The installer on a simulated Wi-Fi (#31).
      // { wifi = import ./test/wifi.nix { inherit pkgs; }; }
      # The Secure Boot keys replaced (#17).
      // { secureboot-rekey = import ./test/secureboot-rekey.nix { inherit pkgs lanzaboote; }; });

  };
}
