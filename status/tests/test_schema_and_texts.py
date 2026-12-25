"""The contract between the probe, the fixtures and the two renderers.

Wrong changes these catch, none of which another test catches:
- a probe or a hand-written fixture emits a field or an enum value the schema
  does not define (the Svelte page would then show nothing for it);
- an enum value is added to the schema and no text is written for it (the
  page's text function would fall through), or a text names a value that no
  longer exists (dead text nobody reviews);
- a menu offers an operation the enum does not know;
- a schema enum value has no fixture, so no renderer ever drew it and nobody
  reviewed its text in the gallery (the state walk the UI rule demands);
- a hand-written fixture states an age that its own dates do not have (#30).
"""
import json
from pathlib import Path

import pytest
from jsonschema import Draft202012Validator, FormatChecker

from phylactery_status.config import INTERVALS_S
from phylactery_status.document import from_iso
from phylactery_status.zfs import age_of

ROOT = Path(__file__).resolve().parents[2]
SCHEMA = json.loads((ROOT / "status/schema/status.schema.json").read_text())
TEXTS = json.loads((ROOT / "status/texts.json").read_text())
FIXTURE_FILES = sorted((ROOT / "test/fixtures/status").glob("*.json"))

# Enum values that no fixture needs to carry: they describe absences the
# fixtures cannot show without a dedicated state, listed here on purpose with
# the reason, so the coverage test stays honest about what it skips.
NOT_IN_FIXTURES = {
    "age": {"not_read"},              # a section not read carries no items at all
    "run_result": {"not_read"},       # same
    "passphrase_record": {"not_read"},  # one word on the line of no_record; the stage is the drawn not_read
    "secure_boot": {"off_user_mode"}, # firmware off+user mode: an install the guard refuses
    "vdev_kind": {"raidz", "other"},  # no raidz host exists yet (#1 is mirrors)
    "vdev_state": {"OFFLINE", "UNAVAIL", "REMOVED"},
    "pool_state": {"FAULTED", "SUSPENDED", "UNAVAIL", "not_imported"},
    "scrub_state": {"canceled"},
    "unit_result": set(),
    "probe_state": {"failed"},        # written by document.py, tested there
    "verify_result": {"did_not_fit", "restore_failed", "no_files", "incomplete"},   # the layout of differs with other words
    "bind_failure": {"unknown"},
    "enroll_failure": {"not_setup_mode", "unknown"},
    "next_start": {"not_read"},       # the stage is the drawn not_read
    "stage": {"boot1_keys_enrolled"},
    # the page of list_not_used with another word
    "volume_check": {"no_tpm", "esp_not_mounted", "disk_missing", "checking"},
    "volumes": {"open_failed"},
}


def enum_defs() -> dict[str, list[str]]:
    return {k[len("enum_"):]: v["enum"] for k, v in SCHEMA["$defs"].items() if k.startswith("enum_")}


def test_schema_is_valid_2020_12():
    Draft202012Validator.check_schema(SCHEMA)


def test_every_enum_has_texts_and_no_text_is_dead():
    enums = enum_defs()
    assert set(TEXTS["enums"]) == set(enums), (
        f"texts.json enums {sorted(set(TEXTS['enums']) ^ set(enums))} differ from the schema's enum_* defs")
    for name, values in enums.items():
        texts = TEXTS["enums"][name]
        assert set(texts) == set(values), f"{name}: texts {sorted(set(texts) ^ set(values))} do not match the schema"
        for value, t in texts.items():
            assert set(t) - {"word"} == {"glyph", "text", "next"}, f"{name}.{value}: keys {sorted(t)}"
            assert t["glyph"] in (None, "ok", "warn", "bad", "none"), f"{name}.{value}: glyph {t['glyph']!r}"
            assert isinstance(t["text"], str) and t["text"], f"{name}.{value}: empty text"


def test_not_read_is_said_of_nothing_that_was_read():
    """The page puts the glyph's word in front of these three, and that of `none` is
    "Not read": a value with this glyph that was read needs a word of its own."""
    for name in ("stage", "age", "run_result"):
        for value, t in TEXTS["enums"][name].items():
            if t["glyph"] == "none" and value != "not_read":
                assert t.get("word"), f"{name}.{value}: the page would say {TEXTS['words']['none']!r}"


def test_menus_name_known_operations_for_every_volume_state():
    enums = enum_defs()
    assert set(TEXTS["menus"]) == set(enums["volumes"])
    for state, ops in TEXTS["menus"].items():
        assert ops, f"{state}: empty menu"
        unknown = set(ops) - set(enums["op"])
        assert not unknown, f"{state}: menu names unknown operations {sorted(unknown)}"


@pytest.mark.parametrize("path", FIXTURE_FILES, ids=lambda p: p.stem)
def test_fixture_validates(path: Path):
    fixture = json.loads(path.read_text())
    assert set(fixture) == {"fixture", "document"}, f"{path.name}: top-level keys {sorted(fixture)}"
    meta = fixture["fixture"]
    assert meta["origin"] in ("captured", "synthetic"), f"{path.name}: origin {meta['origin']!r}"
    assert meta["id"] == path.stem
    validator = Draft202012Validator(SCHEMA, format_checker=FormatChecker())
    errors = sorted(validator.iter_errors(fixture["document"]), key=lambda e: list(e.absolute_path))
    assert not errors, "\n".join(f"/{'/'.join(map(str, e.absolute_path))}: {e.message}" for e in errors)


@pytest.mark.parametrize("path", FIXTURE_FILES, ids=lambda p: p.stem)
def test_fixture_states_the_ages_its_dates_have(path: Path):
    doc = json.loads(path.read_text())["document"]
    now, replication = from_iso(doc["generated_at"]), doc["replication"]
    items = doc["snapshots"].get("items", []) + replication.get("received", []) + replication.get("jobs", [])
    for i in items:
        at = i["last_run_at"] if "last_run_at" in i else i["latest_at"]
        want = age_of(from_iso(at) if at else None, INTERVALS_S[i["expected_every"]], now)
        assert i["age"] in (want, "not_read"), f"{i['dataset']}: {at}, {i['expected_every']}, probed {doc['generated_at']}"
    built = (doc["host"]["generation"] or {}).get("built")   # null where the system does not record it
    assert not built or from_iso(built) <= now, "the system is built after the probe"


def _collect_enum_values(node, path: str, found: dict[str, set[str]]):
    """Walk a document; record which enum value appears at each enum-typed key."""
    keys = ENUM_KEYS
    if isinstance(node, dict):
        for k, v in node.items():
            if k in keys and isinstance(v, str):
                found.setdefault(keys[k], set()).add(v)
            _collect_enum_values(v, f"{path}/{k}", found)
    elif isinstance(node, list):
        for i, v in enumerate(node):
            _collect_enum_values(v, f"{path}/{i}", found)


# document key -> enum name (the schema says which key carries which enum)
ENUM_KEYS = {
    "kind": "env_kind", "volumes": "volumes", "role": "role", "host_guess": "role", "stage": "stage",
    "enroll_failure": "enroll_failure", "bind_failure": "bind_failure", "secure_boot": "secure_boot",
    "esp_key": "esp_key", "passphrase_record": "passphrase_record", "profile": "profile", "tpm_bound": "tpm_bound", "key_slots": "key_slots", "result": "unit_result",
    "state": None, "age": "age", "last_result": "run_result", "source": "result_source",
}


def test_every_enum_value_has_a_fixture_or_a_stated_reason():
    found: dict[str, set[str]] = {}
    for path in FIXTURE_FILES:
        doc = json.loads(path.read_text())["document"]
        _collect_enum_values(doc, "", found)
        # keys named `state`, `kind` and `result` mean different enums per section
        found.setdefault("probe_state", set()).add(doc["probe"]["state"])
        for pool in doc["pools"].get("items", []):
            found.setdefault("pool_state", set()).add(pool["state"])
            found.setdefault("scrub_state", set()).add(pool["scrub"]["state"])
            for vdev in pool["vdevs"]:
                found.setdefault("vdev_state", set()).add(vdev["state"])
                found.setdefault("vdev_kind", set()).add(vdev["kind"])
        found.setdefault("replication_role", set()).add(doc["replication"]["role"])
        found.setdefault("volume_check", set()).add(doc["unlock"].get("volume_check", {}).get("state"))
        found.setdefault("next_start", set()).add(doc["unlock"].get("next_start", {}).get("state"))
        found.setdefault("secure_boot_keys", set()).add(doc["unlock"].get("secure_boot_keys", {}).get("state"))
        if "verify_backups" in doc:
            found.setdefault("verify_result", set()).add(doc["verify_backups"]["result"])
        if doc["env"]["kind"] == "stick":
            for op in TEXTS["menus"][doc["env"]["volumes"]]:
                found.setdefault("op", set()).add(op)
    missing = {}
    for name, values in enum_defs().items():
        gap = set(values) - found.get(name, set()) - NOT_IN_FIXTURES.get(name, set())
        if gap:
            missing[name] = sorted(gap)
    assert not missing, f"enum values no fixture shows (add a fixture or a reason in NOT_IN_FIXTURES): {missing}"
    stale = {n: sorted(v & found.get(n, set())) for n, v in NOT_IN_FIXTURES.items() if v & found.get(n, set())}
    assert not stale, f"NOT_IN_FIXTURES lists values a fixture now shows; remove them: {stale}"
