"""Unit results and journal lines, from this boot or from another system's journal.

Two sources, one shape:
- `LiveJournal`: systemctl and journalctl of the running system (the installed
  box, this boot).
- `OfflineJournal`: `journalctl -D <dir>` over the installed system's journal on
  its sys volume opened read-only by the stick; results come from systemd's own
  job-finished records (JOB_RESULT), scoped to that system's last boot.
"""
from __future__ import annotations

import json
import logging
from dataclasses import dataclass
from datetime import datetime, timezone

from .run import Cmd, Runner

log = logging.getLogger("phylactery.status.systemd")


@dataclass
class UnitResult:
    result: str                  # enum_unit_result: success | failed | skipped | not_run
    last_line: str | None
    finished_at: datetime | None
    error: str | None = None     # when the source itself could not be read


def _classify(result: str, exited: bool, last_line: str | None) -> str:
    if not exited:
        return "not_run"
    if result != "success":
        return "failed"
    if last_line and "skip" in last_line.lower():
        return "skipped"
    return "success"


def _parse_systemd_ts(s: str) -> datetime | None:
    # "Mon 2026-11-03 00:00:41 UTC" or "" when never
    s = s.strip()
    if not s or s == "n/a":
        return None
    parts = s.split()
    try:
        dt = datetime.strptime(" ".join(parts[1:3]), "%Y-%m-%d %H:%M:%S")
    except (ValueError, IndexError):
        return None
    tz = parts[3] if len(parts) > 3 else "UTC"
    if tz != "UTC":
        # the hosts run UTC (modules/common.nix); a different zone is reported, not guessed
        log.warning("systemd timestamp %r is not UTC; treating as UTC", s)
    return dt.replace(tzinfo=timezone.utc)


class LiveJournal:
    def __init__(self, runner: Runner):
        self.run = runner

    def unit(self, name: str) -> UnitResult:
        show = self.run(["systemctl", "show", "-p", "Result,ActiveState,ExecMainExitTimestamp,ExecMainStartTimestamp", name])
        if not show.ok:
            return UnitResult("not_run", None, None, error=show.describe())
        props = dict(line.split("=", 1) for line in show.stdout.splitlines() if "=" in line)
        last = self.last_line(name)
        exited_at = _parse_systemd_ts(props.get("ExecMainExitTimestamp", ""))
        started = bool(props.get("ExecMainStartTimestamp", "").strip())
        exited = exited_at is not None or (props.get("ActiveState") == "active" and started)
        return UnitResult(_classify(props.get("Result", ""), exited, last), last, exited_at)

    def last_line(self, name: str, n: int = 1) -> str | None:
        # _SYSTEMD_UNIT, not -u: -u also returns systemd's own lines about the
        # unit ("Failed with result 'exit-code'."), which would hide the cause.
        j = self.run(["journalctl", "-b", f"_SYSTEMD_UNIT={name}", "-n", str(n), "-o", "cat", "--no-pager"])
        if not j.ok:
            log.warning("journal of %s not read: %s", name, j.describe())
            return None
        text = j.stdout.strip()
        return text if text else None

    def tail(self, name: str, n: int = 3) -> str | None:
        """Last lines across boots: a failed syncoid run may predate this boot."""
        j = self.run(["journalctl", f"_SYSTEMD_UNIT={name}", "-n", str(n), "-o", "cat", "--no-pager"])
        if not j.ok:
            log.warning("journal tail of %s not read: %s", name, j.describe())
            return None
        return j.stdout.strip() or None

    def failed_units(self) -> tuple[list[str], str | None]:
        c = self.run(["systemctl", "list-units", "--state=failed", "--plain", "--no-legend", "--no-pager"])
        if not c.ok:
            return [], c.describe()
        return [line.split()[0] for line in c.stdout.splitlines() if line.strip()], None


class OfflineJournal:
    """Another system's journal directory, read with journalctl -D."""

    def __init__(self, runner: Runner, journal_dir: str):
        self.run = runner
        self.dir = journal_dir
        self._boot: str | None | bool = False  # False = not looked up yet

    def _last_boot(self) -> str | None:
        if self._boot is not False:
            return self._boot
        c = self.run(["journalctl", "-D", self.dir, "--list-boots", "-o", "json", "--no-pager"])
        self._boot = None
        if c.ok:
            try:
                boots = json.loads(c.stdout)
                if boots:
                    self._boot = boots[-1]["boot_id"]
            except (json.JSONDecodeError, KeyError, TypeError) as e:
                log.warning("journal %s: --list-boots output not understood: %s", self.dir, e)
        else:
            log.warning("journal %s: boots not listed: %s", self.dir, c.describe())
        return self._boot

    def _scope(self) -> list[str]:
        boot = self._last_boot()
        return ["-b", boot] if boot else []

    def unit(self, name: str) -> UnitResult:
        c = self.run(["journalctl", "-D", self.dir, *self._scope(), "-o", "json", "--no-pager", f"UNIT={name}", "_PID=1"])
        if not c.ok:
            return UnitResult("not_run", None, None, error=c.describe())
        job_result, finished = None, None
        for line in c.stdout.splitlines():
            try:
                e = json.loads(line)
            except json.JSONDecodeError:
                continue
            if e.get("JOB_RESULT"):
                job_result = e["JOB_RESULT"]
                try:
                    finished = datetime.fromtimestamp(int(e["__REALTIME_TIMESTAMP"]) / 1e6, tz=timezone.utc)
                except (KeyError, ValueError, TypeError):
                    finished = None
        last = self.last_line(name)
        if job_result is None:
            return UnitResult("not_run", last, None)
        return UnitResult(_classify("success" if job_result == "done" else "failed", True, last), last, finished)

    def last_line(self, name: str, n: int = 1) -> str | None:
        c = self.run(["journalctl", "-D", self.dir, *self._scope(), f"_SYSTEMD_UNIT={name}", "-n", str(n), "-o", "cat", "--no-pager"])
        if not c.ok:
            log.warning("journal %s, unit %s not read: %s", self.dir, name, c.describe())
            return None
        return c.stdout.strip() or None

    def tail(self, name: str, n: int = 3) -> str | None:
        c = self.run(["journalctl", "-D", self.dir, f"_SYSTEMD_UNIT={name}", "-n", str(n), "-o", "cat", "--no-pager"])
        if not c.ok:
            log.warning("journal %s, tail of %s not read: %s", self.dir, name, c.describe())
            return None
        return c.stdout.strip() or None

    def failed_units(self) -> tuple[list[str], str | None]:
        """Units whose last job in the installed system's last boot failed."""
        c = self.run(["journalctl", "-D", self.dir, *self._scope(), "-o", "json", "--no-pager", "_PID=1", "JOB_RESULT=failed"])
        if not c.ok:
            return [], c.describe()
        units: list[str] = []
        for line in c.stdout.splitlines():
            try:
                u = json.loads(line).get("UNIT")
            except json.JSONDecodeError:
                continue
            if u and u not in units:
                units.append(u)
        return units, None
