"""Assemble the status document for an installed system or for the stick.

The installed probe runs from a systemd timer (modules/status.nix) and writes
/run/phylactery/status.json. The stick's console calls `stick_document` after
every scan, unlock or operation and publishes the same way. Each section is
read on its own; a failure becomes that section's `read.error` and a probe
error, and the other sections are still read.
"""
from __future__ import annotations

import logging
from dataclasses import dataclass, field
from datetime import datetime, timezone
from pathlib import Path

from . import run as run_mod
from .config import ProbeConfig
from .document import SCHEMA_VERSION, now_iso, to_iso
from .run import Runner
from .system import generation, hostname, primary_ip, read_replication, read_system, uptime_s
from .systemd import LiveJournal, OfflineJournal
from .unlock import read_unlock
from .zfs import read_pools, read_snapshots

log = logging.getLogger("phylactery.status.probe")


def _probe_state(errors: list[dict], sections: list[dict]) -> str:
    if not errors:
        return "ok"
    if all(not s.get("read", {}).get("ok", False) for s in sections):
        return "failed"
    return "partial"


def installed_document(cfg: ProbeConfig, runner: Runner = run_mod.run, root: Path = Path("/")) -> dict:
    now = datetime.now(timezone.utc)
    journal = LiveJournal(runner)
    errors: list[dict] = []
    unlock, e = read_unlock(cfg, runner, journal, efivars=root / "sys/firmware/efi/efivars",
                            key_file=root / cfg.first_boot_key_file.lstrip("/"), profile_root=root, record_root=root)
    errors += e
    pools, e = read_pools(cfg, runner); errors += e
    snapshots, e = read_snapshots(cfg, runner, now); errors += e
    replication, e = read_replication(cfg, runner, journal, now, source="journal"); errors += e
    system, e = read_system(journal, root); errors += e
    sections = [unlock, pools, snapshots, replication, system]
    return {
        "schema_version": SCHEMA_VERSION,
        "generated_at": to_iso(now),
        "env": {"kind": "installed"},
        "host": {"name": hostname(root), "role": cfg.role, "ip": primary_ip(runner), "uptime_s": uptime_s(root),
                 "generation": generation(cfg, root, booted=True)},
        "probe": {"state": _probe_state(errors, sections), "errors": errors},
        "unlock": unlock, "pools": pools, "snapshots": snapshots, "replication": replication, "system": system,
    }


@dataclass
class StickState:
    """What the console knows about the machine it runs on; the env section."""
    ip: str | None
    volumes: str                                  # enum_volumes
    host_guess: str | None
    install_found: bool
    disks: list[dict]
    volumes_found: list[dict]
    passphrase_attempts: int = 0
    passphrase_error: str | None = None
    opened_at: datetime | None = None
    sys_mount: Path | None = None                 # the installed system's root, mounted read-only
    esp_mounted: bool = False                     # its ESP, read-only at <sys_mount>/boot
    cfg: ProbeConfig | None = None                # from <sys_mount>/etc/phylactery/probe.json
    config_error: str | None = None
    verify_backups: dict | None = None
    extra_errors: list[dict] = field(default_factory=list)

    def env(self) -> dict:
        return {"kind": "stick", "ip": self.ip, "volumes": self.volumes, "host_guess": self.host_guess,
                "install_found": self.install_found, "passphrase_attempts": self.passphrase_attempts,
                "passphrase_error": self.passphrase_error, "disks": self.disks, "volumes_found": self.volumes_found,
                "opened_at": to_iso(self.opened_at)}


def stick_document(state: StickState, runner: Runner = run_mod.run) -> dict:
    now = datetime.now(timezone.utc)
    errors: list[dict] = list(state.extra_errors)
    not_read = lambda why: {"ok": False, "error": why}  # noqa: E731
    host = {"name": None, "role": state.host_guess, "ip": None, "uptime_s": None, "generation": None}
    if state.volumes != "opened_readonly" or state.sys_mount is None or state.cfg is None:
        why = {"none_found": "no Phylactery volumes on these disks", "locked": "volumes locked",
               "passphrase_refused": "volumes locked (passphrase refused)",
               "open_failed": "volumes opened but a pool did not import"}.get(state.volumes, "volumes not opened")
        if state.volumes == "opened_readonly" and state.cfg is None:
            why = state.config_error or "no probe.json on the opened sys volume"
            errors.append({"section": "config", "operation": "read /etc/phylactery/probe.json from the sys volume", "message": why})
        doc = {
            "schema_version": SCHEMA_VERSION, "generated_at": to_iso(now), "env": state.env(), "host": host,
            "probe": {"state": "partial" if errors else "ok", "errors": errors},
            "unlock": {"read": not_read(why)}, "pools": {"read": not_read(why), "items": []},
            "snapshots": {"read": not_read(why), "items": []},
            "replication": {"read": not_read(why), "role": "none", "jobs": [], "received": []},
            "system": {"read": not_read(why)},
        }
        if state.verify_backups:
            doc["verify_backups"] = state.verify_backups
        return doc
    cfg, root = state.cfg, state.sys_mount
    journal = OfflineJournal(runner, str(root / "var/log/journal"))
    # The key lives on the ESP; without that mount its absence under <root>/boot says nothing.
    key_file = root / cfg.first_boot_key_file.lstrip("/") if state.esp_mounted else None
    unlock, e = read_unlock(cfg, runner, journal, efivars=None, key_file=key_file, profile_root=None, record_root=root); errors += e
    pools, e = read_pools(cfg, runner); errors += e
    snapshots, e = read_snapshots(cfg, runner, now); errors += e
    replication, e = read_replication(cfg, runner, journal, now, source="installed_journal"); errors += e
    system, e = read_system(journal, root); errors += e
    sections = [unlock, pools, snapshots, replication, system]
    host = {"name": hostname(root), "role": cfg.role, "ip": None, "uptime_s": None, "generation": generation(cfg, root, booted=False)}
    doc = {
        "schema_version": SCHEMA_VERSION, "generated_at": to_iso(now), "env": state.env(), "host": host,
        "probe": {"state": _probe_state(errors, sections), "errors": errors},
        "unlock": unlock, "pools": pools, "snapshots": snapshots, "replication": replication, "system": system,
    }
    if state.verify_backups:
        doc["verify_backups"] = state.verify_backups
    return doc
