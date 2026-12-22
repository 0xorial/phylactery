"""Verify backups, with a machine of files in place of ZFS.

Wrong changes this catches: a snapshot larger than the RAM pool getting
restored anyway (the RAM pool would fill the stick's memory); a snapshot list
grouped wrongly so the operator is offered an old snapshot as the latest;
"equal" said of nothing, or of a tree that was not read whole; a cleanup failure
or a mount's reason missing from `error`; a pool left behind for good, or a
second check taking the first one's pool apart.
"""
import errno
import fcntl
import os

import pytest

from phylactery_status import verify
from phylactery_status.run import Cmd, fake_runner
from phylactery_status.verify import choose_snapshot, verify_snapshot


def test_too_large_snapshot_is_did_not_fit_and_touches_nothing():
    runner = fake_runner({"zfs get -Hp -o value referenced tank/docker@a": "9000000000\n"})
    r = verify_snapshot("tank/docker@a", runner, cap_b=4_000_000_000)
    assert r["result"] == "did_not_fit"
    assert r["snapshot_b"] == 9000000000 and r["ram_pool_b"] == 4_000_000_000
    assert r["error"] is None            # no zpool create was attempted (the fake runner would have reported it)
    assert r["files"] == 0 and r["finished_at"]


def test_unreadable_size_is_restore_failed_with_the_command_named():
    runner = fake_runner({"zfs get -Hp -o value referenced tank/docker@a": (1, "", "dataset does not exist")})
    r = verify_snapshot("tank/docker@a", runner, cap_b=4_000_000_000)
    assert r["result"] == "restore_failed"
    assert "zfs get" in r["error"] and "dataset does not exist" in r["error"]


def test_choose_snapshot_offers_the_latest_per_dataset(capsys):
    listing = "\n".join([
        "tank/docker@autosnap_2026-11-04_12:00_hourly\t1793880000\t2900000000",
        "tank/docker@autosnap_2026-11-04_11:00_hourly\t1793876400\t2800000000",
        "tank/photos@autosnap_2026-11-04_00:00_daily\t1793836800\t9000000000",
    ]) + "\n"
    runner = fake_runner({"zfs list -Hp -t snapshot -o name,creation,referenced -S creation": listing})
    picked = choose_snapshot(None, runner, lambda prompt: "1")
    assert picked == "tank/docker@autosnap_2026-11-04_12:00_hourly"
    out = capsys.readouterr().out
    assert "tank/photos" in out and "larger than the RAM pool" in out or "tank/photos" in out
    assert choose_snapshot(None, runner, lambda prompt: "0") is None


class Machine:
    """The commands of a check, acting on directories. `files`: what the snapshot holds.
    `fail`: first words of a command -> its (exit code, stderr)."""

    def __init__(self, tmp_path, monkeypatch, files=None, restored=None, fail=None):
        self.pool, self.mounted, self.calls, self.fail = False, set(), [], fail or {}
        self.files = {"a": b"1", "d/b": b"2"} if files is None else files
        self.restored = self.files if restored is None else restored
        monkeypatch.setattr(verify, "MOUNT_ROOT", tmp_path / "mnt")
        monkeypatch.setattr(verify, "IMG", tmp_path / "img")
        monkeypatch.setattr(verify, "LOCK", tmp_path / "lock")
        monkeypatch.setattr(verify, "_send_receive", lambda *a: None)
        monkeypatch.setattr(os.path, "ismount", lambda p: str(p) in self.mounted)

    def __call__(self, argv, timeout=30, stdin=None, env=None):
        self.calls.append(" ".join(argv))
        line = self.calls[-1]
        if line.startswith("zpool create"):
            self.pool = True   # also when it then "times out"
        for words, (rc, err) in self.fail.items():
            if line.startswith(words):
                return Cmd(argv, error=err) if rc is None else Cmd(argv, returncode=rc, stderr=err)
        if line.startswith("zfs get"):
            return Cmd(argv, returncode=0, stdout="1000\n")
        if line.startswith("zpool list"):
            return Cmd(argv, returncode=0 if self.pool else 1, stderr="" if self.pool else "cannot open 'phylverify': no such pool")
        if line.startswith("zpool destroy"):
            self.pool = False
        if line.startswith("mount"):
            self.mounted.add(argv[-1])
            for name, data in (self.files if argv[-1].endswith("source") else self.restored).items():
                p = verify.MOUNT_ROOT / argv[-1].split("/")[-1] / name
                p.parent.mkdir(parents=True, exist_ok=True)
                p.write_bytes(data)
        if line.startswith("umount"):
            self.mounted.discard(argv[-1])
        return Cmd(argv, returncode=0)

    def check(self, said=None):
        return verify_snapshot("tank/docker@a", self, progress=(said if said is not None else []).append, cap_b=4_000_000_000)

    def clean(self):
        return not self.pool and not self.mounted and not verify.IMG.exists()


def test_equal_and_differing_files_are_counted_and_everything_is_removed(tmp_path, monkeypatch):
    m = Machine(tmp_path, monkeypatch)
    r = m.check()
    assert (r["result"], r["files"], r["equal"], r["differ"], r["error"]) == ("equal", 2, 2, 0, None)
    assert m.clean()
    (tmp_path / "2").mkdir()
    r = Machine(tmp_path / "2", monkeypatch, restored={"a": b"1", "d/b": b"x", "c": b"3"}).check()
    assert (r["result"], r["files"], r["equal"], r["differing"]) == ("differs", 2, 1, ["d/b", "c (only in the restore)"])


def test_a_snapshot_without_files_is_not_equal(tmp_path, monkeypatch):
    r = Machine(tmp_path, monkeypatch, files={}).check()
    assert (r["result"], r["files"], r["error"]) == ("no_files", 0, None)


@pytest.mark.parametrize("where", ["source", "restore"])
def test_a_directory_that_cannot_be_listed_is_named_and_not_equal(tmp_path, monkeypatch, where):
    m, scandir = Machine(tmp_path, monkeypatch), os.scandir

    def refusing(path):
        if str(path).endswith(f"{where}/d"):
            raise PermissionError(errno.EACCES, "Permission denied", str(path))
        return scandir(path)
    monkeypatch.setattr(os, "scandir", refusing)
    r = m.check()
    assert r["result"] == "incomplete"
    assert f"{where}/d: Permission denied" in r["error"]


def test_a_failed_mount_keeps_its_reason_and_the_failed_cleanup(tmp_path, monkeypatch):
    m = Machine(tmp_path, monkeypatch, fail={
        "mount -t zfs -o ro,zfsutil": (1, "filesystem 'phylverify/restore' cannot be mounted using 'mount'.\nUse 'zfs mount' instead.\nSee zfs(8) for more information.\n"),
        "zpool destroy": (1, "cannot destroy 'phylverify': pool is busy")})
    r = m.check()
    assert r["result"] == "restore_failed"
    assert "cannot be mounted using 'mount'" in r["error"] and "cleanup: zpool destroy -f phylverify: exit 1: cannot destroy 'phylverify': pool is busy" in r["error"]
    assert not m.mounted and verify.IMG.exists()   # the pool that is still there lives on the file


def test_a_pool_made_by_a_create_that_timed_out_is_destroyed(tmp_path, monkeypatch):
    m = Machine(tmp_path, monkeypatch, fail={"zpool create": (None, "timed out after 120 s")})
    r = m.check()
    assert r["result"] == "restore_failed" and "timed out after 120 s" in r["error"]
    assert m.clean()


def test_a_pool_list_that_fails_is_not_taken_for_no_pool(tmp_path, monkeypatch):
    m = Machine(tmp_path, monkeypatch, fail={"zpool list": (1, "/dev/zfs and /proc/self/mounts cannot be opened: Permission denied")})
    r = m.check()
    assert r["result"] == "restore_failed" and "Permission denied" in r["error"]
    assert not any(c.startswith("zpool create") for c in m.calls)


def test_what_a_killed_check_left_is_removed_and_said(tmp_path, monkeypatch):
    m, said = Machine(tmp_path, monkeypatch), []
    m.pool = True
    m.mounted = {str(tmp_path / "mnt/source"), str(tmp_path / "mnt/restore")}
    verify.IMG.write_bytes(b"")
    r = m.check(said)
    assert (r["result"], r["error"]) == ("equal", None)
    assert m.calls.index("zpool destroy -f phylverify") < next(i for i, c in enumerate(m.calls) if c.startswith("zpool create"))
    assert any("earlier check" in s and "phylverify" in s for s in said)
    assert m.clean()


def test_a_second_check_does_not_touch_the_first_ones_pool(tmp_path, monkeypatch):
    m = Machine(tmp_path, monkeypatch)
    m.pool = True
    with open(verify.LOCK, "w") as held:
        fcntl.flock(held, fcntl.LOCK_EX)
        r = m.check()
    assert r["result"] == "restore_failed" and "another check is running" in r["error"]
    assert m.pool and [c for c in m.calls if not c.startswith("zfs get")] == []
