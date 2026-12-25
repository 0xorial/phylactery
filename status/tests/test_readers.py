"""The fact readers against real command output captured on terra (samples/),
and the lifecycle decision table.

Wrong changes these catch: a parser that misreads OpenZFS's `zpool status -j`
tree (vdev kinds, error counts, scrub times) or `zpool list -Hp`; a systemctl
timestamp parse that drifts; a stage table that calls a box secured while a
key is on the ESP, a volume is unbound, this boot did not check its volumes, a volume holds any slot besides
recovery and TPM (the banner's own bug class), or nothing records that the recovery
passphrase was never on the ESP; the stick claiming a firmware state it does not read;
a config error that does not name its key.
"""
import json
from datetime import datetime, timezone
from pathlib import Path

import pytest

from phylactery_status import config as config_mod
from phylactery_status.run import fake_runner
from phylactery_status.systemd import LiveJournal, OfflineJournal
from phylactery_status.unlock import DB_VAR, PASSPHRASE_RECORD, classify_enroll_failure, classify_slots, read_unlock, stage_of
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


@pytest.mark.parametrize("seconds_later,expected", [(1, "within"), (60, "within"), (61, "ahead"), (17 * 86400, "ahead")])
def test_a_time_after_the_clock_is_not_fresh(seconds_later, expected):
    """The machine's clock is behind, or the one that dated the snapshot was ahead: an old backup would pass
    for a new one. Some seconds between two machines' clocks are no finding."""
    latest = NOW + __import__("datetime").timedelta(seconds=seconds_later)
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


def dev(name, bound, key_slots=None):
    key_slots = key_slots or {"bound": "recovery_and_tpm", "unbound": "no_tpm", "not_read": "not_read"}[bound]
    return {"name": name, "device": f"/dev/{name}", "tpm_bound": bound, "key_slots": key_slots}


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
    # the stick: firmware state not read; judged by tokens, key and the installed units,
    # and never by a stage whose text says what Secure Boot does
    ("not_read", "absent", "bound", None, units(), ("slots_secured", None, None)),
    ("not_read", "present", "unbound", None, units(enroll="failed", enroll_line="Key enrollment failed"), ("enrollment_not_finished", "unknown", None)),
    ("not_read", "present", "unbound", None, units(bind="failed"), ("enrollment_not_finished", None, "unit_failed")),
    ("not_read", "present", "unbound", None, units(enroll="not_run", bind="not_run"), ("enrollment_not_finished", None, None)),
    ("not_read", "present", "bound", None, units(bind="success"), ("enrollment_not_finished", None, None)),
])
def test_stage_decision_table(sb, key, bound, profile, u, expected):
    on_stick = profile is None   # the stick rows have no booted profile
    check = {"default": "checked", "firstboot": "first_boot_profile", None: "not_read"}[profile]
    assert stage_of(sb, key, [dev("sys-crypt", bound)], u, check, on_stick=on_stick) == expected


def test_key_state_is_not_read_without_the_esp():
    """Wrong change: the stick concluding "wiped" from an empty <root>/boot while
    the ESP was never mounted (the key lives on the ESP)."""
    runner = fake_runner({"journalctl": "", "cryptsetup luksDump": json.dumps(luks2([0, 1]))})
    section, errors = read_unlock(terra_cfg(), runner, LiveJournal(runner), efivars=None, key_file=None, profile_root=None, record_root=HERE)
    assert section["esp_key"] == "not_read" and section["stage"] == "not_read"
    assert any(e["section"] == "unlock" and "ESP is not mounted" in e["message"] for e in errors)


def record(root: Path):
    (root / PASSPHRASE_RECORD).parent.mkdir(parents=True)
    (root / PASSPHRASE_RECORD).write_text("installer\n")


def efivars(root: Path, **values) -> Path:
    """A directory of firmware variables: a boolean, or the bytes of PK, which is there unless SetupMode is 1;
    None = a directory in its place, a read error; "absent" = no file."""
    efi = root / "efivars"
    efi.mkdir()
    for name, value in {"PK": "absent" if values.get("SetupMode") == 1 else b"list", **values}.items():
        p = efi / f"{name}-8be4df61-93ca-11d2-aa0d-00e098032b8c"
        if value is None:
            p.mkdir()
        elif value != "absent":
            p.write_bytes(b"\x06\0\0\0" + (value if isinstance(value, bytes) else bytes([value])))
    return efi


@pytest.mark.parametrize("on_stick", [False, True])
def test_without_the_record_an_install_is_not_secured(tmp_path, on_stick):
    """Wrong change: an install from before #13, whose passphrase lay on the ESP and
    whose slots look like any other's, shown as secured."""
    runner = fake_runner({"journalctl": "", "systemctl": "", "cryptsetup luksDump": json.dumps(luks2([1, 2], [[2]])), "phylactery-volume-list slots": "sys-crypt fits\n"})
    (tmp_path / "run/phylactery").mkdir(parents=True)
    (tmp_path / "run/phylactery/volume-check").write_text("state=checked\nreason=\n")
    efi = None if on_stick else efivars(tmp_path, SecureBoot=1, SetupMode=0)

    def read():
        return read_unlock(terra_cfg(), runner, LiveJournal(runner), efivars=efi, key_file=HERE / "absent",
                           profile_root=None if on_stick else tmp_path, record_root=tmp_path)[0]
    assert (read()["stage"], read()["passphrase_record"]) == ("passphrase_not_recorded", "no_record")
    record(tmp_path)
    assert (read()["stage"], read()["passphrase_record"]) == ("slots_secured" if on_stick else "secured", "recorded")


def test_the_other_slot_is_not_called_recovery_while_the_key_file_is_there(tmp_path):
    runner = fake_runner({"journalctl": "", "systemctl": "", "cryptsetup luksDump": json.dumps(luks2([0, 1], [[1]]))})
    key = tmp_path / "LUKSKEY.BIN"
    for key_file, expected in ((key, "recovery_and_tpm"), (None, "tpm_and_other")):
        section, _ = read_unlock(terra_cfg(), runner, LiveJournal(runner), efivars=None, key_file=key_file, profile_root=None, record_root=tmp_path)
        assert section["devices"][0]["key_slots"] == expected
    key.write_bytes(b"k")
    section, _ = read_unlock(terra_cfg(), runner, LiveJournal(runner), efivars=None, key_file=key, profile_root=None, record_root=tmp_path)
    assert section["devices"][0]["key_slots"] == "tpm_and_other"


@pytest.mark.parametrize("values,state,stage,variable", [
    ({"SecureBoot": 1, "SetupMode": 0}, "enforcing", "volumes_not_checked", None),
    # No platform key: phylactery-sb-rekey deleted it in this boot, and SecureBoot reads 1 until the next start.
    ({"SecureBoot": 1, "SetupMode": 1}, "off_setup_mode", "boot1_enroll_failed", None),
    ({"SecureBoot": 1, "SetupMode": 0, "PK": "absent"}, "off_setup_mode", "boot1_enroll_failed", None),   # SetupMode follows at the next start
    ({"SecureBoot": 1, "SetupMode": 0, "PK": b""}, "off_setup_mode", "boot1_enroll_failed", None),
    ({"SecureBoot": 1, "SetupMode": 1, "PK": b"list"}, "enforcing", "volumes_not_checked", None),         # so does this one
    ({"SecureBoot": 0, "SetupMode": 1, "PK": b"list"}, "off_user_mode", "boot1_keys_enrolled", None),
    ({"SecureBoot": 1, "SetupMode": None}, "not_read", "not_read", "SetupMode"),
    ({"SecureBoot": 1}, "not_read", "not_read", "SetupMode"),
    ({"SecureBoot": 1, "SetupMode": 0, "PK": None}, "not_read", "not_read", "PK"),
    ({"SecureBoot": 0, "SetupMode": 1}, "off_setup_mode", "boot1_enroll_failed", None),
    ({"SecureBoot": 0, "SetupMode": 0}, "off_user_mode", "boot1_keys_enrolled", None),
    ({"SecureBoot": 0, "SetupMode": None}, "not_read", "not_read", "SetupMode"),        # there, and reading it fails
    ({"SecureBoot": 0}, "not_read", "not_read", "SetupMode"),
    ({"SecureBoot": None, "SetupMode": 0}, "not_read", "not_read", "SecureBoot"),
    ({}, "not_read", "not_read", "SecureBoot"),
])
def test_a_firmware_variable_not_read_is_no_conclusion(tmp_path, values, state, stage, variable):
    runner = fake_runner({"journalctl": "", "systemctl": "", "cryptsetup luksDump": json.dumps(luks2([1, 2], [[2]])), "phylactery-volume-list slots": "sys-crypt fits\n"})
    section, errors = read_unlock(terra_cfg(), runner, LiveJournal(runner), efivars=efivars(tmp_path, **values), key_file=HERE / "absent",
                                  profile_root=tmp_path, record_root=tmp_path)
    assert (section["secure_boot"], section["stage"]) == (state, stage)
    assert [e["operation"].split("/")[-1].split("-")[0] for e in errors if "efivars" in e["operation"]] == ([variable] if variable else [])


CERT = b"certificate"
PEM = "-----BEGIN CERTIFICATE-----\nY2VydGlmaWNhdGU=\n-----END CERTIFICATE-----\n"


def image(signature_bytes: int) -> bytes:
    """The head of a PE32+ image with that much of a certificate table."""
    pe, size = 128, signature_bytes.to_bytes(4, "little")
    return (b"MZ" + bytes(58) + pe.to_bytes(4, "little")).ljust(pe, b"\0") + b"PE\0\0" + bytes(20) + (b"\x0b\x02" + bytes(142) + b"\x99\0\0\0" + size).ljust(240, b"\0")


def test_secure_boot_keys_and_signed_images(tmp_path):
    """Wrong changes: a state concluded from what was not read; an unsigned image counted, or one that is no image
    passed over; the date of another certificate."""
    started = {"openssl x509 -noout -startdate": "notBefore=Dec  2 08:09:10 2026 GMT\n"}
    rest = {"journalctl": "", "systemctl": "", "cryptsetup luksDump": json.dumps(luks2([1, 2], [[2]]))}
    cfg = terra_cfg(secure_boot_cert="/keys/db.pem")
    efi, linux = efivars(tmp_path, SecureBoot=0, SetupMode=1), tmp_path / "boot/EFI/Linux"
    linux.mkdir(parents=True)
    (tmp_path / "keys").mkdir()
    (tmp_path / "keys/db.pem").write_text(PEM)
    for name, size in (("a.efi", 1500), ("b.efi", 1500), ("unsigned.efi", 0)):
        (linux / name).write_bytes(image(size))

    def read(cfg=cfg, answers=started, efivars=efi, key_file=tmp_path / "boot/LUKSKEY.BIN"):
        runner = fake_runner({**rest, **answers})
        s, errors = read_unlock(cfg, runner, LiveJournal(runner), efivars=efivars, key_file=key_file, profile_root=tmp_path, record_root=tmp_path)
        return s["secure_boot_keys"]["state"], s["secure_boot_keys"]["created"], s["signed_images"], [e["operation"] for e in errors if "image" in e["operation"] or "db" in e["operation"] or "keys" in e["operation"]]

    made = "2026-12-02T08:09:10Z"
    assert read() == ("not_enrolled", made, 2, [])                       # setup mode: no db
    (efi / DB_VAR).write_bytes(b"\x27\0\0\0 another one")
    assert read() == ("not_enrolled", made, 2, [])
    (efi / DB_VAR).write_bytes(b"\x27\0\0\0 list " + CERT)
    assert read() == ("enrolled", made, 2, [])
    assert read(efivars=None) == ("not_read", made, 2, [])               # the stick: said, no error
    assert read(key_file=None) == ("enrolled", made, None, [])           # the ESP not mounted: the error is the first-boot key's
    (efi / DB_VAR).unlink()
    (efi / DB_VAR).mkdir()
    assert read() == ("not_read", made, 2, [f"read {efi / DB_VAR}"])
    (linux / "c.efi").write_bytes(b"cut")
    assert read()[2:] == (None, [f"read {efi / DB_VAR}", f"count the signed images in {linux}"])
    (linux / "c.efi").unlink()
    assert read(answers={"openssl x509 -noout -startdate": "something\n"})[:2] == ("not_read", None)
    assert read(cfg=terra_cfg()) == ("not_read", None, 2, ["find the Secure Boot keys"])   # probe.json of an older install


@pytest.mark.parametrize("efi,db,stage", [
    ({"SecureBoot": 1, "SetupMode": 0}, CERT, "keys_being_replaced"),            # bound again, and the tool did not finish
    ({"SecureBoot": 1, "SetupMode": 0}, b"another one", "keys_being_replaced"),  # after the first run: the list is signed with the old key
    ({"SecureBoot": 1, "SetupMode": 1}, CERT, "keys_being_replaced"),            # the platform key deleted, the new keys not in
    ({"SecureBoot": 0, "SetupMode": 1}, None, "keys_being_replaced"),
    (None, None, "slots_secured"),                                               # the stick has its own stages
])
def test_a_re_key_that_is_not_finished(tmp_path, efi, db, stage):
    """Wrong change: `secured` while phylactery-sb-rekey has a step to go; then nobody runs it."""
    volume = json.dumps(luks2([1, 2], [[2]]))
    runner = fake_runner({"journalctl": "", "systemctl": "", "cryptsetup luksDump": volume,
                          "openssl x509 -noout -startdate": "notBefore=Dec  2 08:09:10 2026 GMT\n",
                          "phylactery-volume-list slots": (1, "", "no certificate in the firmware's db signed it") if db == b"another one"
                          else "\n".join(f"{n} fits" for n in terra_cfg().unlock_order)})
    cert, run = tmp_path / "var/lib/sbctl/keys/db/db.pem", tmp_path / "run/phylactery"
    for d in (cert.parent, run, tmp_path / "boot/EFI/Linux", tmp_path / "etc/phylactery"):
        d.mkdir(parents=True)
    cert.write_text(PEM)
    (run / "volume-check").write_text("state=checked\nreason=\n")
    (tmp_path / "etc/phylactery/recovery-passphrase-never-on-esp").write_text("")
    firmware = efivars(tmp_path, **efi) if efi else None
    if db:
        (firmware / DB_VAR).write_bytes(b"\x27\0\0\0 list " + db)

    def read():
        s, errors = read_unlock(terra_cfg(secure_boot_cert="/var/lib/sbctl/keys/db/db.pem"), runner, LiveJournal(runner), efivars=firmware,
                                key_file=tmp_path / "boot/LUKSKEY.BIN", profile_root=tmp_path if efi else None, record_root=tmp_path)
        return s["stage"], s["secure_boot_keys"]["state"], s["next_start"]["state"], len(errors)
    without = read()
    assert without[1] != "being_replaced" and without[3] == (db == b"another one")
    assert (without[0] == "secured") == (efi == {"SecureBoot": 1, "SetupMode": 0} and db == CERT)
    (tmp_path / "var/lib/sbctl/rekey").mkdir()
    assert read() == (stage, "being_replaced", "not_compared", 0)


def luks2(slots, tpm_tokens=(), pcrs=(7, 12, 13, 15), **more):
    """LUKS2 metadata as `cryptsetup luksDump --dump-json-metadata` prints it, cut to what is read."""
    return {"keyslots": {str(n): {"type": "luks2"} for n in slots},
            "tokens": {str(i): {"type": "systemd-tpm2", "keyslots": [str(n) for n in ns], "tpm2-pcrs": list(pcrs)} for i, ns in enumerate(tpm_tokens)}, **more}


@pytest.mark.parametrize("metadata,expected", [
    (luks2([1, 2], [[2]]), ("recovery_and_tpm", {"tpm": [2], "other": [1]})),
    (luks2([0, 1]), ("no_tpm", {"tpm": [], "other": [0, 1]})),
    (luks2([0, 1, 2], [[2]]), ("extra_slot", {"tpm": [2], "other": [0, 1]})),           # the first-boot key's slot is still there
    (luks2([1, 2, 10], [[2], [10]]), ("extra_slot", {"tpm": [2, 10], "other": [1]})),   # enrolled twice
    (luks2([2], [[2]]), ("no_recovery", {"tpm": [2], "other": []})),
    # luksKillSlot on the TPM slot leaves its token behind, with an empty list or a stale number
    (luks2([1], [[]]), ("no_tpm", {"tpm": [], "other": [1]})),
    (luks2([1], [[2]]), ("no_tpm", {"tpm": [], "other": [1]})),
    # bound before #12: PCR 7 alone. What is worse is said first.
    (luks2([1, 2], [[2]], pcrs=[7]), ("not_in_order", {"tpm": [2], "other": [1]})),
    (luks2([0, 1, 2], [[2]], pcrs=[7]), ("extra_slot", {"tpm": [2], "other": [0, 1]})),
    (luks2([2], [[2]], pcrs=[7]), ("no_recovery", {"tpm": [2], "other": []})),
    # the slot besides the TPM's is a FIDO2 key's: nobody showed a recovery slot
    ({**luks2([1, 2], [[2]]), "tokens": {**luks2([1, 2], [[2]])["tokens"], "1": {"type": "systemd-fido2", "keyslots": ["1"]}}},
     ("extra_slot", {"tpm": [2], "other": [1]})),
    ({**luks2([1, 2], [[2]]), "tokens": {**luks2([1, 2], [[2]])["tokens"], "1": {"type": "systemd-recovery", "keyslots": ["1"]}}},
     ("recovery_and_tpm", {"tpm": [2], "other": [1]})),
])
def test_key_slots_by_role(metadata, expected):
    assert classify_slots(metadata) == expected


@pytest.mark.parametrize("on_stick", [False, True])
@pytest.mark.parametrize("slots,expected", [
    (["recovery_and_tpm", "recovery_and_tpm"], "secured"),
    (["recovery_and_tpm", "extra_slot"], "extra_key_slot"),
    (["recovery_and_tpm", "no_recovery"], "no_recovery_slot"),
    (["extra_slot", "no_recovery"], "no_recovery_slot"),
    (["recovery_and_tpm", "not_in_order"], "slots_not_in_order"),
    (["not_in_order", "extra_slot"], "extra_key_slot"),
])
def test_secured_needs_exactly_recovery_and_tpm_on_every_volume(slots, expected, on_stick):
    devices = [dev(f"v{i}", "bound", s) for i, s in enumerate(slots)]
    sb, check = ("not_read", "not_read") if on_stick else ("enforcing", "checked")
    stage = "slots_secured" if on_stick and expected == "secured" else expected   # what the stick can say of it
    assert stage_of(sb, "absent", devices, units(), check, on_stick=on_stick) == (stage, None, None)
    for record, want in (("no_record", "passphrase_not_recorded"), ("not_read", "not_read")):
        got = stage_of(sb, "absent", devices, units(), check, record, on_stick=on_stick)[0]
        assert got == (want if expected == "secured" else expected)   # what a slot says comes first
    if not on_stick:   # a reboot does not repair a slot, so it is not what the box asks for
        firstboot = stage_of(sb, "absent", devices, units(bind="success"), "first_boot_profile")[0]
        assert firstboot == ("boot2_bound_reboot_pending" if expected == "secured" else expected)


@pytest.mark.parametrize("text,check,stage", [
    ("state=checked\nreason=\n", {"state": "checked", "reason": None}, "secured"),
    ("state=not_recorded\nreason=\n", {"state": "not_recorded", "reason": None}, "volumes_not_checked"),
    ("state=esp_not_mounted\nreason=\n", {"state": "esp_not_mounted", "reason": None}, "volumes_not_checked"),
    ("state=disk_missing\nreason=data1-crypt, /dev/disk/by-partlabel/data1\n", {"state": "disk_missing", "reason": "data1-crypt, /dev/disk/by-partlabel/data1"}, "volumes_not_checked"),
    ("state=no_tpm\nreason=\n", {"state": "no_tpm", "reason": None}, "volumes_not_checked"),
    # the -firstboot entry of whatever generation: no link to it exists here
    ("state=first_boot_profile\nreason=\n", {"state": "first_boot_profile", "reason": None}, "boot2_bound_reboot_pending"),
    ("state=list_not_used\nreason=it has no signature line\n", {"state": "list_not_used", "reason": "it has no signature line"}, "volumes_not_checked"),
    ("state=checking\nreason=\n", {"state": "checking", "reason": None}, "volumes_not_checked"),
    ("state=enrolled_since\nreason=\n", {"state": "enrolled_since", "reason": None}, "enrolled_reboot_pending"),
    (None, {"state": "no_record", "reason": None}, "volumes_not_checked"),
    ("state=fine\n", {"state": "not_read", "reason": None}, "not_read"),
    ("", {"state": "not_read", "reason": None}, "not_read"),
])
def test_only_a_boot_that_checked_its_volumes_is_secured(tmp_path, text, check, stage):
    efi = efivars(tmp_path, SecureBoot=1, SetupMode=0)
    if text is not None:
        (tmp_path / "run/phylactery").mkdir(parents=True)
        (tmp_path / "run/phylactery/volume-check").write_text(text)
    record(tmp_path)
    runner = fake_runner({"journalctl": "", "systemctl": "", "cryptsetup luksDump": json.dumps(luks2([1, 2], [[2]])), "phylactery-volume-list slots": "sys-crypt fits\n"})
    section, errors = read_unlock(terra_cfg(), runner, LiveJournal(runner), efivars=efi, key_file=HERE / "absent", profile_root=tmp_path, record_root=tmp_path)
    assert (section["volume_check"], section["stage"]) == (check, stage)
    assert (check["state"] == "not_read") == any("volume-check" in e["operation"] for e in errors)


@pytest.mark.parametrize("answer,next_start,stage", [
    ("sys-crypt fits\ndata1-crypt fits\n", {"state": "unattended", "volumes": []}, "secured"),
    # a new TPM; a slot of another policy: that start asks, whatever this boot checked
    ("sys-crypt other_tpm\ndata1-crypt other_tpm\n", {"state": "passphrase", "volumes": ["sys-crypt", "data1-crypt"]}, "next_start_passphrase"),
    ("sys-crypt fits\ndata1-crypt other\n", {"state": "passphrase", "volumes": ["data1-crypt"]}, "next_start_passphrase"),
    # no answer is no conclusion
    ((1, "", "phylactery-volume-list: there is no volume list"), {"state": "not_read", "volumes": []}, "not_read"),
    ("sys-crypt fits\n", {"state": "not_read", "volumes": []}, "not_read"),
])
@pytest.mark.parametrize("check", ["checked", "first_boot_profile", "enrolled_since", "list_not_used"])
def test_secured_needs_slots_that_open_at_the_next_start(tmp_path, check, answer, next_start, stage):
    (tmp_path / "run/phylactery").mkdir(parents=True)
    (tmp_path / "run/phylactery/volume-check").write_text(f"state={check}\nreason=\n")
    record(tmp_path)
    # The names in the order of the unlocks: the tool refuses any other.
    runner = fake_runner({"journalctl": "", "systemctl": "", "cryptsetup luksDump": json.dumps(luks2([1, 2], [[2]])),
                          "phylactery-volume-list slots sys-crypt=/dev/sys data1-crypt=/dev/data1": answer})
    cfg = terra_cfg(devices={"data1-crypt": "/dev/data1", "sys-crypt": "/dev/sys"}, unlock_order=["sys-crypt", "data1-crypt"])
    section, errors = read_unlock(cfg, runner, LiveJournal(runner), efivars=efivars(tmp_path, SecureBoot=1, SetupMode=0), key_file=HERE / "absent",
                                  profile_root=tmp_path, record_root=tmp_path)
    if check == "list_not_used":   # there is no list to compare with; the check's stage says so
        next_start, stage = {"state": "not_compared", "volumes": []}, "volumes_not_checked"
    elif stage == "secured":
        stage = {"checked": "secured", "first_boot_profile": "boot2_bound_reboot_pending", "enrolled_since": "enrolled_reboot_pending"}[check]
    assert (section["next_start"], section["stage"]) == (next_start, stage)
    assert (next_start["state"] == "not_read") == any("compare the TPM slots" in e["operation"] for e in errors)


@pytest.mark.parametrize("answer", [(1, "", "Device /dev/disk/by-partlabel/sys is not a valid LUKS device."), "not json", '{"tokens": {}}'])
def test_a_header_not_read_is_never_a_slot_state(answer):
    runner = fake_runner({"journalctl": "", "systemctl": "", "cryptsetup luksDump --dump-json-metadata": answer})
    section, errors = read_unlock(terra_cfg(), runner, LiveJournal(runner), efivars=None, key_file=HERE / "absent", profile_root=None, record_root=HERE)
    assert section["devices"] == [{"name": "sys-crypt", "device": "/dev/disk/by-partlabel/sys",
                                   "tpm_bound": "not_read", "key_slots": "not_read", "slots": None}]
    assert section["stage"] == "not_read"
    assert any("luksDump --dump-json-metadata /dev/disk/by-partlabel/sys" in e["operation"] and "key slots not read: " in e["message"] for e in errors)


def test_a_key_on_the_esp_is_never_secured():
    for sb, on_stick in (("enforcing", False), ("not_read", True)):
        stage, *_ = stage_of(sb, "present", [dev("sys-crypt", "bound")], units(), on_stick=on_stick)
        assert stage not in ("secured", "slots_secured")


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
