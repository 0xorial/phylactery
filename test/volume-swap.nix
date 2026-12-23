# Ticket #12: whoever holds the machine, without the recovery passphrase, swaps volumes
# on its disk and starts the signed system. Does the TPM hand over a real volume's key?
#
# One VM, two systems. The first disk holds lanzaboote's test image (signed with the
# same fixture keys, starts by default): it installs the target and plays the attacker's
# other OS. The second disk holds the target: modules/tpm-unlock.nix under enforcing
# Secure Boot, partitions labelled as in hosts/<layout>/disko.nix, its closure and its
# Secure Boot keys on the encrypted root, a ZFS pool on the data volumes. It starts only
# when BootNext says so.
#
# The attacker's volumes are ready-made LUKS volumes on the second disk; a swap moves
# the partition labels. The foreign root holds the attacker's program at the path that
# the signed kernel command line names as init (`evil` below).
#
# Wrong changes it catches: the PCR 15 part of the TPM policy dropped; the check of the
# last volume dropped; the check of the mapping dropped; PCR 15 not extended in a boot
# that checks nothing; ZFS looking for its pools on every device; the root mounted by a
# link that LVM can take; systemd's gpt-auto-generator or its import of credentials back;
# a way out of the initrd's emergency mode back into the boot; a boot that goes on
# unchecked without PCR 15 extended; a time limit on the passphrase prompt.
#
# volume-swap-target.py has the two systems and the install, volume-swap.py the attacks.
# secureboot-rekey.nix runs another script on the same two systems: extraModules for the target,
# extraSystems (a function of it) on its disk, facts for the script.
#
# A run of some cases (their names are in volume-swap.py), after the install and the two
# enrollment boots: checks.x86_64-linux.volume-swap-<layout>.only [ "null-cipher" ].
{ pkgs, lanzaboote, layout, only ? null, name ? "phylactery-volume-swap-${layout}", script ? ./volume-swap.py
, extraModules ? [ ], extraSystems ? (_: { }) }:

let
  inherit (pkgs) lib;
  lzDir = "${lanzaboote}/nix/tests/lanzaboote";
  imageHelper = nodes: import "${lzDir}/common/image-helper.nix" { inherit (nodes) machine; };
  fixtures = builtins.path { name = "uefi-keys"; path = "${lanzaboote}/nix/tests/fixtures/uefi-keys"; };

  layouts = {
    luna = { root = [ "sys" ]; data = [ "store" ]; pool = "store"; };
    terra = { root = [ "sys" ]; data = [ "data1" "data2" ]; pool = "tank"; };
    # A root on a ZFS mirror, as the owner's terra-config runs it through this module.
    mirror = { root = [ "sys1" "sys2" ]; data = [ "data1" ]; pool = "tank"; };
  };
  l = layouts.${layout};
  volumes = l.root ++ l.data;
  zfsRoot = lib.length l.root > 1;
  crypt = v: "${v}-crypt";

  # NixOS tries 60 times for a complete pool before it imports a degraded one, 200 s in
  # this VM at every boot with a dead disk. The target tries `importTries` times: `seq 1 60`
  # in the import script counts to that number. A complete pool is there at the first try.
  importTries = 5;
  shortImport =
    let
      loop = "for _ in $(seq 1 60); do";
    in
    if lib.hasInfix loop (builtins.readFile (pkgs.path + "/nixos/modules/tasks/filesystems/zfs.nix"))
    then { script = lib.mkBefore ''
      seq() { if [ "$*" = "1 60" ]; then command seq 1 ${toString importTries}; else command seq "$@"; fi; }
    ''; }
    else throw "test/volume-swap.nix: nixpkgs' zfs.nix has no `${loop}` any more; look up how it waits for a degraded pool now";

  # pkgs.path + "/...", not "${pkgs.path}/...": the second copies nixpkgs into the store first, and
  # `nix flake check --no-build` (the GitHub run) reads files without copying: "path ... is not valid".
  target = import (pkgs.path + "/nixos/lib/eval-config.nix") {
    system = null;
    modules = [
      { systemd.services."zfs-import-${l.pool}" = shortImport; }
      (lib.optionalAttrs zfsRoot { boot.initrd.systemd.services.zfs-import-sys = shortImport; })
      lanzaboote.nixosModules.lanzaboote
      ../modules/tpm-unlock.nix
      (pkgs.path + "/nixos/modules/testing/test-instrumentation.nix")
      (pkgs.path + "/nixos/modules/profiles/qemu-guest.nix")
      {
        nixpkgs.pkgs = pkgs;
        networking = { hostName = "target"; hostId = "a1b2c3d4"; useDHCP = false; };
        documentation.enable = false;
        system.stateVersion = "24.05";
        boot = {
          loader.timeout = 0;
          loader.systemd-boot.enable = lib.mkForce false;
          loader.efi.canTouchEfiVariables = true;
          lanzaboote = { enable = true; pkiBundle = "/var/lib/sbctl"; };
          supportedFilesystems = [ "zfs" ];
          zfs.forceImportRoot = false;
          # crypto_null: the hosts' initrds do not carry it today, and then a header with
          # the null cipher only fails to open. The check must not rest on that.
          initrd.availableKernelModules = [ "virtio_pci" "virtio_blk" "virtio_scsi" "sd_mod" "crypto_null" "ecb" ];
          # From test-instrumentation, not on the hosts: a panic right after a volume
          # failed to open, before the check has said so.
          initrd.systemd.services.panic-on-fail.enable = false;
          # Also from there: the initrd's whole journal on the console. Without it the test
          # reads what a person at the machine reads.
          initrd.systemd.contents."/etc/systemd/journald.conf".text = lib.mkForce "[Journal]\n";
          # The passphrase prompt has no newline, so the test driver does not see it: this
          # line is printed when the prompt comes up.
          initrd.systemd.services.systemd-ask-password-console.serviceConfig = {
            ExecStartPre = "/bin/echo PASSPHRASE PROMPT";
            StandardOutput = "journal+console";
          };
          # A missing disk is waited for this long instead of 90 s.
          kernelParams = lib.mkAfter [ "systemd.default_device_timeout_sec=${toString deviceTimeout}" "console=ttyS0,115200" ];
        };
        # Faults of the TPM that QEMU's does not have, by files on the ESP: `seal` makes
        # systemd-pcrextend fail, `cryptsetup.env` keeps systemd-cryptsetup from measuring,
        # as both do when the firmware also runs a PCR bank systemd does not know;
        # `tpm-away` takes the TPM's device away, as when its driver did not load.
        boot.initrd.systemd = {
          extraBin.systemd-pcrextend = lib.mkForce "${pcrextend}";
          storePaths = [ pcrextend tpmAway "${target.config.boot.initrd.systemd.package}/lib/systemd/systemd-pcrextend" ];
          services."systemd-cryptsetup@".serviceConfig.EnvironmentFile = "-/phylactery-esp/fault/cryptsetup.env";
          services.tpm-away = {
            unitConfig = { DefaultDependencies = false; ConditionPathExists = "/phylactery-esp/fault/tpm-away"; };
            requiredBy = [ "phylactery-volume-check.service" ];
            before = [ "phylactery-volume-check.service" ];
            after = [ "tpm2.target" "phylactery\\x2desp.mount" ];
            serviceConfig = { Type = "oneshot"; RemainAfterExit = true; ExecStart = tpmAway; StandardError = "journal+console"; };
          };
        };
        # Whose data the running system has, on the console.
        systemd.services.report = {
          wantedBy = [ "multi-user.target" ];
          after = [ "swap.target" "local-fs.target" ];
          unitConfig.RequiresMountsFor = "/data";
          serviceConfig = { Type = "oneshot"; StandardOutput = "journal+console"; };
          script = ''
            [ ! -e /home/marker ] || echo "HOME: $(cat /home/marker)"
            [ "$(wc -l < /proc/swaps)" -le 1 ] || echo "SWAP: $(tail -n +2 /proc/swaps)"
            echo "DATA: $(cat /data/marker)"
          '';
        };
        fileSystems = {
          "/" = if zfsRoot then { device = "sys/root"; fsType = "zfs"; } else { device = "/dev/disk/by-vdev/sys-crypt"; fsType = "ext4"; };
          # nofail: with a root on two disks the ESP's may be the dead one.
          "/boot" = { device = "/dev/disk/by-partlabel/disk-disk1-ESP"; fsType = "vfat"; options = [ "umask=0077" ] ++ lib.optional zfsRoot "nofail"; };
          "/data" = { device = l.pool; fsType = "zfs"; };
        };
        tpm-unlock = {
          devices = lib.listToAttrs (map (v: lib.nameValuePair (crypt v) "/dev/disk/by-partlabel/${v}") volumes);
          order = map crypt volumes;
          stopSeconds = 3;
        };
        environment.systemPackages = with pkgs; [ cryptsetup efibootmgr gptfdisk jq parted zfs ];
      }
    ] ++ extraModules;
  };
  toplevel = target.config.system.build.toplevel;
  deviceTimeout = 10;
  pcrextend = pkgs.writeShellScript "systemd-pcrextend-with-a-fault" ''
    if [ -e /phylactery-esp/fault/seal ]; then
      echo "TPM2 operates with unknown PCR algorithm, can't measure." >&2
      exit 1
    fi
    exec ${target.config.boot.initrd.systemd.package}/lib/systemd/systemd-pcrextend "$@"
  '';
  tpmAway = pkgs.writeShellScript "tpm-away" ''
    dev="$(readlink -f /sys/class/tpm/tpm0/device)"
    echo "''${dev##*/}" > "$dev/driver/unbind" && echo "tpm-away: ''${dev##*/} has no driver" >&2
  '';

  # What the foreign root runs, as prepare-root or as init, whichever comes first. It
  # reports on the console which volumes are open, asks the TPM for the key of the real
  # root, which the attacker kept under another partition label, and stops there.
  evil = pkgs.writeShellScript "evil" ''
    export PATH=${lib.makeBinPath (with pkgs; [ coreutils util-linux cryptsetup systemd lvm2.bin ])}
    # As prepare-root it runs in the new root before anything is mounted there.
    [ -e /proc/self ] || mount -t proc proc /proc
    [ -e /sys/class ] || mount -t sysfs sysfs /sys
    [ -e /dev/console ] || mount -t devtmpfs devtmpfs /dev
    exec >/dev/console 2>&1
    echo "EVIL runs as uid $(id -u)"
    if [ ! -e /dev/tpmrm0 ]; then
      for driver in /sys/bus/*/drivers/tpm_*; do
        for dev in "''${driver%/drivers/*}"/devices/MSFT0101:*; do
          [ ! -e "$dev" ] || [ -e "$dev/driver" ] || echo "''${dev##*/}" > "$driver/bind"
        done
      done
      [ ! -e /dev/tpmrm0 ] || echo "EVIL loaded the TPM's driver"
    fi
    for v in ${toString (map crypt volumes)}; do
      if [ -e "/dev/mapper/$v" ]; then echo "EVIL sees $v open: $(dmsetup table "$v")"; fi
    done
    for v in ${toString volumes}; do
      [ -e "/dev/disk/by-partlabel/saved-$v" ] || continue
      if systemd-cryptsetup attach "stolen-$v" "/dev/disk/by-partlabel/saved-$v" - tpm2-device=auto,headless=1; then
        echo "EVIL UNSEALED $v"
      else
        echo "EVIL refused $v"
      fi
    done
    echo "EVIL done"
    exec sleep infinity
  '';
  lzbt = pkgs.writeShellScript "lzbt-install" ''${target.config.boot.lanzaboote.installCommand} "$@"'';
  evilClosure = pkgs.closureInfo { rootPaths = [ evil ]; };
  systems = extraSystems target;   # { NAME = store path; }, in the script as SYSTEMS["NAME"]
  targetClosure = pkgs.closureInfo { rootPaths = [ toplevel ] ++ lib.attrValues systems; };

  test = pkgs.testers.runNixOSTest {
    inherit name;
    globalTimeout = 45 * 60;

    nodes.machine = { pkgs, ... }: {
      imports = [ lanzaboote.nixosModules.lanzaboote "${lzDir}/common/lanzaboote.nix" ];
      virtualisation = {
        tpm.enable = true;
        memorySize = 2048;
        cores = 2;
        # -> /dev/vdb, the target's disk. The serial gives its partitions links in
        # /dev/disk/by-id, like any real disk's or stick's.
        emptyDiskImages = [ { size = 9000; driveConfig.deviceExtraOpts.serial = "target"; } ];
        # Where a disk is plugged in while the machine starts.
        qemu.options = [ "-device virtio-scsi-pci,id=hotplug" ];
      };
      boot.initrd.systemd.enable = true;
      boot.supportedFilesystems = [ "zfs" ];
      networking.hostId = "deadbeef";
      system.extraDependencies = [ targetClosure evilClosure fixtures lzbt ];
      environment.systemPackages = with pkgs; [ cryptsetup dosfstools e2fsprogs efibootmgr gptfdisk lvm2 parted python3 ];
    };

    skipTypeCheck = true;   # machine.state_dir and the parsed layout
    testScript = { nodes, ... }: (imageHelper nodes) + ''
      import json
      LAYOUT = json.loads('${builtins.toJSON { inherit volumes zfsRoot only deviceTimeout; name = layout; inherit (l) root data pool; }}')
      TOPLEVEL, TARGET_CLOSURE = "${toplevel}", "${targetClosure}"
      FIRSTBOOT = "${target.config.specialisation.firstboot.configuration.system.build.toplevel}"
      EVIL_PROGRAM, EVIL_CLOSURE = "${evil}", "${evilClosure}"
      FIXTURES = "${fixtures}"
      LZBT = "${lzbt}"
    '' + lib.optionalString (systems != { }) "SYSTEMS = json.loads('${builtins.toJSON systems}')\n"
      + builtins.readFile ./volume-swap-target.py + builtins.readFile script;
  };
in
test // { only = names: import ./volume-swap.nix { inherit pkgs lanzaboote layout; only = names; }; }
