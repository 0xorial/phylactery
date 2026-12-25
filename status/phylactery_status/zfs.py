"""The `pools`, `snapshots` and `replication.received` sections, from zpool/zfs.

`zpool status -j` (OpenZFS >= 2.3) gives the vdev tree, per-vdev error counts
and the scan state as JSON; `zpool list -Hp` the sizes; `zfs list -Hp -t
snapshot` the snapshots. Anything that fails is a section (or item) not read,
with the command and its error, never a guess.
"""
from __future__ import annotations

import json
import logging
from datetime import datetime, timezone

from .config import ProbeConfig, ReceivedSpec, SnapshotSpec
from .document import to_iso
from .run import Runner

log = logging.getLogger("phylactery.status.zfs")

POOL_STATES = {"ONLINE", "DEGRADED", "FAULTED", "SUSPENDED", "UNAVAIL"}
VDEV_STATES = {"ONLINE", "DEGRADED", "FAULTED", "OFFLINE", "UNAVAIL", "REMOVED"}


def _int(v, default: int = 0) -> int:
    try:
        return int(v)
    except (TypeError, ValueError):
        return default


def _flatten_vdevs(node: dict, out: list[dict], depth: int) -> None:
    """Walk the vdev tree below the root vdev; depth 0 = the pool's top-level vdevs."""
    for name, v in (node.get("vdevs") or {}).items():
        kind_raw = str(v.get("vdev_type", "")).lower()
        kind = "disk" if kind_raw in ("disk", "file") else "mirror" if kind_raw == "mirror" else "raidz" if kind_raw.startswith("raidz") or kind_raw == "draid" else "other"
        state = str(v.get("state", "")).upper()
        out.append({
            "name": v.get("name", name), "kind": kind,
            "state": state if state in VDEV_STATES else "UNAVAIL",
            "read_err": _int(v.get("read_errors")), "write_err": _int(v.get("write_errors")), "cksum_err": _int(v.get("checksum_errors")),
        })
        _flatten_vdevs(v, out, depth + 1)


def _scrub(scan: dict | None) -> dict:
    none = {"state": "never", "completed_at": None, "errors": None, "progress_pct": None}
    if not scan or str(scan.get("function", "")).upper() != "SCRUB":
        return none
    state = str(scan.get("state", "")).upper()
    errors = _int(scan.get("errors"), 0)
    if state == "FINISHED":
        end = scan.get("end_time")
        completed = datetime.fromtimestamp(_int(end), tz=timezone.utc) if end and _int(end) else None
        return {"state": "completed", "completed_at": to_iso(completed), "errors": errors, "progress_pct": None}
    if state == "SCANNING":
        pct = None
        total, issued = _int(scan.get("to_examine"), 0), _int(scan.get("issued") or scan.get("examined"), 0)
        if total > 0:
            pct = max(0, min(100, round(100 * issued / total)))
        return {"state": "in_progress", "completed_at": None, "errors": errors, "progress_pct": pct}
    if state == "CANCELED":
        return {"state": "canceled", "completed_at": None, "errors": errors, "progress_pct": None}
    log.warning("zpool scan state %r not understood; reporting never", state)
    return none


def read_pools(cfg: ProbeConfig, runner: Runner) -> tuple[dict, list[dict]]:
    errors: list[dict] = []
    st = runner(["zpool", "status", "-j", "--json-int"], timeout=60)
    if not st.ok:
        return {"read": {"ok": False, "error": st.describe()}, "items": []}, [
            {"section": "pools", "operation": " ".join(st.argv), "message": st.describe()}]
    try:
        status = json.loads(st.stdout).get("pools") or {}
    except json.JSONDecodeError as e:
        msg = f"zpool status -j: output not JSON: {e}"
        return {"read": {"ok": False, "error": msg}, "items": []}, [{"section": "pools", "operation": "zpool status -j", "message": msg}]
    sizes: dict[str, tuple[int | None, int | None]] = {}
    ls = runner(["zpool", "list", "-Hp", "-o", "name,size,alloc"], timeout=30)
    if ls.ok:
        for line in ls.stdout.splitlines():
            parts = line.split("\t")
            if len(parts) >= 3:
                sizes[parts[0]] = (_int(parts[1], None), _int(parts[2], None))
    else:
        errors.append({"section": "pools", "operation": " ".join(ls.argv), "message": ls.describe()})
    items = []
    for name in cfg.pools or sorted(status):
        p = status.get(name)
        if p is None:
            items.append({"name": name, "state": "not_imported", "used_b": None, "size_b": None, "vdevs": [],
                          "scrub": {"state": "never", "completed_at": None, "errors": None, "progress_pct": None}})
            continue
        vdevs: list[dict] = []
        root = (p.get("vdevs") or {}).get(name) or {}
        _flatten_vdevs(root, vdevs, 0)
        state = str(p.get("state", "")).upper()
        size_b, used_b = sizes.get(name, (None, None))
        items.append({"name": name, "state": state if state in POOL_STATES else "UNAVAIL", "used_b": used_b, "size_b": size_b,
                      "vdevs": vdevs, "scrub": _scrub(p.get("scan_stats"))})
    return {"read": {"ok": True}, "items": items}, errors


def _snapshots_of(dataset: str, runner: Runner, recursive: bool) -> tuple[list[tuple[str, datetime]], str | None]:
    argv = ["zfs", "list", "-Hp", "-t", "snapshot", "-o", "name,creation", "-S", "creation"] + (["-r"] if recursive else ["-d", "1"]) + [dataset]
    c = runner(argv, timeout=120)
    if not c.ok:
        return [], c.describe()
    snaps = []
    for line in c.stdout.splitlines():
        parts = line.split("\t")
        if len(parts) >= 2 and _int(parts[1], 0):
            snaps.append((parts[0], datetime.fromtimestamp(_int(parts[1]), tz=timezone.utc)))
    return snaps, None


# A received snapshot has the date of another machine's clock, and one can be made while the
# probe runs. So much later than `now` is no clock that is wrong.
CLOCK_SKEW_S = 60


def age_of(latest: datetime | None, interval_s: int, now: datetime) -> str:
    if latest is None:
        return "never"
    age_s = (now - latest).total_seconds()
    if age_s < -CLOCK_SKEW_S:
        return "ahead"
    return "within" if age_s <= 2 * interval_s else "over"


def read_snapshots(cfg: ProbeConfig, runner: Runner, now: datetime) -> tuple[dict, list[dict]]:
    errors: list[dict] = []
    items = []
    for spec in cfg.snapshots:
        snaps, err = _snapshots_of(spec.dataset, runner, recursive=False)
        if err:
            errors.append({"section": "snapshots", "operation": f"zfs list -t snapshot {spec.dataset}", "message": err})
            items.append({"dataset": spec.dataset, "expected_every": spec.expected_every, "latest_at": None, "age": "not_read", "count": 0})
            continue
        latest = snaps[0][1] if snaps else None
        items.append({"dataset": spec.dataset, "expected_every": spec.expected_every, "latest_at": to_iso(latest),
                      "age": age_of(latest, spec.interval_s, now), "count": len(snaps)})
    return {"read": {"ok": True}, "items": items}, errors


def read_received(specs: list[ReceivedSpec], runner: Runner, now: datetime) -> tuple[list[dict], list[dict]]:
    errors: list[dict] = []
    items = []
    for spec in specs:
        snaps, err = _snapshots_of(spec.dataset, runner, recursive=True)
        if err:
            errors.append({"section": "replication", "operation": f"zfs list -t snapshot -r {spec.dataset}", "message": err})
            items.append({"dataset": spec.dataset, "from": spec.source, "expected_every": spec.expected_every, "latest_at": None, "age": "not_read", "count": 0})
            continue
        latest = snaps[0][1] if snaps else None
        items.append({"dataset": spec.dataset, "from": spec.source, "expected_every": spec.expected_every, "latest_at": to_iso(latest),
                      "age": age_of(latest, spec.interval_s, now), "count": len(snaps)})
    return items, errors
