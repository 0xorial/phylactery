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

from phylactery_status.console import render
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
