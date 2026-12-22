"""Probe configuration: what this host is and what the probe should look at.

Written by the NixOS module (modules/status.nix) to /etc/phylactery/probe.json
from the host's own options, so the probe never guesses which volumes, pools,
datasets or replication jobs a host has. On the stick the same file is read
from the opened sys volume of the installed system.

Config fails at startup: a missing or wrong key is reported by name and the
probe exits (installed) or the console shows the error (stick).
"""
from __future__ import annotations

import json
from dataclasses import dataclass, field
from pathlib import Path

DEFAULT_PATH = Path("/etc/phylactery/probe.json")

INTERVALS_S = {"hourly": 3600, "daily": 86400, "weekly": 7 * 86400, "monthly": 30 * 86400}


class ConfigError(Exception):
    pass


@dataclass
class SnapshotSpec:
    dataset: str
    expected_every: str
    interval_s: int


@dataclass
class ReplicationJob:
    dataset: str
    target: str
    unit: str
    expected_every: str
    interval_s: int


@dataclass
class ReceivedSpec:
    dataset: str
    source: str  # the sending host's name, shown as "from"
    expected_every: str
    interval_s: int


@dataclass
class ProbeConfig:
    role: str                       # terra | luna
    devices: dict[str, str]         # mapper name -> device path (tpm-unlock.devices)
    first_boot_key_file: str
    unlock_order: list[str]         # the names in devices as the initrd opens them (tpm-unlock.order)
    pools: list[str]
    snapshots: list[SnapshotSpec]
    replication_role: str           # sender | receiver | none
    jobs: list[ReplicationJob] = field(default_factory=list)
    received: list[ReceivedSpec] = field(default_factory=list)
    secure_boot_cert: str | None = None   # what lanzaboote's signatures are checked with
    generation_label: str | None = None
    generation_commit: str | None = None

    @staticmethod
    def from_dict(d: dict, where: str = "probe.json") -> "ProbeConfig":
        def need(obj: dict, key: str, typ, ctx: str):
            if key not in obj:
                raise ConfigError(f"{where}: missing key {ctx}{key}")
            if not isinstance(obj[key], typ):
                raise ConfigError(f"{where}: {ctx}{key} must be {typ.__name__ if isinstance(typ, type) else typ}, got {type(obj[key]).__name__}")
            return obj[key]

        role = need(d, "role", str, "")
        if role not in ("terra", "luna"):
            raise ConfigError(f"{where}: role must be terra or luna, got {role!r}")
        devices = need(d, "devices", dict, "")
        for k, v in devices.items():
            if not isinstance(v, str):
                raise ConfigError(f"{where}: devices.{k} must be a device path string")
        key_file = need(d, "first_boot_key_file", str, "")
        # Missing in the file of an older install, which only the stick reads; it compares nothing.
        order = need(d, "unlock_order", list, "") if "unlock_order" in d else sorted(devices)
        if sorted(order) != sorted(devices):
            raise ConfigError(f"{where}: unlock_order must name every volume of devices once, got {order!r}")
        pools = need(d, "pools", list, "")
        snaps = []
        for i, s in enumerate(need(d, "snapshots", list, "")):
            every = need(s, "expected_every", str, f"snapshots[{i}].")
            snaps.append(SnapshotSpec(need(s, "dataset", str, f"snapshots[{i}]."), every, _interval(every, where, f"snapshots[{i}]")))
        rep = need(d, "replication", dict, "")
        rrole = need(rep, "role", str, "replication.")
        if rrole not in ("sender", "receiver", "none"):
            raise ConfigError(f"{where}: replication.role must be sender, receiver or none, got {rrole!r}")
        jobs = []
        for i, j in enumerate(rep.get("jobs", [])):
            every = need(j, "expected_every", str, f"replication.jobs[{i}].")
            jobs.append(ReplicationJob(need(j, "dataset", str, f"replication.jobs[{i}]."), need(j, "target", str, f"replication.jobs[{i}]."),
                                       need(j, "unit", str, f"replication.jobs[{i}]."), every, _interval(every, where, f"replication.jobs[{i}]")))
        received = []
        for i, r in enumerate(rep.get("received", [])):
            every = need(r, "expected_every", str, f"replication.received[{i}].")
            received.append(ReceivedSpec(need(r, "dataset", str, f"replication.received[{i}]."), need(r, "from", str, f"replication.received[{i}]."),
                                         every, _interval(every, where, f"replication.received[{i}]")))
        # Missing in the file of an older install, which only the stick reads.
        cert = need(d, "secure_boot_cert", str, "") if "secure_boot_cert" in d else None
        gen = d.get("generation") or {}
        return ProbeConfig(role=role, devices=devices, first_boot_key_file=key_file, unlock_order=order, pools=pools, snapshots=snaps,
                           replication_role=rrole, jobs=jobs, received=received, secure_boot_cert=cert,
                           generation_label=gen.get("label"), generation_commit=gen.get("commit"))


def _interval(every: str, where: str, ctx: str) -> int:
    if every not in INTERVALS_S:
        raise ConfigError(f"{where}: {ctx}.expected_every must be one of {sorted(INTERVALS_S)}, got {every!r}")
    return INTERVALS_S[every]


def load(path: Path | str = DEFAULT_PATH) -> ProbeConfig:
    path = Path(path)
    try:
        text = path.read_text()
    except FileNotFoundError:
        raise ConfigError(f"{path}: not found (the NixOS module modules/status.nix writes it)") from None
    except OSError as e:
        raise ConfigError(f"{path}: {e}") from e
    try:
        data = json.loads(text)
    except json.JSONDecodeError as e:
        raise ConfigError(f"{path}: not JSON: {e}") from e
    if not isinstance(data, dict):
        raise ConfigError(f"{path}: top level must be an object")
    return ProbeConfig.from_dict(data, where=str(path))
