# The status document on an installed host (ticket #11, decisions/2026-11-03-*).
#
# Three things: /etc/phylactery/probe.json, which tells the probe what this host
# is and what to look at, derived from the host's own options so nothing is
# guessed; the phylactery-status timer that writes /run/phylactery/status.json
# every `interval`; and the `phylactery` command that renders that document as
# text (the same renderer the stick's console uses). Every UI reads the
# document and nothing else. The ISO (bootstrap/iso.nix) uses the same package
# for its operator console and serves the Svelte page; this module serves no
# page yet: whether the installed box's page is readable on the LAN without
# login is still Timur's call (decisions/2026-11-03-status-document-json-schema.md).
{ config, lib, pkgs, ... }:

let
  cfg = config.phylactery.status;
  statusPkg = pkgs.callPackage ../status/package.nix { };
  sanoid = config.services.sanoid;
  syncoid = config.services.syncoid;
  intervals = [ "hourly" "daily" "weekly" "monthly" ];
  n = v: if v == null then 0 else v;
  # The shortest interval sanoid takes for a dataset: what "expected_every" means.
  everyOf = d: if n (d.hourly or null) > 0 then "hourly" else if n (d.daily or null) > 0 then "daily"
               else if n (d.weekly or null) > 0 then "weekly" else "monthly";
  snapshotDatasets = lib.filterAttrs (_: d: (d.autosnap or null) == true) sanoid.datasets;
  receivedDatasets = lib.filterAttrs (_: d: (d.autosnap or null) != true && (d.autoprune or null) == true) sanoid.datasets;
  sends = syncoid.enable && syncoid.commands != { };
  role = if cfg.role != null then cfg.role else config.networking.hostName;
  probeConfig = {
    inherit role;
    devices = config.tpm-unlock.devices;
    unlock_order = config.tpm-unlock.order;
    first_boot_key_file = config.tpm-unlock.firstBootKeyFile;
    secure_boot_cert = config.boot.lanzaboote.publicKeyFile;
    pools = lib.attrNames (config.disko.devices.zpool or { });
    snapshots = lib.mapAttrsToList (name: d: { dataset = name; expected_every = everyOf d; }) snapshotDatasets;
    replication =
      if sends then {
        role = "sender";
        jobs = lib.mapAttrsToList (name: c: {
          dataset = name;
          target = c.target;
          unit = "syncoid-${lib.replaceStrings [ "/" ] [ "-" ] name}.service";
          expected_every = syncoid.interval;
        }) syncoid.commands;
      } else if receivedDatasets != { } then {
        role = "receiver";
        received = lib.mapAttrsToList (name: _: { dataset = name; from = cfg.receivedFrom; expected_every = cfg.receivedEvery; }) receivedDatasets;
      } else { role = "none"; };
    generation = { label = config.system.nixos.label; commit = config.system.configurationRevision; };
  };
in
{
  options.phylactery.status = {
    enable = lib.mkOption { type = lib.types.bool; default = true; description = "Write /run/phylactery/status.json on a timer and install the `phylactery` command."; };
    role = lib.mkOption { type = lib.types.nullOr (lib.types.enum [ "terra" "luna" ]); default = null;
      description = "The host's role as the document names it. Default: the hostname, which must then be terra or luna."; };
    interval = lib.mkOption { type = lib.types.str; default = "1min"; description = "How often the probe runs (systemd OnUnitActiveSec). The page calls a document older than three intervals stale."; };
    receivedFrom = lib.mkOption { type = lib.types.str; default = "terra"; description = "On a receiver: the sending host's name, shown as \"from\"."; };
    receivedEvery = lib.mkOption { type = lib.types.enum intervals; default = "daily"; description = "On a receiver: how often a new snapshot is expected to arrive."; };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      { assertion = lib.elem role [ "terra" "luna" ];
        message = "phylactery.status: hostname ${config.networking.hostName} is neither terra nor luna; set phylactery.status.role."; }
      { assertion = !sends || lib.elem syncoid.interval intervals;
        message = "phylactery.status: services.syncoid.interval is ${syncoid.interval}; the status document knows ${lib.concatStringsSep ", " intervals}."; }
    ];

    environment.etc."phylactery/probe.json".text = builtins.toJSON probeConfig;
    environment.systemPackages = [ statusPkg ];

    # Oneshot from the timer. Starts after the enrollment units so the first
    # document of a boot already carries their result; needs ZFS imported for
    # the pools section; stops nothing and holds nothing (the document is a
    # file). Two instances cannot run at once: systemd serialises a service.
    systemd.services.phylactery-status = {
      description = "Phylactery: write the status document /run/phylactery/status.json";
      after = [ "tpm-unlock-status.service" "secureboot-enroll.service" "tpm-auto-enroll.service" "zfs.target" ];
      path = with pkgs; [ zfs cryptsetup openssl systemd iproute2 util-linux coreutils (import ./volume-check.nix { inherit pkgs; }).list ];
      environment.ESP = dirOf config.tpm-unlock.firstBootKeyFile;
      serviceConfig = {
        Type = "oneshot";
        ExecStart = "${statusPkg}/bin/phylactery-status";
        RuntimeDirectory = "phylactery";
        RuntimeDirectoryPreserve = true;   # the document outlives the oneshot
        RuntimeDirectoryMode = "0755";
        TimeoutStartSec = "5min";          # every command inside is bounded too (status/phylactery_status/run.py)
      };
    };
    systemd.timers.phylactery-status = {
      wantedBy = [ "timers.target" ];
      timerConfig = { OnBootSec = "30s"; OnUnitActiveSec = cfg.interval; AccuracySec = "10s"; };
    };
  };
}
