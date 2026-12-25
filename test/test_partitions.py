"""bootstrap/partitions.py on disk images: sfdisk and blkid are the real ones, lsblk and udev are
stood in for (they know block devices only). Catches: a partition of somebody else that is
changed, moved or renumbered; one offered for replacement because it is merely called "sys"; an install
offered where it does not fit or where a name would exist twice; a used disk taken for an empty one;
an old LUKS header left in a new partition, which disko then does not format; a ZFS pool of somebody
else with the name of ours, which disko would import and write to.
What needs a real disk (letting go of open volumes, the kernel's view) is in the e2e, E2E_BESIDE=1.
Env: PARTITIONS = bootstrap/partitions.py, HOSTS = hosts/."""
import importlib.util
import json
import os
import subprocess
from pathlib import Path

import pytest

spec = importlib.util.spec_from_file_location("partitions", os.environ["PARTITIONS"])
P = importlib.util.module_from_spec(spec)
spec.loader.exec_module(P)
GIB, MIB = P.GIB, P.MIB
LAYOUT = {host: json.loads((Path(os.environ["HOSTS"]) / host / "partitions.json").read_text()) for host in ("terra", "luna")}


class Machine:
    """Disks as sparse files in by-id."""

    def __init__(self, tmp):
        self.by_id, self.by_label = tmp / "by-id", tmp / "by-partlabel"
        self.by_id.mkdir(), self.by_label.mkdir()
        self.blanked = []
        self.pools = []     # (device, disk, pool, ours), what all_pools finds

    def disk(self, name, gib=200, table=None):
        path = self.by_id / name
        with open(path, "wb") as f:
            f.truncate(gib * GIB)
        if table is not None:
            subprocess.run(["sfdisk", "-q", path], input=table, text=True, check=True)
        return path

    def partitions(self):
        found = []
        for path in sorted(self.by_id.iterdir()):
            for p in (P.table(str(path)) or {"partitions": []})["partitions"]:
                found.append((p["node"], str(path), p.get("name"), P.is_own(p)))
        return found

    def udev(self):
        for link in self.by_label.iterdir():
            link.unlink()
        for node, _, name, _ in self.partitions():
            if name:
                (self.by_label / name).unlink(missing_ok=True)
                (self.by_label / name).symlink_to(node)


@pytest.fixture
def machine(tmp_path, monkeypatch):
    m = Machine(tmp_path)
    monkeypatch.setattr(P, "BY_ID", m.by_id)
    monkeypatch.setattr(P, "BY_LABEL", m.by_label)
    monkeypatch.setattr(P, "settle", m.udev)
    monkeypatch.setattr(P, "blank", m.blanked.append)
    monkeypatch.setattr(P, "release", lambda nodes: None)
    monkeypatch.setattr(P, "all_partitions", m.partitions)
    monkeypatch.setattr(P, "all_pools", lambda: m.pools)
    monkeypatch.setattr(P, "disk_size", os.path.getsize)
    monkeypatch.setattr(P, "filesystems", lambda node: {p["node"]: "ext4" for p in P.table(node)["partitions"]})
    return m


def look(capsys, disk, host="terra", role="disk1"):
    """What can be done, and the screen."""
    capsys.readouterr()
    uses = P.look(LAYOUT[host], role, disk)
    return uses, capsys.readouterr().err


def entries(path):
    return {p["number"]: (p["start"], p["size"], p["type"], p["uuid"], p.get("name"), p.get("attrs")) for p in P.table(str(path))["partitions"]}


def fill(path, number):
    """Known bytes at both ends of a partition; returns a function that reads them again."""
    p = next(p for p in P.table(str(path))["partitions"] if p["number"] == number)
    ends = [p["start"] * 512, (p["start"] + p["size"]) * 512 - MIB]
    want = [os.urandom(MIB) for _ in ends]
    with open(path, "r+b") as f:
        for at, data in zip(ends, want):
            f.seek(at)
            f.write(data)

    def same():
        with open(path, "rb") as f:
            return all(f.seek(at) == at and f.read(MIB) == data for at, data in zip(ends, want))
    return same


PHOTOS = 'label: gpt\nname=photos, size=40G, attrs="LegacyBIOSBootable"\n'
NEW = "5048594C-1111-4111-8111-11111111111"


# --- each state of a disk (Holds), its screen and what it offers


def test_every_state_is_tested():
    tested = {"NOTHING", "ROOM", "NO_ROOM", "INSTALL", "NAME_TAKEN", "POOL_TAKEN", "OTHER_TABLE", "NO_TABLE"}
    assert {h.name for h in P.Holds} == tested


@pytest.mark.parametrize("table", [None, "label: gpt\n", "label: dos\n"])
def test_nothing(machine, capsys, table):
    machine.disk("a", table=table)
    assert look(capsys, "a") == (["whole"], "")


def test_room(machine, capsys):
    machine.disk("a", table=PHOTOS)
    uses, screen = look(capsys, "a")
    assert uses == ["beside", "whole", "other"]
    assert "a (200 GiB) is not empty:" in screen
    assert "  1  photos  ext4  40 GiB\n" in screen
    assert "  1) Install in the free space. Not touched: 1.\n     New: boot 0.5 GiB, sys 50 GiB, data1 109.5 GiB\n" in screen
    assert "  2) Erase the whole disk" in screen and "  3) Choose another disk" in screen


def test_room_in_two_blocks(machine, capsys):
    machine.disk("a", table="label: gpt\nname=x, start=30GiB, size=10G\n")
    uses, screen = look(capsys, "a")
    assert uses[0] == "beside"
    assert "free: 190 GiB, the largest block 160 GiB" in screen and "data1 109.5 GiB" in screen


def test_no_room(machine, capsys):
    # 100 GiB free, never more than 50 in one block
    machine.disk("a", gib=120, table="label: gpt\nname=x, start=50GiB, size=20G\n")
    uses, screen = look(capsys, "a")
    assert uses == ["whole", "other"]
    assert "No install beside them: that needs 60.5 GiB free in one block." in screen
    assert "  1) Erase the whole disk" in screen


def test_needed_sizes(machine, capsys):
    machine.disk("a", gib=100, table=PHOTOS)
    assert look(capsys, "a", "terra")[0][0] == "whole"
    assert "needs 60.5 GiB" in look(capsys, "a", "terra")[1]
    assert "needs 110.5 GiB" in look(capsys, "a", "luna")[1]
    assert look(capsys, "a", "terra", "disk2")[0][0] == "beside"    # the mirror disk: data2 alone


def test_install_from_before(machine, capsys):
    machine.disk("a", table=PHOTOS + f"name=disk-disk1-ESP, size=512M, uuid={NEW}1\nname=sys, size=50G, uuid={NEW}2\nname=data1, uuid={NEW}3\n")
    uses, screen = look(capsys, "a")
    assert uses == ["beside", "whole", "other"]
    assert "phylactery, from an earlier install" in screen
    assert "free once 2, 3 and 4 are gone: 160 GiB" in screen
    assert "  1) Replace phylactery's 2, 3 and 4. What is in them is erased. Not touched: 1.\n" in screen


def test_one_partition_from_before(machine, capsys):
    machine.disk("a", table=PHOTOS + f"name=data2, size=50G, uuid={NEW}1\n")
    _, screen = look(capsys, "a", role="disk2")
    assert "free once 2 is gone: 160 GiB" in screen
    assert "  1) Replace phylactery's 2. What is in it is erased. Not touched: 1.\n" in screen


def test_install_from_before_and_too_small_for_this_host(machine, capsys):
    machine.disk("a", gib=110, table=PHOTOS + f"name=sys, size=50G, uuid={NEW}2\n")
    assert look(capsys, "a", "luna")[0] == ["whole", "other"]


def test_name_taken(machine, capsys):
    # Called like ours, but not made by us: never offered for replacement.
    machine.disk("a", table='label: gpt\nname=sys, size=20G\nname=photos, size=20G\n')
    uses, screen = look(capsys, "a")
    assert uses == ["whole", "other"]
    assert "phylactery needs the partition name sys (now 1) for itself" in screen


def test_pool_taken(machine, capsys):
    disk = str(machine.disk("a", table=PHOTOS))
    machine.pools = [(disk + "1", disk, "tank", False)]
    uses, screen = look(capsys, "a")
    assert uses == ["whole", "other"]
    assert f"phylactery makes a ZFS pool named tank, and {disk}1 has one" in screen
    assert look(capsys, "a", "luna")[0][0] == "beside"      # luna's pool is `store`
    machine.pools = [(disk + "1", disk, "photos", False), ("/dev/mapper/data1-crypt", disk, "tank", True)]
    assert look(capsys, "a")[0][0] == "beside"


def test_other_table(machine, capsys):
    machine.disk("a", table="label: dos\nsize=40G\n")
    uses, screen = look(capsys, "a")
    assert uses == ["whole", "other"]
    assert "the partition table is MBR, and only GPT will do" in screen


def test_no_table(machine, capsys):
    subprocess.run(["mkfs.ext4", "-q", machine.disk("a", gib=1)], check=True)
    uses, screen = look(capsys, "a")
    assert uses == ["whole", "other"]
    assert "  ext4, on the disk itself" in screen


def test_unreadable_is_not_empty(machine, monkeypatch):
    machine.disk("a").chmod(0)
    if os.access(machine.by_id / "a", os.R_OK):
        pytest.skip("root reads everything")
    with pytest.raises(P.Failure, match="cannot be read|Permission denied"):
        P.look(LAYOUT["terra"], "disk1", "a")


# --- the partitions


@pytest.mark.parametrize("host, table, stays", [
    ("terra", PHOTOS, [1]),
    ("luna", PHOTOS, [1]),
    ("terra", "label: gpt\nname=x, start=30GiB, size=10G\n", [1]),                       # free on both sides
    ("terra", 'label: gpt\nstart=2048, size=1G\nstart=190GiB, size=1G, name="two words"\n', [1, 2]),
    ("terra", "label: gpt\n3: start=2048, size=3G, name=third\n", [3]),                    # numbers 1 and 2 are free
    ("terra", "label: gpt\nstart=34, size=5001, name=odd\n", [1]),                        # ends between two MiB
])
def test_make_beside(machine, host, table, stays):
    if "start=34" in table:
        table = table.replace("label: gpt\n", "label: gpt\nfirst-lba: 34\n")
    path = machine.disk("a", table=table)
    before, same = entries(path), [fill(path, n) for n in stays if entries(path)[n][1] >= 4096 * 2]
    assert sorted(before) == stays
    P.main(["make", str(Path(os.environ["HOSTS"]) / host / "partitions.json"), "disk1:beside:a"])
    after = entries(path)
    assert {n: after[n] for n in stays} == before
    assert all(f() for f in same)
    new = sorted((e for n, e in after.items() if n not in stays), key=lambda e: e[0])
    assert [e[4] for e in new] == [w["label"] for w in LAYOUT[host]["disk1"]]
    assert all(e[3].lower().startswith(P.OWN) and e[0] % 2048 == 0 for e in new)
    assert [e[1] * 512 for e in new[:2]] == [512 * MIB, {"terra": 50, "luna": 100}[host] * GIB]
    assert new[2][1] * 512 >= P.REST_MIN
    assert len(machine.blanked) == 3


def test_make_again_replaces_ours_only(machine):
    # A partition of somebody else between ours, made after the first install.
    path = machine.disk("a", table=PHOTOS + f"name=disk-disk1-ESP, size=512M, uuid={NEW}1\nname=sys, size=50G, uuid={NEW}2\n"
                                            f"name=late, size=2G\nname=data1, size=20G, uuid={NEW}3\n")
    before, same = entries(path), [fill(path, 1), fill(path, 4)]
    P.main(["make", str(Path(os.environ["HOSTS"]) / "terra/partitions.json"), "disk1:beside:a"])
    after = entries(path)
    assert (after[1], after[4]) == (before[1], before[4]) and all(f() for f in same)
    ours = {n: e for n, e in after.items() if n not in (1, 4)}
    assert len(ours) == 3 and not {e[3] for e in ours.values()} & {e[3] for e in before.values()}


def test_a_table_that_changed_stops_before_formatting(machine, monkeypatch):
    path = machine.disk("a", table=PHOTOS)
    real = P.run

    def run(args, **kw):
        out = real(args, **kw)
        if "--append" in args:
            real(["sfdisk", "--part-label", path, "1", "renamed"])
        return out
    monkeypatch.setattr(P, "run", run)
    with pytest.raises(P.Failure, match="IS NOT AS IT WAS"):
        P.make_beside(LAYOUT["terra"], "disk1", "a")
    assert not machine.blanked


def test_make_only_where_there_is_room(machine):
    path = machine.disk("a", gib=60, table=PHOTOS)
    before = entries(path)
    with pytest.raises(P.Failure, match="no room"):
        P.make_beside(LAYOUT["terra"], "disk1", "a")
    assert entries(path) == before


# --- names that would exist twice


def check(host, *plan):
    P.check(LAYOUT[host], P.plans(plan))


def test_name_on_another_disk(machine):
    machine.disk("a", table=PHOTOS)
    machine.disk("b", table="label: gpt\nname=sys, size=1G\n")
    for use in ("beside", "whole"):
        with pytest.raises(P.Failure, match=r"sys: .*/b1\n"):
            check("terra", f"disk1:{use}:a")
    check("terra", "disk1:whole:a", "disk2:whole:b")     # that disk is erased too


def test_name_of_the_second_disk_on_the_first(machine):
    machine.disk("a", table="label: gpt\nname=data2, size=1G\n")
    machine.disk("b")
    check("terra", "disk1:beside:a")
    with pytest.raises(P.Failure, match=r"data2: .*/a1\n"):
        check("terra", "disk1:beside:a", "disk2:whole:b")


def test_pool_on_another_disk(machine):
    a, b = str(machine.disk("a", table=PHOTOS)), str(machine.disk("b"))
    machine.pools = [(b, b, "tank", False)]
    for use in ("beside", "whole"):
        with pytest.raises(P.Failure, match=f"ZFS pool tank: {b}\n"):
            check("terra", f"disk1:{use}:a")
    check("terra", "disk1:beside:a", "disk2:whole:b")     # erased with its disk
    check("luna", "disk1:beside:a")
    machine.pools = [("/dev/mapper/data1-crypt", a, "tank", True)]
    check("terra", "disk1:beside:a")                      # ours, replaced
    check("terra", "disk1:whole:a")
    with pytest.raises(P.Failure, match="from an earlier install"):
        check("terra", "disk1:whole:b")


def lsblk(tree):
    """As lsblk does it: nested with the column NAME, and flat without."""
    def flat(devices):
        for d in devices:
            yield {k: v for k, v in d.items() if k != "children"}
            yield from flat(d.get("children", []))

    def run(args):
        assert args[0] == "lsblk"
        return json.dumps({"blockdevices": tree if "NAME" in args[args.index("-o") + 1].split(",") else list(flat(tree))})
    return run


def test_release_order(monkeypatch):
    """What is on top goes first: the pool, the mounts, then the volumes."""
    spec.loader.exec_module(fresh := importlib.util.module_from_spec(spec))
    d = lambda path, type, fstype=None, label=None, mounts=(), children=(): {
        "path": path, "type": type, "fstype": fstype, "label": label, "mountpoints": list(mounts) or [None], "children": list(children)}
    ask, done = lsblk([d("/dev/a2", "part", "vfat", mounts=["/mnt/boot"]),
                       d("/dev/a3", "part", "crypto_LUKS", children=[d("/dev/mapper/sys-crypt", "crypt", "ext4", mounts=["/mnt"])]),
                       d("/dev/a4", "part", "crypto_LUKS", children=[d("/dev/mapper/data1-crypt", "crypt", "zfs_member", "tank")])]), []

    def run(args):
        if args[0] == "lsblk":
            return ask(args)
        done.append(" ".join(args))
        return "tank\nphotos\n"
    monkeypatch.setattr(fresh, "run", run)
    monkeypatch.setattr(fresh.os.path, "ismount", lambda path: path == "/mnt")     # /mnt/boot goes with it
    fresh.release(["/dev/a2", "/dev/a3", "/dev/a4"])
    assert done == ["zpool list -H -o name", "zpool export tank", "umount -R /mnt",
                    "cryptsetup close /dev/mapper/sys-crypt", "cryptsetup close /dev/mapper/data1-crypt"]


def test_all_pools(monkeypatch):
    spec.loader.exec_module(fresh := importlib.util.module_from_spec(spec))
    part = lambda path, uuid, **kw: {"path": path, "fstype": None, "label": None, "partuuid": uuid, **kw}
    crypt = lambda name, pool: {"path": f"/dev/mapper/{name}", "fstype": "zfs_member", "label": pool, "partuuid": None}
    tree = [part("/dev/sda", None, children=[
                part("/dev/sda1", "0a", fstype="zfs_member", label="photos"),
                part("/dev/sda2", NEW + "3", fstype="crypto_LUKS", children=[crypt("data1-crypt", "tank")]),
                part("/dev/sda3", "0b", fstype="crypto_LUKS", children=[crypt("other", "tank")])]),
            part("/dev/sdb", None, fstype="zfs_member", label="store")]
    monkeypatch.setattr(fresh, "run", lsblk(tree))
    assert fresh.all_pools() == [("/dev/sda1", "/dev/sda", "photos", False), ("/dev/mapper/data1-crypt", "/dev/sda", "tank", True),
                                 ("/dev/mapper/other", "/dev/sda", "tank", False), ("/dev/sdb", "/dev/sdb", "store", False)]


def test_what_the_install_does(machine, capsys):
    machine.disk("a", table=PHOTOS + f"name=sys, size=50G, uuid={NEW}2\n")
    machine.disk("b")
    check("terra", "disk1:beside:a", "disk2:whole:b")
    said = capsys.readouterr().out
    assert "  a: new partitions boot 0.5 GiB, sys 50 GiB, data1 109.5 GiB\n    erased: phylactery's 2\n    not touched: 1 photos\n" in said
    assert "  b: ERASED, all data on it\n" in said


# --- the rest


def test_room_with_4096_byte_sectors():
    t = {"sectorsize": 4096, "firstlba": 6, "lastlba": 200 * GIB // 4096 - 6}
    others = [{"start": 256, "size": 40 * GIB // 4096}]
    entries, largest, free, needed = P.room(t, others, LAYOUT["terra"]["disk1"])
    assert [e["bytes"] for e in entries[:2]] == [512 * MIB, 50 * GIB] and entries[0]["start"] * 4096 == MIB + 40 * GIB
    assert all(e["start"] * 4096 % MIB == 0 and e["size"] * 4096 == e["bytes"] for e in entries)
    assert (entries[-1]["start"] + entries[-1]["size"]) <= t["lastlba"] + 1 and largest == free == sum(e["bytes"] for e in entries)


@pytest.mark.parametrize("old", ["luks", "ext4"])
def test_blank(tmp_path, old):
    # blank itself, not the stand-in
    spec.loader.exec_module(fresh := importlib.util.module_from_spec(spec))
    image = tmp_path / "part"
    with open(image, "wb") as f:
        f.truncate(200 * MIB)
    if old == "luks":
        subprocess.run(["cryptsetup", "luksFormat", "-q", "--type", "luks2", "--pbkdf", "pbkdf2", "--pbkdf-force-iterations", "1000", image, "-"],
                       input=b"x", check=True)
    else:
        subprocess.run(["mkfs.ext4", "-q", image], check=True)
    assert fresh.signature(str(image))
    fresh.blank(str(image))
    assert fresh.signature(str(image)) is None
    assert subprocess.run(["cryptsetup", "isLuks", image]).returncode == 1
    assert image.stat().st_size == 200 * MIB


def test_signature_of_a_partition(tmp_path, monkeypatch):
    """blkid on a partition of a real disk, blank and not (its output in the VM of the e2e)."""
    (tmp_path / "vda2").touch()
    entry = "DEVNAME=/dev/vda2\nPART_ENTRY_SCHEME=gpt\nPART_ENTRY_NAME=sys\nPART_ENTRY_NUMBER=2\n"
    for said, want in ((entry, None), (entry + "TYPE=crypto_LUKS\nUSAGE=crypto\n", {"TYPE": "crypto_LUKS"}), (entry + "PTTYPE=dos\n", {"PTTYPE": "dos"})):
        monkeypatch.setattr(P, "call", lambda args: subprocess.CompletedProcess(args, 0, said, ""))
        assert P.signature(str(tmp_path / "vda2")) == want


def test_disks_json():
    assert json.loads(P.disks_json(P.plans(["disk1:whole:a"]))) == {"disk1": "a"}
    assert json.loads(P.disks_json(P.plans(["disk1:beside:usb-X-0:0", "disk2:whole:b"]))) == {"disk1": "usb-X-0:0", "disk2": "b", "beside": ["disk1"]}


@pytest.mark.parametrize("plan", [[], ["disk1:a"], ["disk3:whole:a"], ["disk1:some:a"], ["disk1:whole:"]])
def test_plans_refused(plan):
    with pytest.raises(P.Failure):
        P.plans(plan)


def test_volumes(capsys):
    for host, plan, want in (("terra", ["disk1:whole:a"], "sys data1"), ("terra", ["disk1:beside:a", "disk2:whole:b"], "sys data1 data2"), ("luna", ["disk1:whole:a"], "sys store")):
        P.main(["volumes", str(Path(os.environ["HOSTS"]) / host / "partitions.json"), *plan])
        assert capsys.readouterr().out.strip() == want
