"""The status document: schema, texts, validation, atomic publication.

Every surface (console, page, e2e) reads the document this module writes;
nothing is shown that is not in it. The schema (status.schema.json) is the
source of truth; this module validates every document against it before the
file is published and never publishes an invalid one.
"""
from __future__ import annotations

import json
import logging
import os
import tempfile
from dataclasses import dataclass
from datetime import datetime, timezone
from pathlib import Path

from jsonschema import Draft202012Validator, FormatChecker

log = logging.getLogger("phylactery.status")

SCHEMA_VERSION = 1
DEFAULT_OUTPUT = Path("/run/phylactery/status.json")
PACKAGE_DIR = Path(__file__).resolve().parent
# Installed by the Nix package next to the module; a checkout has them one level up.
SCHEMA_PATHS = [PACKAGE_DIR / "status.schema.json", PACKAGE_DIR.parent / "schema" / "status.schema.json"]
TEXTS_PATHS = [PACKAGE_DIR / "texts.json", PACKAGE_DIR.parent / "texts.json"]


def _first_existing(paths: list[Path], what: str) -> Path:
    for p in paths:
        if p.is_file():
            return p
    raise FileNotFoundError(f"{what}: none of {[str(p) for p in paths]} exists")


def load_schema() -> dict:
    return json.loads(_first_existing(SCHEMA_PATHS, "status schema").read_text())


def load_texts() -> dict:
    return json.loads(_first_existing(TEXTS_PATHS, "status texts").read_text())


def now_iso() -> str:
    return datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def to_iso(dt: datetime | None) -> str | None:
    if dt is None:
        return None
    return dt.astimezone(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def from_iso(s: str) -> datetime:
    return datetime.strptime(s, "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=timezone.utc)


@dataclass
class ValidationFailure:
    path: str
    message: str

    def __str__(self) -> str:
        return f"/{self.path}: {self.message}"


class Validator:
    def __init__(self, schema: dict | None = None):
        self.schema = schema or load_schema()
        Draft202012Validator.check_schema(self.schema)
        self._v = Draft202012Validator(self.schema, format_checker=FormatChecker())

    def failures(self, doc: dict) -> list[ValidationFailure]:
        errors = sorted(self._v.iter_errors(doc), key=lambda e: list(e.absolute_path))
        return [ValidationFailure("/".join(map(str, e.absolute_path)), e.message) for e in errors]


def probe_failed_document(env: dict, host: dict, errors: list[dict]) -> dict:
    """A valid document saying the probe failed: what every surface shows when
    the real one did not validate. `errors` are {section, operation, message}."""
    not_read = {"ok": False, "error": "probe failed; see probe.errors"}
    return {
        "schema_version": SCHEMA_VERSION,
        "generated_at": now_iso(),
        "env": env,
        "host": host,
        "probe": {"state": "failed", "errors": errors},
        "unlock": {"read": not_read},
        "pools": {"read": not_read, "items": []},
        "snapshots": {"read": not_read, "items": []},
        "replication": {"read": not_read, "role": "none", "jobs": [], "received": []},
        "system": {"read": not_read},
    }


def write_atomic(doc: dict, output: Path = DEFAULT_OUTPUT) -> None:
    """Write `doc` next to `output` and rename over it, so a reader never sees a
    partial file. Two probes at once: the last rename wins and both documents
    were valid, so the reader is never worse off (the timer runs one instance;
    the console runs the probe in the same process as its loop)."""
    output.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp = tempfile.mkstemp(prefix=".status-", suffix=".json", dir=output.parent)
    try:
        with os.fdopen(fd, "w") as f:
            json.dump(doc, f, indent=1, sort_keys=False)
            f.write("\n")
            f.flush()
            os.fsync(f.fileno())
        os.chmod(tmp, 0o644)
        os.replace(tmp, output)
    except BaseException:
        try:
            os.unlink(tmp)
        except FileNotFoundError:
            pass
        raise


def publish(doc: dict, output: Path = DEFAULT_OUTPUT, validator: Validator | None = None) -> bool:
    """Validate and write. An invalid document is not written; instead a valid
    'probe failed' document carrying the validation errors is, and the failure
    is logged at error level with every failing path. Returns True when `doc`
    itself was published."""
    validator = validator or Validator()
    failures = validator.failures(doc)
    if not failures:
        write_atomic(doc, output)
        return True
    for f in failures:
        log.error("status document invalid, not published: %s", f)
    fallback = probe_failed_document(
        env=doc.get("env") if isinstance(doc.get("env"), dict) else {"kind": "installed"},
        host=doc.get("host") if isinstance(doc.get("host"), dict) else
             {"name": None, "role": None, "ip": None, "uptime_s": None, "generation": None},
        errors=[{"section": "document", "operation": "validate against status.schema.json", "message": str(f)}
                for f in failures[:20]],
    )
    fallback_failures = validator.failures(fallback)
    if fallback_failures:
        # The fallback is built from the probe's own env/host; if those are what
        # is invalid, drop them and publish the barest valid document.
        for f in fallback_failures:
            log.error("fallback status document invalid too (env/host dropped): %s", f)
        fallback = probe_failed_document(
            env={"kind": "installed"},
            host={"name": None, "role": None, "ip": None, "uptime_s": None, "generation": None},
            errors=fallback["probe"]["errors"],
        )
        assert not validator.failures(fallback), "bare probe-failed document does not validate: schema and document.py disagree"
    write_atomic(fallback, output)
    return False
