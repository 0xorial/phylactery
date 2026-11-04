"""Bounded command execution with failures as data.

Every external command the probe runs goes through `run`: a timeout on every
call, no exception escapes (a missing binary or a timeout is a `Cmd` with
`error` set), and the caller decides whether that is a section not read or a
probe error. Nothing is retried silently; the caller logs what it gives up on.
"""
from __future__ import annotations

import logging
import subprocess
from dataclasses import dataclass, field
from typing import Callable

log = logging.getLogger("phylactery.status.run")

DEFAULT_TIMEOUT_S = 30


@dataclass
class Cmd:
    argv: list[str]
    returncode: int | None = None
    stdout: str = ""
    stderr: str = ""
    error: str | None = None  # timeout, missing binary, OS error; None when the process ran
    extra: dict = field(default_factory=dict)

    @property
    def ok(self) -> bool:
        return self.error is None and self.returncode == 0

    def describe(self) -> str:
        """One line naming the command and why it failed, for logs and the document."""
        name = " ".join(self.argv)
        if self.error:
            return f"{name}: {self.error}"
        tail = self.stderr.strip().splitlines()[-1] if self.stderr.strip() else ""
        return f"{name}: exit {self.returncode}" + (f": {tail}" if tail else "")


Runner = Callable[..., Cmd]


def run(argv: list[str], timeout: float = DEFAULT_TIMEOUT_S, stdin: str | None = None, env: dict | None = None) -> Cmd:
    cmd = Cmd(argv=list(argv))
    try:
        p = subprocess.run(argv, capture_output=True, text=True, timeout=timeout, input=stdin, env=env, check=False)
        cmd.returncode, cmd.stdout, cmd.stderr = p.returncode, p.stdout, p.stderr
    except subprocess.TimeoutExpired as e:
        cmd.error = f"timed out after {timeout:g} s"
        cmd.stdout = (e.stdout or b"").decode(errors="replace") if isinstance(e.stdout, bytes) else (e.stdout or "")
        cmd.stderr = (e.stderr or b"").decode(errors="replace") if isinstance(e.stderr, bytes) else (e.stderr or "")
        log.warning("%s", cmd.describe())
    except FileNotFoundError:
        cmd.error = "command not found"
        log.warning("%s", cmd.describe())
    except OSError as e:
        cmd.error = f"{type(e).__name__}: {e}"
        log.warning("%s", cmd.describe())
    return cmd


def fake_runner(table: dict[str, Cmd | str | tuple]) -> Runner:
    """For tests: map a command line (joined argv, or its first N words) to a
    result. A str is stdout with exit 0; a tuple is (returncode, stdout, stderr).
    An argv with no entry comes back as 'command not found', like a missing
    binary would, so a test never passes on a command it forgot to describe."""
    def _run(argv: list[str], timeout: float = DEFAULT_TIMEOUT_S, stdin: str | None = None, env: dict | None = None) -> Cmd:
        line = " ".join(argv)
        hit = None
        for key in sorted(table, key=len, reverse=True):
            if line == key or line.startswith(key + " "):
                hit = table[key]
                break
        if hit is None:
            return Cmd(argv=list(argv), error=f"command not found (fake runner has no entry for {line!r})")
        if isinstance(hit, Cmd):
            return hit
        if isinstance(hit, str):
            return Cmd(argv=list(argv), returncode=0, stdout=hit)
        rc, out, err = hit
        return Cmd(argv=list(argv), returncode=rc, stdout=out, stderr=err)
    return _run
