"""Verify backups: restore a snapshot into a RAM pool and compare every file.

The source pool is imported read-only; the snapshot is sent with `zfs send`
into a pool whose single vdev is a file on /dev/shm, both are mounted, and
each regular file's SHA-256 is compared. This proves the restore path (send
stream, receive, mount) reproduces the data, not only that the blocks on disk
checksum (scrubs do that). Everything created here is destroyed at the end,
whatever happened; a cleanup failure is logged and carried in `error`.

One check at a time on a machine: the pool, its image file and the two mount
points have fixed names, and the operator console runs on three terminals. The
lock is held for the whole check; what is left of a check that was killed is
removed by the next one, under the lock, and reported.
"""
from __future__ import annotations

import fcntl
import hashlib
import logging
import os
import subprocess
import time
from datetime import datetime, timezone
from pathlib import Path
from typing import Callable

from .document import to_iso
from .run import Cmd, Runner

log = logging.getLogger("phylactery.verify")

RAM_POOL = "phylverify"
IMG = Path("/dev/shm/phylactery-verify.img")
MOUNT_ROOT = Path("/mnt/phylactery")
LOCK = Path("/run/lock/phylactery-verify.lock")
STDERR_CAP = 600             # characters of a failed command's stderr in `error`
MAX_CAP_B = 4 * 1024 ** 3
MIN_SEND_RATE_BPS = 20e6     # the bound on send|receive: 120 s + size at 20 MB/s


def ram_cap_b() -> int:
    try:
        for line in Path("/proc/meminfo").read_text().splitlines():
            if line.startswith("MemAvailable:"):
                return min(MAX_CAP_B, int(line.split()[1]) * 1024 // 2)
    except (OSError, ValueError, IndexError) as e:
        log.warning("MemAvailable not read: %s", e)
    return 512 * 1024 ** 2


def list_snapshots(runner: Runner) -> list[tuple[str, int, int]]:
    """(snapshot, creation epoch, referenced bytes), newest first, every pool."""
    c = runner(["zfs", "list", "-Hp", "-t", "snapshot", "-o", "name,creation,referenced", "-S", "creation"], timeout=300)
    if not c.ok:
        log.error("snapshots not listed: %s", c.describe())
        return []
    out = []
    for line in c.stdout.splitlines():
        p = line.split("\t")
        if len(p) >= 3:
            try:
                out.append((p[0], int(p[1]), int(p[2])))
            except ValueError:
                continue
    return out


def choose_snapshot(state, runner: Runner, ask: Callable[[str], str]) -> str | None:
    snaps = list_snapshots(runner)
    if not snaps:
        print("No snapshots in the imported pools.")
        ask("Enter to return.")
        return None
    latest: dict[str, tuple[str, int, int]] = {}
    for name, created, size in snaps:
        ds = name.split("@", 1)[0]
        latest.setdefault(ds, (name, created, size))   # newest first, so the first wins
    choices = sorted(latest.items())
    cap = ram_cap_b()
    print(f"Datasets with snapshots (latest shown; RAM pool up to {cap / 1e9:.1f} GB):")
    for i, (ds, (name, created, size)) in enumerate(choices, start=1):
        when = datetime.fromtimestamp(created, tz=timezone.utc).strftime("%Y-%m-%d %H:%M UTC")
        fits = "" if size <= cap else "  (larger than the RAM pool)"
        print(f"  {i}) {ds}: {name.split('@', 1)[1]} {when}, {size / 1e9:.2f} GB{fits}")
    pick = ask("Number to verify, 0 to go back: ").strip()
    if not pick.isdigit() or not 1 <= int(pick) <= len(choices):
        return None
    return choices[int(pick) - 1][1][0]


def _sha256(path: Path) -> str:
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1024 * 1024), b""):
            h.update(chunk)
    return h.hexdigest()


def _send_receive(snapshot: str, target: str, timeout_s: float) -> str | None:
    """zfs send | zfs receive with one bound; returns an error line or None."""
    send = subprocess.Popen(["zfs", "send", snapshot], stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    recv = subprocess.Popen(["zfs", "receive", "-u", target], stdin=send.stdout, stderr=subprocess.PIPE)
    send.stdout.close()
    try:
        recv_err = recv.communicate(timeout=timeout_s)[1]
        send_err = send.communicate(timeout=30)[1]
    except subprocess.TimeoutExpired:
        # The bound fired: both ends are killed on purpose, and that is the error.
        send.kill(); recv.kill()
        send.wait(); recv.wait()
        return f"zfs send {snapshot} | zfs receive {target}: timed out after {timeout_s:.0f} s"
    if send.returncode != 0 or recv.returncode != 0:
        return (f"zfs send exit {send.returncode}: {_one_line(send_err.decode(errors='replace'))}; "
                f"zfs receive exit {recv.returncode}: {_one_line(recv_err.decode(errors='replace'))}")
    return None


def _one_line(stderr: str) -> str:
    """The whole stderr: mount.zfs says the reason first and "See zfs(8) for more
    information." last, which is the one line that Cmd.describe() keeps."""
    text = " / ".join(ln.strip() for ln in stderr.splitlines() if ln.strip())
    if len(text) > STDERR_CAP:
        text = f"{text[:STDERR_CAP]} [{len(text) - STDERR_CAP} more characters]"
    return text or "no error output"


def _why(c: Cmd) -> str:
    if c.error:   # it did not run or did not end
        return c.describe()
    return f"{' '.join(c.argv)}: exit {c.returncode}: {_one_line(c.stderr)}"


class _Stop(Exception):
    """The step that ends the check; its text goes to `error`."""


def verify_snapshot(snapshot: str, runner: Runner, progress: Callable[[str], None] = lambda m: None, cap_b: int | None = None) -> dict:
    t0 = time.monotonic()
    cap = cap_b if cap_b is not None else ram_cap_b()
    result = {"result": "restore_failed", "snapshot": snapshot, "ram_pool_b": cap, "snapshot_b": None, "files": 0, "equal": 0,
              "differ": 0, "seconds": 0.0, "differing": [], "finished_at": None, "error": None}
    errors: list[str] = []
    try:
        size_c = runner(["zfs", "get", "-Hp", "-o", "value", "referenced", snapshot], timeout=60)
        if not (size_c.ok and size_c.stdout.strip().isdigit()):
            # No size, no restore: the RAM pool is sized from it.
            raise _Stop(f"size of {snapshot} not read: {_why(size_c)}")
        result["snapshot_b"] = int(size_c.stdout.strip())
        if result["snapshot_b"] > cap:
            result["result"] = "did_not_fit"
        else:
            with open(LOCK, "w") as lock:
                try:
                    fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
                except BlockingIOError:
                    raise _Stop(f"another check is running on this machine (it holds {LOCK}); nothing was restored") from None
                try:
                    if left := _clean_up(runner, say=progress):
                        raise _Stop("what an earlier check left behind could not be removed: " + "; ".join(left))
                    _restore_and_compare(snapshot, runner, progress, result, errors)
                finally:
                    errors += [f"cleanup: {e}" for e in _clean_up(runner)]
    except _Stop as e:
        errors.insert(0, str(e))
    except OSError as e:
        log.exception("verify %s", snapshot)
        errors.insert(0, f"{type(e).__name__}: {e}")
    return _finish(result, t0, errors)


def _clean_up(runner: Runner, say: Callable[[str], None] | None = None) -> list[str]:
    """Unmount, destroy and delete whatever of this module's is there; the lock is held, so
    nobody else uses it. Returns what failed. `say`: what is found is an earlier check's."""
    errors = []

    def found(what: str) -> None:
        if say:
            log.warning("left by an earlier check, removing it: %s", what)
            say(f"Left by an earlier check, removing it: {what}")

    def do(argv: list[str], timeout: int) -> bool:
        c = runner(argv, timeout=timeout)
        if not c.ok:
            errors.append(_why(c))
            log.warning("cleanup: %s", _why(c))
        return c.ok
    for d in (MOUNT_ROOT / "source", MOUNT_ROOT / "restore"):
        if os.path.ismount(d):
            found(f"the mount at {d}")
            do(["umount", str(d)], 60)
    # Asked, not remembered: `zpool create` can time out after the kernel made the pool.
    destroyed = True
    c = runner(["zpool", "list", "-H", "-o", "name", RAM_POOL], timeout=60)
    if c.ok:
        found(f"the pool {RAM_POOL}")
        destroyed = do(["zpool", "destroy", "-f", RAM_POOL], 120)
    elif "no such pool" not in c.stderr:
        destroyed = False
        errors.append(f"whether the pool {RAM_POOL} is there was not read: {_why(c)}")
        log.warning("cleanup: %s", _why(c))
    if destroyed and IMG.exists():   # a pool that is still there lives on this file
        found(f"the file {IMG}")
        try:
            IMG.unlink()
        except OSError as e:
            errors.append(f"{IMG}: {e}")
            log.warning("cleanup: %s: %s", IMG, e)
    return errors


def _restore_and_compare(snapshot: str, runner: Runner, progress: Callable[[str], None], result: dict, errors: list[str]) -> None:
    src_mount, dst_mount = MOUNT_ROOT / "source", MOUNT_ROOT / "restore"
    for d in (src_mount, dst_mount):
        d.mkdir(parents=True, exist_ok=True)
    with open(IMG, "wb") as f:
        f.truncate(max(result["snapshot_b"] + 256 * 1024 ** 2, 64 * 1024 ** 2))

    def must(argv: list[str], timeout: int) -> None:
        c = runner(argv, timeout=timeout)
        if not c.ok:
            raise _Stop(_why(c))
    must(["zpool", "create", "-f", "-m", "none", "-O", "compression=off", RAM_POOL, str(IMG)], 120)
    progress("RAM pool created; sending the snapshot...")
    err = _send_receive(snapshot, f"{RAM_POOL}/restore", 120 + result["snapshot_b"] / MIN_SEND_RATE_BPS)
    if err:
        raise _Stop(err)
    must(["mount", "-t", "zfs", "-o", "ro", snapshot, str(src_mount)], 60)
    # zfsutil: the restore inherits mountpoint=none from the RAM pool, and mount.zfs
    # refuses a non-legacy mountpoint without it (#27); a snapshot needs no such option
    must(["mount", "-t", "zfs", "-o", "ro,zfsutil", f"{RAM_POOL}/restore", str(dst_mount)], 60)
    progress("Comparing files...")
    files, equal, differing, unlisted = 0, 0, [], []

    def not_listed(e: OSError) -> None:
        unlisted.append(f"{e.filename}: {e.strerror}")
    for dirpath, _dirs, names in os.walk(src_mount, onerror=not_listed):
        for n in names:
            sp = Path(dirpath) / n
            if not sp.is_file() or sp.is_symlink():
                continue
            rel = sp.relative_to(src_mount)
            files += 1
            dp = dst_mount / rel
            try:
                same = dp.is_file() and _sha256(sp) == _sha256(dp)
            except OSError as e:
                same = False
                errors.append(f"{rel}: {e}")
            if same:
                equal += 1
            else:
                differing.append(str(rel))
            if files % 2000 == 0:
                progress(f"  {files} files compared, {len(differing)} differ")
    for dirpath, _dirs, names in os.walk(dst_mount, onerror=not_listed):
        for n in names:
            rel = (Path(dirpath) / n).relative_to(dst_mount)
            if not (src_mount / rel).exists():
                differing.append(f"{rel} (only in the restore)")
    result.update(files=files, equal=equal, differ=len(differing), differing=differing[:200])
    if unlisted:
        errors.append(f"directories not listed ({len(unlisted)}): " + "; ".join(unlisted[:20]) + (" ..." if len(unlisted) > 20 else ""))
    result["result"] = "differs" if differing else "incomplete" if unlisted else "equal" if files else "no_files"


def _finish(result: dict, t0: float, errors: list[str]) -> dict:
    result["seconds"] = round(time.monotonic() - t0, 1)
    result["finished_at"] = to_iso(datetime.now(timezone.utc))
    result["error"] = "; ".join(errors) if errors else None
    if errors:
        log.error("verify %s: %s", result["snapshot"], result["error"])
    return result
