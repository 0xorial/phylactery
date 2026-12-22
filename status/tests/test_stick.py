"""The stick's scan on real `lsblk -J` output (terra, two mirrored NVMe disks,
a SATA SSD, a USB stick), and on an empty disk.

Wrong changes this catches: a scan that misses the mirrored layout's labels
(sys1/sys2, bulk1/bulk2), mistakes the boot medium, or guesses luna for a
terra; an unlock that calls `install` targets wrong.
"""
import json
from pathlib import Path

from phylactery_status.run import fake_runner
from phylactery_status.probe import StickState
from phylactery_status import stick
from phylactery_status.stick import LABEL_RE, mount_esp, scan

SAMPLES = Path(__file__).resolve().parent / "samples"
LSBLK_COLS = "lsblk -J -b -o NAME,PATH,TYPE,SIZE,MODEL,PARTLABEL,PKNAME,FSTYPE"


def test_scan_terra_two_disk_layout():
    runner = fake_runner({
        LSBLK_COLS: (SAMPLES / "lsblk-terra.json").read_text(),
        "findmnt -n -o SOURCE /iso": "/dev/sdb\n",
        "ip -j -4 route get 1.1.1.1": '[{"prefsrc":"10.0.0.57"}]',
        "cryptsetup luksUUID": "7b1c0000-0000-0000-0000-00000000e2a4\n",
    })
    st = scan(runner)
    assert st.ip == "10.0.0.57"
    assert st.volumes == "locked" and st.install_found and st.host_guess == "terra"
    assert [d["dev"] for d in st.disks] == ["sda", "sdb", "nvme0n1", "nvme1n1"]
    assert [d["is_boot_medium"] for d in st.disks] == [False, True, False, False]
    assert sorted(v["name"] for v in st.volumes_found) == ["bulk1-crypt", "bulk2-crypt", "data1-crypt", "data2-crypt", "sys1-crypt", "sys2-crypt"]
    assert all(v["luks_uuid"] == "7b1c0000-0000-0000-0000-00000000e2a4" for v in st.volumes_found)
    nvme = next(d for d in st.disks if d["dev"] == "nvme1n1")
    assert nvme["partlabels"] == ["disk-disk1-ESP", "sys1", "data1", "bulk1"]
    assert nvme["size_b"] == 2000398934016


def test_scan_blank_disk_is_none_found():
    devs = {"blockdevices": [
        {"name": "vda", "path": "/dev/vda", "type": "disk", "size": 64424509440, "model": None, "partlabel": None, "fstype": None, "children": []},
        {"name": "sr0", "path": "/dev/sr0", "type": "rom", "size": 900000000, "model": "QEMU DVD-ROM", "fstype": "iso9660"},
    ]}
    runner = fake_runner({LSBLK_COLS: json.dumps(devs), "findmnt -n -o SOURCE /iso": "/dev/sr0\n", "ip -j -4 route get 1.1.1.1": "[]"})
    st = scan(runner)
    assert st.volumes == "none_found" and not st.install_found and st.host_guess is None
    assert st.disks == [{"dev": "vda", "model": "unknown model", "size_b": 64424509440, "partlabels": [], "is_boot_medium": False}]
    assert st.ip is None


def test_scan_luna_label():
    devs = {"blockdevices": [{"name": "sda", "path": "/dev/sda", "type": "disk", "size": 4e12, "model": "WD", "children": [
        {"name": "sda1", "path": "/dev/sda1", "type": "part", "partlabel": "ESP", "fstype": "vfat"},
        {"name": "sda2", "path": "/dev/sda2", "type": "part", "partlabel": "sys", "fstype": "crypto_LUKS"},
        {"name": "sda3", "path": "/dev/sda3", "type": "part", "partlabel": "store", "fstype": "crypto_LUKS"}]}]}
    runner = fake_runner({LSBLK_COLS: json.dumps(devs), "findmnt -n -o SOURCE /iso": (1, "", ""), "ip -j -4 route get 1.1.1.1": "[]",
                          "cryptsetup luksUUID": "x\n"})
    st = scan(runner)
    assert st.host_guess == "luna" and [v["name"] for v in st.volumes_found] == ["sys-crypt", "store-crypt"]


def test_label_family():
    assert all(LABEL_RE.match(l) for l in ["sys", "sys1", "sys2", "data1", "data2", "bulk1", "bulk2", "store"])
    assert not any(LABEL_RE.match(l) for l in ["ESP", "disk-disk1-ESP", "sys3", "data", "PHYLACTERY", ""])


def test_mount_esp_picks_the_vfat_esp_partition(tmp_path):
    """Wrong change: mounting a non-ESP vfat partition (a config stick) or giving
    up when the partlabel carries disko's disk prefix (disk-disk1-ESP)."""
    calls = []
    def runner(argv, timeout=30, stdin=None, env=None):
        calls.append(argv)
        if argv[0] == "lsblk":
            return fake_runner({"lsblk": json.dumps({"blockdevices": [
                {"path": "/dev/vda", "fstype": None, "partlabel": None, "children": [
                    {"path": "/dev/vda1", "fstype": "vfat", "partlabel": "disk-disk1-ESP"},
                    {"path": "/dev/vda2", "fstype": "crypto_LUKS", "partlabel": "sys"}]},
                {"path": "/dev/sdb", "fstype": None, "partlabel": None, "children": [
                    {"path": "/dev/sdb1", "fstype": "vfat", "partlabel": "PHYLACTERY-CONF"}]}]})})(argv)
        return fake_runner({"mount": ""})(argv)
    st = StickState(None, "opened_readonly", "luna", True, [], [])
    assert mount_esp(st, runner, tmp_path) is True
    assert calls[-1] == ["mount", "-o", "ro", "/dev/vda1", str(tmp_path / "boot")]
    assert st.extra_errors == []


def test_mount_esp_without_an_esp_is_an_error(tmp_path):
    runner = fake_runner({"lsblk": json.dumps({"blockdevices": [{"path": "/dev/vda", "fstype": None, "partlabel": None, "children": []}]})})
    st = StickState(None, "opened_readonly", "luna", True, [], [])
    assert mount_esp(st, runner, tmp_path) is False
    assert st.extra_errors and st.extra_errors[0]["section"] == "unlock" and "ESP" in st.extra_errors[0]["message"]


def _nixos_etc_link(root, name, content):
    """/etc/<name> -> /etc/static/<name>, /etc/static -> /nix/store/x-etc/etc:
    the absolute links NixOS's environment.etc writes."""
    store = root / "nix/store/x-etc/etc" / name
    store.parent.mkdir(parents=True, exist_ok=True)
    store.write_text(content)
    (root / "etc").mkdir(exist_ok=True)
    if not (root / "etc/static").is_symlink():
        (root / "etc/static").symlink_to("/nix/store/x-etc/etc")
    link = root / "etc" / name
    link.parent.mkdir(parents=True, exist_ok=True)
    link.symlink_to(f"/etc/static/{name}")


def test_shell_says_to_export_the_pools(monkeypatch, capsys):
    """A pool imported in that shell and not exported stops every later start of the
    installed system, and nothing there says why."""
    monkeypatch.setattr(stick.subprocess, "call", lambda argv: 0)
    stick.op_shell()
    assert "zpool export -a" in capsys.readouterr().out


def test_in_root_follows_absolute_links_inside_the_mounted_root(tmp_path):
    # The stick read <sys>/etc/phylactery/probe.json, whose absolute link
    # pointed into the stick's own /etc: "not found" on every unlock.
    from phylactery_status.system import hostname, in_root
    _nixos_etc_link(tmp_path, "phylactery/probe.json", '{"x": 1}')
    _nixos_etc_link(tmp_path, "hostname", "luna\n")
    assert in_root(tmp_path, "etc/phylactery/probe.json") == tmp_path / "nix/store/x-etc/etc/phylactery/probe.json"
    assert hostname(tmp_path) == "luna"


def test_in_root_reports_a_link_loop(tmp_path):
    import pytest
    from phylactery_status.system import in_root
    (tmp_path / "a").symlink_to("/b")
    (tmp_path / "b").symlink_to("/a")
    with pytest.raises(OSError):
        in_root(tmp_path, "a/x")
