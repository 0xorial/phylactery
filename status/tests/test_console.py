"""The console renderer draws every fixture.

Wrong changes this catches: a renderer that raises on a state the schema
allows (a KeyError on a new enum value, a None formatted as 'None'); a stick
fixture whose menu does not match texts.json. The fixture rendering is the
gallery's text half; it is not compared to a golden file on purpose, since the
texts are meant to change under review.
"""
import json
import re
from pathlib import Path

import pytest

from phylactery_status.console import ago, render
from phylactery_status.document import from_iso, load_texts, probe_failed_document

ROOT = Path(__file__).resolve().parents[2]
FIXTURES = sorted((ROOT / "test/fixtures/status").glob("*.json"))
TEXTS = load_texts()


@pytest.mark.parametrize("path", FIXTURES, ids=lambda p: p.stem)
def test_renders_every_fixture_without_none_or_placeholder(path: Path):
    fx = json.loads(path.read_text())
    lines = render(fx["document"], TEXTS, from_iso(fx["fixture"]["now"]))
    text = "\n".join(lines)
    assert lines, "empty rendering"
    assert "None" not in text, text
    assert not re.search(r"\{'[a-z_]+': ", text), text   # a dict repr leaked into the screen
    env = fx["document"]["env"]
    if env["kind"] == "stick":
        assert "Operations" in text
        for i, op in enumerate(TEXTS["menus"][env["volumes"]], start=1):
            assert f"{i}) {TEXTS['enums']['op'][op]['text']}" in text
        assert "0 returns here" in text
    else:
        assert "Operations" not in text  # operations are stick-only


@pytest.mark.parametrize("at,expected", [
    ("2026-11-03T11:58:00Z", "2 min ago"), ("2026-11-03T12:00:00Z", "0 s ago"), ("2026-11-03T12:01:00Z", "0 s ago"),
    ("2026-11-03T12:01:01Z", "61 s in the future"), ("2026-11-20T13:30:03Z", "17.1 d in the future")])
def test_ago_has_no_negative_number(at, expected):
    assert ago(at, from_iso("2026-11-03T12:00:00Z")) == expected


def test_a_snapshot_later_than_the_clock_says_so_with_the_next_step():
    fx = json.loads((ROOT / "test/fixtures/status/installed-clock-behind.json").read_text())
    lines = render(fx["document"], TEXTS, from_iso(fx["fixture"]["now"]))
    ahead = TEXTS["enums"]["age"]["ahead"]
    for section in ("Snapshots", "Replication"):
        n = next(i for i, line in enumerate(lines) if line.startswith(section))
        assert "in the future" in lines[n] and ahead["text"] in lines[n], lines[n]
        assert TEXTS["glyphs"]["warn"] in lines[n] and TEXTS["glyphs"]["ok"] not in lines[n], lines[n]
        assert ahead["next"] in lines[n + 1], lines[n + 1]


def test_stage_texts_appear_in_rendering():
    fx = json.loads((ROOT / "test/fixtures/status/installed-boot1-efivars.json").read_text())
    text = "\n".join(render(fx["document"], TEXTS, from_iso(fx["fixture"]["now"])))
    assert TEXTS["enums"]["stage"]["boot1_enroll_failed"]["text"] in text
    assert "chattr -i" in text  # the remedy for efivars_immutable is on the screen


def test_stick_names_the_next_step_and_whose_commands_it_shows():
    fx = json.loads((ROOT / "test/fixtures/status/stick-not-enrolled.json").read_text())
    text = "\n".join(render(fx["document"], TEXTS, from_iso(fx["fixture"]["now"])))
    after = text[text.index(TEXTS["enums"]["stage"]["enrollment_not_finished"]["next"]):]
    assert "journalctl -b -u tpm-auto-enroll" in after[after.index("Then, in the installed system:"):]


def test_probe_failed_document_renders():
    doc = probe_failed_document({"kind": "installed"}, {"name": "x", "role": "terra", "ip": None, "uptime_s": None, "generation": None},
                                [{"section": "document", "operation": "validate", "message": "/pools: boom"}])
    text = "\n".join(render(doc, TEXTS))
    assert TEXTS["enums"]["probe_state"]["failed"]["text"] in text
    assert "/pools: boom" in text
