"""Entry points.

phylactery-status   the probe: read the facts, publish /run/phylactery/status.json
                    (installed systems, from a systemd timer). Exit 0 when the
                    document was published as read, 1 when a probe-failed
                    document had to be published instead, 2 on a config error.
phylactery          the console: on the stick, the operator loop (stick.py); on
                    an installed system, the current document rendered as text
                    (what the stick shows, over SSH).
"""
from __future__ import annotations

import argparse
import json
import logging
import logging.handlers
import os
import sys
from pathlib import Path

from . import config as config_mod
from . import document as doc_mod
from .console import render
from .probe import installed_document

log = logging.getLogger("phylactery.status")


def setup_logging(to_journal: bool) -> None:
    root = logging.getLogger()
    root.setLevel(logging.INFO)
    fmt = logging.Formatter("%(name)s: %(levelname)s: %(message)s")
    h = logging.StreamHandler(sys.stderr)
    h.setFormatter(fmt)
    root.addHandler(h)
    if to_journal and os.path.exists("/dev/log"):
        try:
            sl = logging.handlers.SysLogHandler(address="/dev/log")
            sl.setFormatter(logging.Formatter("phylactery: %(name)s: %(levelname)s: %(message)s"))
            root.addHandler(sl)
        except OSError as e:
            log.warning("journal logging unavailable: %s", e)


def status_main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(prog="phylactery-status", description="Write the Phylactery status document.")
    ap.add_argument("--config", type=Path, default=config_mod.DEFAULT_PATH)
    ap.add_argument("--output", type=Path, default=doc_mod.DEFAULT_OUTPUT)
    ap.add_argument("--print", action="store_true", help="also print the console rendering")
    ap.add_argument("--stdout", action="store_true", help="write the document to stdout instead of --output")
    args = ap.parse_args(argv)
    setup_logging(to_journal=False)  # the timer's unit captures stderr into the journal
    try:
        cfg = config_mod.load(args.config)
    except config_mod.ConfigError as e:
        log.error("config: %s", e)
        return 2
    doc = installed_document(cfg)
    validator = doc_mod.Validator()
    if args.stdout:
        failures = validator.failures(doc)
        for f in failures:
            log.error("status document invalid: %s", f)
        json.dump(doc, sys.stdout, indent=1)
        sys.stdout.write("\n")
        return 0 if not failures else 1
    published = doc_mod.publish(doc, args.output, validator)
    if args.print:
        shown = doc if published else json.loads(args.output.read_text())
        print("\n".join(render(shown, doc_mod.load_texts())))
    if doc["probe"]["state"] != "ok":
        for e in doc["probe"]["errors"]:
            log.warning("probe: %s: %s: %s", e["section"], e["operation"], e["message"])
    return 0 if published else 1


def console_main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(prog="phylactery", description="Phylactery operator console.")
    ap.add_argument("--document", type=Path, default=doc_mod.DEFAULT_OUTPUT, help="installed system: the document to show")
    ap.add_argument("--stick", action="store_true", help="run the stick's operator loop (the ISO's tty1 does this)")
    ap.add_argument("--fixture", type=Path, help="render a fixture file instead of a live document")
    args = ap.parse_args(argv)
    setup_logging(to_journal=args.stick)
    texts = doc_mod.load_texts()
    if args.fixture:
        fx = json.loads(args.fixture.read_text())
        doc = fx["document"] if "document" in fx else fx
        now = doc_mod.from_iso(fx["fixture"]["now"]) if "fixture" in fx and fx["fixture"].get("now") else None
        print("\n".join(render(doc, texts, now)))
        return 0
    if args.stick:
        from .stick import main_loop
        return main_loop()
    try:
        doc = json.loads(args.document.read_text())
    except FileNotFoundError:
        log.error("no status document at %s: the timer phylactery-status has not written one yet (systemctl status phylactery-status.timer)", args.document)
        return 1
    except (OSError, json.JSONDecodeError) as e:
        log.error("status document %s not readable: %s", args.document, e)
        return 1
    failures = doc_mod.Validator().failures(doc)
    if failures:
        for f in failures:
            log.error("status document %s does not match schema %d: %s", args.document, doc_mod.SCHEMA_VERSION, f)
        return 1
    print("\n".join(render(doc, texts)))
    return 0
