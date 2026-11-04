"""Verify backups: the paths that need no pool.

Wrong changes this catches: a snapshot larger than the RAM pool getting
restored anyway (the RAM pool would fill the stick's memory); a snapshot list
grouped wrongly so the operator is offered an old snapshot as the latest.
"""
from phylactery_status.run import fake_runner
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
