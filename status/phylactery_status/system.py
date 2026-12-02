"""The `host`, `system` and `replication` (sender) sections."""
from __future__ import annotations

import errno
import json
import logging
import os
from datetime import datetime, timezone
from pathlib import Path, PurePosixPath

from .config import ProbeConfig
from .document import to_iso
from .run import Runner
from .systemd import LiveJournal, OfflineJournal
from .zfs import age_of, read_received

log = logging.getLogger("phylactery.status.system")


def in_root(root: Path, path: str, max_links: int = 40) -> Path:
    """`path` as the system mounted at `root` sees it: every symlink on the way,
    absolute ones included, resolves inside `root`. NixOS's /etc files are
    absolute links (/etc/x -> /etc/static/x -> /nix/store/...), which from the
    stick would otherwise point into the stick's own root."""
    todo = [p for p in PurePosixPath(path).parts if p != "/"]
    done: list[str] = []
    links = 0
    while todo:
        part = todo.pop(0)
        if part in ("", "."):
            continue
        if part == "..":
            if done:
                done.pop()
            continue
        here = root.joinpath(*done, part)
        if here.is_symlink():
            links += 1
            if links > max_links:
                raise OSError(errno.ELOOP, f"more than {max_links} symlinks resolving {path} under {root}", str(here))
            target = os.readlink(here)
            if target.startswith("/"):
                done = []
            todo = [p for p in PurePosixPath(target).parts if p != "/"] + todo
        else:
            done.append(part)
    return root.joinpath(*done)


def used_pct(path: Path) -> int | None:
    try:
        st = os.statvfs(path)
    except OSError as e:
        log.warning("%s: statvfs failed: %s", path, e)
        return None
    total = st.f_blocks * st.f_frsize
    if total == 0:
        return None
    free = st.f_bavail * st.f_frsize
    return max(0, min(100, round(100 * (total - free) / total)))


def uptime_s(root: Path = Path("/")) -> int | None:
    try:
        return int(float((root / "proc/uptime").read_text().split()[0]))
    except (OSError, ValueError, IndexError):
        return None


def hostname(root: Path = Path("/")) -> str | None:
    for rel in ("proc/sys/kernel/hostname", "etc/hostname"):
        try:
            p = in_root(root, rel)
            name = p.read_text().strip()
            if name:
                return name
        except FileNotFoundError:
            continue    # absent: the next source, or no name
        except OSError as e:
            log.warning("hostname not read from %s under %s: %s", rel, root, e)
    return None


def primary_ip(runner: Runner) -> str | None:
    c = runner(["ip", "-j", "-4", "route", "get", "1.1.1.1"], timeout=10)
    if not c.ok:
        return None
    try:
        routes = json.loads(c.stdout)
        return routes[0].get("prefsrc") if routes else None
    except (json.JSONDecodeError, IndexError, AttributeError):
        return None


def generation(cfg: ProbeConfig, root: Path, booted: bool) -> dict | None:
    """The generation the installed system runs (or, on the stick, the one its
    system profile points at). label/commit come from probe.json, written at
    build time; `built` is the system profile link's time, the moment that
    generation was created on this machine."""
    if cfg.generation_label is None:
        return None
    profile = root / "nix/var/nix/profiles/system"
    built = None
    try:
        target = os.readlink(profile)
        built = datetime.fromtimestamp(os.lstat(profile.parent / target).st_mtime, tz=timezone.utc)
    except OSError as e:
        log.warning("generation time not read from %s: %s", profile, e)
    profile_kind = None
    if booted:
        from .unlock import booted_profile
        profile_kind = booted_profile(root)
    return {"label": cfg.generation_label, "commit": cfg.generation_commit, "profile": profile_kind, "built": to_iso(built)}


def read_system(journal: LiveJournal | OfflineJournal, root: Path | None) -> tuple[dict, list[dict]]:
    """`root` None = filesystems not readable (stick without the volumes); the
    section is then not read rather than reporting the stick's own tmpfs."""
    failed, err = journal.failed_units()
    if err:
        return {"read": {"ok": False, "error": err}}, [{"section": "system", "operation": "list failed units", "message": err}]
    if root is None:
        return {"read": {"ok": True}, "failed_units": failed, "root_used_pct": None, "boot_used_pct": None}, []
    return {"read": {"ok": True}, "failed_units": failed, "root_used_pct": used_pct(root), "boot_used_pct": used_pct(root / "boot")}, []


def read_replication(cfg: ProbeConfig, runner: Runner, journal: LiveJournal | OfflineJournal, now: datetime, source: str) -> tuple[dict, list[dict]]:
    errors: list[dict] = []
    if cfg.replication_role == "none":
        return {"read": {"ok": True}, "role": "none", "jobs": [], "received": []}, errors
    if cfg.replication_role == "receiver":
        items, errs = read_received(cfg.received, runner, now)
        return {"read": {"ok": True}, "role": "receiver", "jobs": [], "received": items}, errs
    jobs = []
    for job in cfg.jobs:
        r = journal.unit(job.unit)
        if r.error:
            errors.append({"section": "replication", "operation": f"unit {job.unit}", "message": r.error})
            jobs.append({"dataset": job.dataset, "target": job.target, "expected_every": job.expected_every, "last_run_at": None,
                         "last_result": "not_read", "age": "not_read", "error_tail": None, "source": source})
            continue
        result = {"success": "success", "skipped": "success", "failed": "failed", "not_run": "never"}[r.result]
        tail = journal.tail(job.unit, 3) if result == "failed" else None
        jobs.append({"dataset": job.dataset, "target": job.target, "expected_every": job.expected_every,
                     "last_run_at": to_iso(r.finished_at), "last_result": result,
                     "age": age_of(r.finished_at, job.interval_s, now) if result != "never" else "never",
                     "error_tail": tail, "source": source})
    return {"read": {"ok": True}, "role": "sender", "jobs": jobs, "received": []}, errors
