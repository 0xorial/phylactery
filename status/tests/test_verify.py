"""Verify backups, with a machine of files in place of ZFS.

Wrong changes this catches: a snapshot larger than the RAM pool getting
restored anyway (the RAM pool would fill the stick's memory); a snapshot list
grouped wrongly so the operator is offered an old snapshot as the latest;
"equal" said of nothing, or of a tree that was not read whole; a symbolic link
taken for a difference because its target is not on the stick, or a missing or
changed one not noticed; a RAM pool sized from the compressed data, so that a
healthy snapshot runs out of space; what a killed check left in RAM counted
against the next one; a cleanup failure or a mount's reason missing from
`error`; a pool left behind for good, or a second check taking the first one's
pool apart.
"""
import errno
import fcntl
import os

import pytest

from phylactery_status import verify
from phylactery_status.run import Cmd
from phylactery_status.verify import choose_snapshot, verify_snapshot


MIB = 1024 ** 2


def usable_b(image_b: int) -> int:
    """What a pool on one file of this size takes before "out of space", OpenZFS 2.4.0
    (the version of the pinned nixpkgs)."""
    label = 256 * 1024
    # module/zfs/vdev.c, vdev_open: whole labels, less 2 in front with the 3.5 MiB boot
    # area and 2 at the end (include/sys/vdev_impl.h, VDEV_LABEL_START_SIZE, _END_SIZE)
    asize = image_b // label * label - (4 * label + (7 << 19))
    # vdev_metaslab_set_size: 512 MiB each; when that makes fewer than 16, the power of
    # two above a sixteenth, at least 16 MiB. What does not fill a whole one is not used.
    shift = 29 if asize >> 29 >= 16 else max((asize // 16).bit_length(), 24)
    space = asize >> shift << shift
    # module/zfs/spa_misc.c, spa_get_slop_space (spa_slop_shift 5, spa_min_slop 128 MiB)
    return space - max(space >> 5, min(space >> 1, 128 * MIB))


class Machine:
    """The commands of a check, acting on directories. `files`: what the snapshot holds,
    bytes for a file, a str for a symbolic link to it. `logical_b`: its uncompressed size,
    `ratio`: how often the source pool's compression makes that smaller. `fail`: first
    words of a command -> its (exit code, stderr)."""

    def __init__(self, tmp_path, monkeypatch, files=None, restored=None, fail=None, logical_b=1000, ratio=1.0):
        self.pool, self.mounted, self.calls, self.fail = False, set(), [], fail or {}
        self.logical_b, self.ratio = logical_b, ratio
        self.files = {"a": b"1", "d/b": b"2"} if files is None else files
        self.restored = self.files if restored is None else restored
        monkeypatch.setattr(verify, "MOUNT_ROOT", tmp_path / "mnt")
        monkeypatch.setattr(verify, "IMG", tmp_path / "img")
        monkeypatch.setattr(verify, "LOCK", tmp_path / "lock")
        monkeypatch.setattr(verify, "_send_receive", self.send_receive)
        monkeypatch.setattr(os.path, "ismount", lambda p: str(p) in self.mounted)

    def send_receive(self, snapshot, target, timeout_s):
        # without `zfs send -c` the stream, and with compression=off the RAM pool, hold the uncompressed data
        if self.logical_b > usable_b(verify.IMG.stat().st_size):
            return "zfs send exit 1: ; zfs receive exit 1: cannot receive new filesystem stream: out of space"
        return None

    def __call__(self, argv, timeout=30, stdin=None, env=None):
        self.calls.append(" ".join(argv))
        line = self.calls[-1]
        if line.startswith("zpool create"):
            self.pool = True   # also when it then "times out"
        for words, (rc, err) in self.fail.items():
            if line.startswith(words):
                return Cmd(argv, error=err) if rc is None else Cmd(argv, returncode=rc, stderr=err)
        if line.startswith("zfs get"):
            size = self.logical_b if "logicalreferenced" in argv else int(self.logical_b / self.ratio)
            return Cmd(argv, returncode=0, stdout=f"{size}\n")
        if line.startswith("zfs list"):
            col = argv[argv.index("-o") + 1]
            sizes = [2_400_000_000, 2_300_000_000, 9_000_000_000]   # uncompressed; `referenced` is a third
            rows = [("tank/docker@autosnap_2026-11-04_12:00_hourly", 1793880000), ("tank/docker@autosnap_2026-11-04_11:00_hourly", 1793876400),
                    ("tank/photos@autosnap_2026-11-04_00:00_daily", 1793836800)]
            return Cmd(argv, returncode=0, stdout="".join(
                f"{n}\t{t}\t{b if col.endswith('logicalreferenced') else b // 3}\n" for (n, t), b in zip(rows, sizes)))
        if line.startswith("zpool list"):
            return Cmd(argv, returncode=0 if self.pool else 1, stderr="" if self.pool else "cannot open 'phylverify': no such pool")
        if line.startswith("zpool destroy"):
            self.pool = False
        if line.startswith("mount"):
            self.mounted.add(argv[-1])
            for name, data in (self.files if argv[-1].endswith("source") else self.restored).items():
                p = verify.MOUNT_ROOT / argv[-1].split("/")[-1] / name
                p.parent.mkdir(parents=True, exist_ok=True)
                p.symlink_to(data) if isinstance(data, str) else p.write_bytes(data)
        if line.startswith("umount"):
            self.mounted.discard(argv[-1])
        return Cmd(argv, returncode=0)

    def check(self, said=None, cap_b=4_000_000_000):
        return verify_snapshot("tank/docker@a", self, progress=(said if said is not None else []).append, cap_b=cap_b)

    def leave_behind(self, tmp_path):
        """What a check leaves that was killed after its receive."""
        self.pool = True
        self.mounted = {str(tmp_path / "mnt/source"), str(tmp_path / "mnt/restore")}
        verify.IMG.write_bytes(b"")

    def clean(self):
        return not self.pool and not self.mounted and not verify.IMG.exists()


def test_too_large_snapshot_is_did_not_fit_and_restores_nothing(tmp_path, monkeypatch):
    m = Machine(tmp_path, monkeypatch, logical_b=9_000_000_000, ratio=3)
    r = m.check()
    assert (r["result"], r["snapshot_b"], r["ram_pool_b"], r["files"], r["error"]) == ("did_not_fit", 9_000_000_000, 4_000_000_000, 0, None)
    assert r["finished_at"] and m.clean()
    assert not any(c.startswith(("zpool create", "mount")) for c in m.calls)


def test_unreadable_size_is_restore_failed_with_the_command_named(tmp_path, monkeypatch):
    r = Machine(tmp_path, monkeypatch, fail={"zfs get": (1, "cannot open 'tank/docker@a': dataset does not exist")}).check()
    assert r["result"] == "restore_failed" and r["snapshot_b"] is None
    assert "zfs get" in r["error"] and "dataset does not exist" in r["error"]


@pytest.mark.parametrize("ratio", [1.0, 3.0])
def test_a_snapshot_that_is_said_to_fit_does_not_run_out_of_space(tmp_path, monkeypatch, ratio):
    m, cap, largest = Machine(tmp_path, monkeypatch, files={"a": b"1"}, ratio=ratio), 4096 * MIB, 0
    for logical_b in range(MIB, cap, 16 * MIB):
        m.logical_b = logical_b
        r = m.check(cap_b=cap)
        assert r["result"] in ("equal", "did_not_fit"), f"{logical_b / MIB:.0f} MiB uncompressed: {r['error']}"
        if r["result"] == "equal":
            largest = logical_b
    assert largest > 0.8 * cap   # not bought with a margin that refuses what would fit


def test_the_ram_pool_has_room_beside_the_data():
    """For the pool's own metadata and blocks freed but not yet reusable, which usable_b does not count."""
    sizes = [s for s in range(0, 4096 * MIB, MIB) if verify.ram_image_b(s) <= 4096 * MIB]
    assert min(usable_b(verify.ram_image_b(s)) - s for s in sizes) >= 96 * MIB


def test_equal_and_differing_files_are_counted_and_everything_is_removed(tmp_path, monkeypatch):
    m = Machine(tmp_path, monkeypatch)
    r = m.check()
    assert (r["result"], r["files"], r["equal"], r["differ"], r["error"]) == ("equal", 2, 2, 0, None)
    assert m.clean()
    (tmp_path / "2").mkdir()
    r = Machine(tmp_path / "2", monkeypatch, restored={"a": b"1", "d/b": b"x", "c": b"3"}).check()
    assert (r["result"], r["files"], r["equal"], r["differing"]) == ("differs", 2, 1, ["d/b", "c (only in the restore)"])


def test_links_are_compared_by_what_they_say_not_by_where_they_lead(tmp_path, monkeypatch):
    # Docker's image layers, a ZFS root: absolute links whose targets the stick does not
    # have, and links to directories, which os.walk lists apart from the files.
    files = {"a": b"1", "etc/awk": "/does/not/exist", "d/b": b"2", "to-d": "d", "here": str(tmp_path)}
    r = Machine(tmp_path, monkeypatch, files=files).check()
    assert (r["result"], r["files"], r["equal"], r["differing"], r["error"]) == ("equal", 5, 5, [], None)


@pytest.mark.parametrize("restored, differing", [
    ({"etc/awk": None}, "etc/awk (link to /does/not/exist; in the restore: no link)"),
    ({"etc/awk": "/does/not/exist/either"}, "etc/awk (link to /does/not/exist; in the restore: link to /does/not/exist/either)"),
    ({"to-d": None}, "to-d (link to d; in the restore: no link)"),
    ({"etc/awk": b"1"}, "etc/awk (link to /does/not/exist; in the restore: no link)"),
    ({"a": "d/b"}, "a"),   # the same bytes, behind a link
    ({"new": "/does/not/exist"}, "new (only in the restore)"),
    ({"new": "d"}, "new (only in the restore)"),
], ids=["missing", "other target", "missing, to a directory", "a file in its place", "a link in the place of a file", "additional", "additional, to a directory"])
def test_a_link_that_is_not_restored_as_it_was_is_a_difference(tmp_path, monkeypatch, restored, differing):
    files = {"a": b"1", "etc/awk": "/does/not/exist", "d/b": b"1", "to-d": "d"}
    after = {n: d for n, d in {**files, **restored}.items() if d is not None}
    r = Machine(tmp_path, monkeypatch, files=files, restored=after).check()
    assert (r["result"], r["differ"], r["differing"], r["error"]) == ("differs", 1, [differing], None)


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
    m.leave_behind(tmp_path)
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


def free_ram_less_the_image(monkeypatch):
    """7.0 GB available, half of it for the RAM pool; the image of a killed check holds 2.5 GB of it."""
    monkeypatch.setattr(verify, "ram_cap_b", lambda: 2_250_000_000 if verify.IMG.exists() else 3_500_000_000)


def test_what_a_killed_check_left_in_ram_is_not_counted_against_the_next(tmp_path, monkeypatch):
    m, said = Machine(tmp_path, monkeypatch, logical_b=2_400_000_000), []
    free_ram_less_the_image(monkeypatch)
    m.leave_behind(tmp_path)
    r = m.check(said, cap_b=None)
    assert (r["result"], r["ram_pool_b"], r["error"]) == ("equal", 3_500_000_000, None)
    assert any("earlier check" in s and "phylverify" in s for s in said)
    assert m.clean()


def test_the_list_offers_the_latest_per_dataset_and_says_what_does_not_fit(tmp_path, monkeypatch, capsys):
    m = Machine(tmp_path, monkeypatch)
    free_ram_less_the_image(monkeypatch)
    m.leave_behind(tmp_path)   # with it in RAM, tank/docker would not fit
    assert choose_snapshot(None, m, lambda prompt: "1") == "tank/docker@autosnap_2026-11-04_12:00_hourly"
    out = capsys.readouterr().out
    docker, photos = (next(ln for ln in out.splitlines() if f") {ds}:" in ln) for ds in ("tank/docker", "tank/photos"))
    assert "2.40 GB" in docker and "does not fit" not in docker
    assert "9.00 GB" in photos and "does not fit" in photos
    assert "earlier check" in out and "phylverify" in out and m.clean()
    assert choose_snapshot(None, m, lambda prompt: "0") is None


def test_no_list_while_another_check_runs(tmp_path, monkeypatch, capsys):
    m, asked = Machine(tmp_path, monkeypatch), []
    m.pool = True
    with open(verify.LOCK, "w") as held:
        fcntl.flock(held, fcntl.LOCK_EX)
        assert choose_snapshot(None, m, lambda prompt: asked.append(prompt) or "") is None
    assert "another check is running" in capsys.readouterr().out and asked == ["Enter to return."]
    assert m.pool and m.calls == []


def test_snapshots_that_could_not_be_listed_are_not_no_snapshots(tmp_path, monkeypatch, capsys):
    m = Machine(tmp_path, monkeypatch, fail={"zfs list": (1, "internal error: Input/output error")})
    assert choose_snapshot(None, m, lambda prompt: "") is None
    out = capsys.readouterr().out
    assert "Input/output error" in out and "No snapshots" not in out
