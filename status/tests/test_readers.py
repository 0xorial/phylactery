"""The fact readers against real command output captured on terra (samples/),
and the lifecycle decision table.

Wrong changes these catch: a parser that misreads OpenZFS's `zpool status -j`
tree (vdev kinds, error counts, scrub times) or `zpool list -Hp`; a systemctl
timestamp parse that drifts; a stage table that calls a box secured while a
key is on the ESP or a volume is unbound (the banner's own bug class); a config
error that does not name its key.
"""
import json
from datetime import datetime, timezone
from pathlib import Path

import pytest

from phylactery_status import config as config_mod
from phylactery_status.run import fake_runner
from phylactery_status.systemd import LiveJournal, OfflineJournal
from phylactery_status.unlock import classify_enroll_failure, read_unlock, stage_of
from phylactery_status.zfs import age_of, read_pools, read_snapshots

HERE = Path(__file__).resolve().parent
SAMPLES = HERE / "samples"
NOW = datetime(2026, 11, 4, 12, 0, tzinfo=timezone.utc)


def terra_cfg(**over) -> config_mod.ProbeConfig:
    d = {"role": "terra", "devices": {"sys-crypt": "/dev/disk/by-partlabel/sys"}, "first_boot_key_file": "/boot/LUKSKEY.BIN",
         "pools": ["sys", "tank", "bulk"], "snapshots": [{"dataset": "tank/docker", "expected_every": "hourly"}],
         "replication": {"role": "none"}}
    d.update(over)
    return config_mod.ProbeConfig.from_dict(d)


def test_pools_from_terra_sample():
    runner = fake_runner({
        "zpool status -j --json-int": (SAMPLES / "zpool-status-terra.json").read_text(),
        "zpool list -Hp -o name,size,alloc": (SAMPLES / "zpool-list-terra.tsv").read_text(),
    })
    section, errors = read_pools(terra_cfg(), runner)
    assert errors == []
    assert section["read"] == {"ok": True}
    by = {p["name"]: p for p in section["items"]}
    assert set(by) == {"sys", "tank", "bulk"}
    assert by["tank"]["state"] == "ONLINE"
    assert [v["kind"] for v in by["tank"]["vdevs"]] == ["mirror", "disk", "disk"]
    assert by["tank"]["vdevs"][0]["name"] == "mirror-0"
    assert [v["kind"] for v in by["bulk"]["vdevs"]] == ["disk", "disk"]        # a stripe: no mirror vdev
    assert by["tank"]["size_b"] == 747324309504 and by["tank"]["used_b"] == 270661713920
    assert by["bulk"]["scrub"]["state"] == "completed"
    assert by["bulk"]["scrub"]["completed_at"] == "2026-11-01T03:26:39Z"      # end_time 1793503599
    assert by["bulk"]["scrub"]["errors"] == 0
    assert all(v["read_err"] == 0 for p in by.values() for v in p["vdevs"])


def test_pool_missing_from_status_is_not_imported():
    runner = fake_runner({
        "zpool status -j --json-int": json.dumps({"pools": {}}),
        "zpool list -Hp -o name,size,alloc": "",
    })
    section, _ = read_pools(terra_cfg(pools=["tank"]), runner)
    assert section["items"][0]["state"] == "not_imported"


def test_zpool_failure_is_a_section_not_read_with_the_command():
    runner = fake_runner({"zpool status -j --json-int": (1, "", "cannot open 'tank': pool I/O is currently suspended")})
    section, errors = read_pools(terra_cfg(), runner)
    assert section["read"]["ok"] is False
    assert "pool I/O is currently suspended" in section["read"]["error"]
    assert errors[0]["section"] == "pools" and "zpool status" in errors[0]["operation"]


def test_snapshots_age_and_count():
    latest = int(datetime(2026, 11, 4, 11, 0, tzinfo=timezone.utc).timestamp())
    tsv = "\n".join(f"tank/docker@autosnap_{i}_hourly\t{latest - i * 3600}" for i in range(5)) + "\n"
    runner = fake_runner({"zfs list -Hp -t snapshot -o name,creation -S creation -d 1 tank/docker": tsv})
    section, errors = read_snapshots(terra_cfg(), runner, NOW)
    assert errors == []
    item = section["items"][0]
    assert item["count"] == 5 and item["latest_at"] == "2026-11-04T11:00:00Z" and item["age"] == "within"


@pytest.mark.parametrize("hours_old,expected", [(1, "within"), (2, "within"), (2.01, "over"), (48, "over")])
def test_age_boundary_is_twice_the_interval(hours_old, expected):
    latest = NOW - __import__("datetime").timedelta(hours=hours_old)
    assert age_of(latest, 3600, NOW) == expected


def test_age_never():
    assert age_of(None, 3600, NOW) == "never"


def test_live_unit_result_from_systemctl_show_sample():
    runner = fake_runner({
        "systemctl show -p Result,ActiveState,ExecMainExitTimestamp,ExecMainStartTimestamp sanoid.service": (SAMPLES / "systemctl-show-sanoid.txt").read_text(),
        "journalctl -b _SYSTEMD_UNIT=sanoid.service -n 1 -o cat --no-pager": "INFO: taking snapshots...\n",
    })
    r = LiveJournal(runner).unit("sanoid.service")
    assert r.result == "success"
    assert r.finished_at == datetime(2026, 11, 4, 0, 0, 8, tzinfo=timezone.utc)
    assert r.last_line == "INFO: taking snapshots..."


def test_live_unit_skipped_and_not_run():
    runner = fake_runner({
        "systemctl show -p Result,ActiveState,ExecMainExitTimestamp,ExecMainStartTimestamp a.service": "ActiveState=active\nResult=success\nExecMainStartTimestamp=Wed 2026-11-04 00:00:02 UTC\nExecMainExitTimestamp=Wed 2026-11-04 00:00:03 UTC\n",
        "journalctl -b _SYSTEMD_UNIT=a.service -n 1 -o cat --no-pager": "Secure Boot not enforcing; skipping TPM bind\n",
        "systemctl show -p Result,ActiveState,ExecMainExitTimestamp,ExecMainStartTimestamp b.service": "ActiveState=inactive\nResult=success\nExecMainStartTimestamp=\nExecMainExitTimestamp=\n",
        "journalctl -b _SYSTEMD_UNIT=b.service -n 1 -o cat --no-pager": "",
    })
    j = LiveJournal(runner)
    assert j.unit("a.service").result == "skipped"
    assert j.unit("b.service").result == "not_run"


def test_offline_journal_uses_the_last_boot_and_job_result():
    boots = (SAMPLES / "journalctl-list-boots.json").read_text()
    entries = "\n".join(json.dumps(e) for e in [
        {"MESSAGE": "Starting x...", "UNIT": "x.service"},
        {"MESSAGE": "Failed to start x.", "UNIT": "x.service", "JOB_RESULT": "failed", "__REALTIME_TIMESTAMP": "1793705400000000"},
    ]) + "\n"
    runner = fake_runner({
        "journalctl -D /j --list-boots -o json --no-pager": boots,
        "journalctl -D /j -b fc83ca697add434e869f77ee279ea9d3 -o json --no-pager UNIT=x.service _PID=1": entries,
        "journalctl -D /j -b fc83ca697add434e869f77ee279ea9d3 _SYSTEMD_UNIT=x.service -n 1 -o cat --no-pager": "boom\n",
    })
    r = OfflineJournal(runner, "/j").unit("x.service")
    assert r.result == "failed" and r.last_line == "boom"
    assert r.finished_at == datetime.fromtimestamp(1793705400, tz=timezone.utc)


def dev(name, bound):
    return {"name": name, "device": f"/dev/{name}", "tpm_bound": bound}


def units(enroll="skipped", bind="skipped", enroll_line=None, bind_line=None):
    return {"secureboot-enroll": {"result": enroll, "last_line": enroll_line}, "tpm-auto-enroll": {"result": bind, "last_line": bind_line}}


@pytest.mark.parametrize("sb,key,bound,profile,u,expected", [
    # an installed system whose firmware state could not be read: not judged
    ("not_read", "absent", "bound", "default", units(), ("not_read", None, None)),
    ("enforcing", "absent", "bound", "default", units(), ("secured", None, None)),
    ("enforcing", "absent", "bound", "firstboot", units(bind="success"), ("boot2_bound_reboot_pending", None, None)),
    ("enforcing", "present", "bound", "firstboot", units(bind="failed"), ("boot2_bind_incomplete", None, "unit_failed")),
    ("enforcing", "absent", "unbound", "firstboot", units(bind="not_run"), ("boot2_bind_incomplete", None, "unit_not_run")),
    ("enforcing", "present", "unbound", "firstboot", units(bind="skipped"), ("boot2_bind_incomplete", None, "unknown")),
    ("off_setup_mode", "present", "unbound", "firstboot", units(enroll="failed", enroll_line="File is immutable: /sys/firmware/efi/efivars/KEK-..."), ("boot1_enroll_failed", "efivars_immutable", None)),
    ("off_user_mode", "present", "unbound", "firstboot", units(enroll="success"), ("boot1_keys_enrolled", None, None)),
    # a token or the key file not read: the stage is not read, whatever else says
    ("enforcing", "absent", "not_read", "default", units(), ("not_read", None, None)),
    ("enforcing", "not_read", "bound", "default", units(), ("not_read", None, None)),
    # the stick: firmware state not read; judged by tokens, key and the installed units
    ("not_read", "absent", "bound", None, units(), ("secured", None, None)),
    ("not_read", "present", "unbound", None, units(enroll="failed", enroll_line="Key enrollment failed"), ("boot1_enroll_failed", "unknown", None)),
    ("not_read", "present", "unbound", None, units(bind="failed"), ("boot2_bind_incomplete", None, "unit_failed")),
])
def test_stage_decision_table(sb, key, bound, profile, u, expected):
    on_stick = profile is None   # the stick rows have no booted profile
    assert stage_of(sb, key, [dev("sys-crypt", bound)], profile, u, on_stick=on_stick) == expected


def test_key_state_is_not_read_without_the_esp():
    """Wrong change: the stick concluding "wiped" from an empty <root>/boot while
    the ESP was never mounted (the key lives on the ESP)."""
    runner = fake_runner({"journalctl": "", "cryptsetup luksDump": "Tokens:\n"})
    section, errors = read_unlock(terra_cfg(), runner, LiveJournal(runner), efivars=None, key_file=None, profile_root=None)
    assert section["esp_key"] == "not_read" and section["stage"] == "not_read"
    assert any(e["section"] == "unlock" and "ESP is not mounted" in e["message"] for e in errors)


def test_a_key_on_the_esp_is_never_secured():
    for sb, on_stick in (("enforcing", False), ("not_read", True)):
        stage, *_ = stage_of(sb, "present", [dev("sys-crypt", "bound")], "default", units(), on_stick=on_stick)
        assert stage != "secured"


def test_classify_enroll_failure():
    assert classify_enroll_failure("‼ File is immutable: /sys/.../KEK; You need to chattr -i") == "efivars_immutable"
    assert classify_enroll_failure("Secure Boot is not in setup mode") == "not_setup_mode"
    assert classify_enroll_failure(None) == "unknown"


def test_config_errors_name_the_key(tmp_path):
    p = tmp_path / "probe.json"
    p.write_text(json.dumps({"role": "terra", "devices": {}, "pools": [], "snapshots": [], "replication": {"role": "none"}}))
    with pytest.raises(config_mod.ConfigError, match="first_boot_key_file"):
        config_mod.load(p)
    p.write_text(json.dumps({"role": "mars"}))
    with pytest.raises(config_mod.ConfigError, match="role"):
        config_mod.load(p)
    with pytest.raises(config_mod.ConfigError, match="not found"):
        config_mod.load(tmp_path / "missing.json")
    p.write_text(json.dumps({"role": "terra", "devices": {}, "first_boot_key_file": "/boot/K", "pools": [],
                             "snapshots": [{"dataset": "x", "expected_every": "fortnightly"}], "replication": {"role": "none"}}))
    with pytest.raises(config_mod.ConfigError, match="expected_every"):
        config_mod.load(p)
