"""The `unlock` section: where the box is in the install-enrollment lifecycle.

Same facts the console banner in modules/tpm-unlock.nix reads (Secure Boot and
setup-mode efivars, the key slots of each LUKS volume, the first-boot key on the
ESP, the booted profile, the initrd's check of the volumes, whether the TPM slots open
at the next start, the record that the recovery passphrase was never on the ESP) plus the
two enrollment units' results, classified into one `stage` so every surface says the same
thing. `secured` needs exactly the recovery slot and one TPM slot on every volume, a boot
that checked every volume, slots that open at the next start, and that record
(docs/key-slots.md). The stick reads neither the firmware nor a boot, so it has stages of
its own and never says `secured`.
"""
from __future__ import annotations

import json
import logging
import ssl
from datetime import datetime, timezone
from pathlib import Path

from .config import ProbeConfig
from .run import Runner
from .systemd import LiveJournal, OfflineJournal

log = logging.getLogger("phylactery.status.unlock")

EFI_GUID = "8be4df61-93ca-11d2-aa0d-00e098032b8c"
DB_VAR = "db-d719b2cb-3d3a-4596-a3bc-dad00e67656f"
EFIVARS = Path("/sys/firmware/efi/efivars")
UNITS = ("secureboot-enroll", "tpm-auto-enroll")
PASSPHRASE_RECORD = Path("etc/phylactery/recovery-passphrase-never-on-esp")   # modules/tpm-unlock.nix, recordFile
VOLUME_CHECK = Path("run/phylactery/volume-check")   # written by modules/volume-check.nix
VOLUME_CHECK_STATES = ("checked", "not_recorded", "esp_not_mounted", "list_not_used", "disk_missing", "first_boot_profile",
                       "no_tpm", "checking", "enrolled_since")


def read_efivar_byte(name: str, efivars: Path = EFIVARS) -> tuple[int | None, str | None]:
    """(value byte of a boolean efivar, None), or (None, why there is no value)."""
    p = efivars / f"{name}-{EFI_GUID}"
    try:
        data = p.read_bytes()
    except FileNotFoundError:
        return None, "not there: no UEFI firmware state (BIOS boot, or efivarfs not mounted)"
    except OSError as e:
        log.warning("efivar %s not read: %s", p, e)
        return None, f"not read: {e}"
    if len(data) < 5:   # a 4-byte attribute header comes first
        return None, f"not read: {len(data)} bytes, expected 5"
    return data[4], None


def secure_boot_state(efivars: Path = EFIVARS) -> tuple[str, dict | None]:
    """The enum value and, for not_read, the probe error with the variable that is
    missing. off_setup_mode: the firmware has no platform key, so Secure Boot is off, at the latest from the
    next start on. SecureBoot goes on reading 1 until then, and SetupMode may go on reading 0, so neither
    decides that (setup_mode in modules/sb-rekey.py)."""
    values = []
    for name in ("SecureBoot", "SetupMode"):
        value, why = read_efivar_byte(name, efivars)
        if why:
            return "not_read", {"section": "unlock", "operation": f"read {efivars}/{name}-{EFI_GUID}",
                                "message": why + (f"; SecureBoot reads {values[0]}" if values else "")}
        values.append(value)
    pk = efivars / f"PK-{EFI_GUID}"
    try:
        platform_key = len(pk.read_bytes()) > 4   # after the attributes
    except FileNotFoundError:
        platform_key = False
    except OSError as e:
        log.warning("efivar %s not read: %s", pk, e)
        return "not_read", {"section": "unlock", "operation": f"read {pk}", "message": f"not read: {e}; SecureBoot reads {values[0]}"}
    if not platform_key:
        return "off_setup_mode", None
    return ("enforcing" if values[0] == 1 else "off_user_mode"), None


def read_passphrase_record(path: Path) -> tuple[str, str | None]:
    """Is there the record that the recovery passphrase was never on the ESP, and why it
    was not read. An install from before #13 left the passphrase there and has none."""
    try:
        path.stat()
    except FileNotFoundError:
        return "no_record", None
    except OSError as e:
        return "not_read", str(e)
    return "recorded", None


def classify_slots(metadata: dict) -> tuple[str, dict]:
    """(key_slots enum value, {"tpm": [...], "other": [...]}) from the LUKS2 header's
    JSON metadata. The header does not say what a slot's key is: a TPM slot is one a
    systemd-tpm2 token points to, the recovery slot is the one that is left, unless a
    token of another kind (FIDO2, PKCS#11) points to it. A token whose slot was killed
    keeps an empty or stale list; only existing slots count.
    not_in_order: the TPM slot's policy does not name PCR 15 (#12).
    modules/luks-slots.nix classifies the same way for the units and the banner."""
    existing = {int(n) for n in metadata["keyslots"]}
    tokens = [t for t in (metadata.get("tokens") or {}).values() if t["type"] == "systemd-tpm2" and t["keyslots"]]
    tpm = {int(n) for t in tokens for n in t["keyslots"]} & existing
    other = existing - tpm
    keyed = {int(n) for t in (metadata.get("tokens") or {}).values()
             if t["type"] not in ("systemd-tpm2", "systemd-recovery") for n in t["keyslots"]}
    if not tpm:
        state = "no_tpm"
    elif not other:
        state = "no_recovery"
    elif len(tpm) == 1 and len(other) == 1 and not other & keyed:
        state = "recovery_and_tpm" if all(15 in (t.get("tpm2-pcrs") or []) for t in tokens) else "not_in_order"
    else:
        state = "extra_slot"
    return state, {"tpm": sorted(tpm), "other": sorted(other)}


def read_device(name: str, device: str, runner: Runner) -> tuple[dict, str | None]:
    """One volume's row of the section, and why it was not read (or None)."""
    c = runner(["cryptsetup", "luksDump", "--dump-json-metadata", device], timeout=60)
    why = None if c.ok else c.describe()
    if c.ok:
        try:
            state, slots = classify_slots(json.loads(c.stdout))
            bound = "unbound" if state == "no_tpm" else "bound"
            return {"name": name, "device": device, "tpm_bound": bound, "key_slots": state, "slots": slots}, None
        except (ValueError, KeyError, TypeError, AttributeError) as e:
            why = f"LUKS2 metadata not understood: {e!r}"
    log.warning("key slots of %s (%s) not read: %s", name, device, why)
    return {"name": name, "device": device, "tpm_bound": "not_read", "key_slots": "not_read", "slots": None}, why


def booted_profile(root: Path = Path("/")) -> str | None:
    booted = (root / "run/booted-system")
    fb = root / "nix/var/nix/profiles/system/specialisation/firstboot"
    try:
        b = booted.resolve()
    except OSError:
        return None
    try:
        f = fb.resolve() if fb.exists() else None
    except OSError:
        f = None
    return "firstboot" if f is not None and b == f else "default"


def classify_enroll_failure(last_line: str | None) -> str:
    text = (last_line or "").lower()
    if "immutable" in text or "chattr" in text:
        return "efivars_immutable"
    if "setup mode" in text or "user mode" in text:
        return "not_setup_mode"
    return "unknown"


def read_volume_check(path: Path) -> tuple[dict, str | None]:
    """What the initrd wrote about its check of the volumes, and why it was not read."""
    try:
        text = path.read_text()
    except FileNotFoundError:
        return {"state": "no_record", "reason": None}, None
    except (OSError, UnicodeDecodeError) as e:
        return {"state": "not_read", "reason": None}, f"{e}"
    facts = dict(line.partition("=")[::2] for line in text.splitlines())
    if facts.get("state") not in VOLUME_CHECK_STATES:
        return {"state": "not_read", "reason": None}, f"state {facts.get('state')!r} is not one of {', '.join(VOLUME_CHECK_STATES)}"
    return {"state": facts["state"], "reason": facts.get("reason") or None}, None


def read_next_start(cfg: ProbeConfig, runner: Runner) -> tuple[dict, str | None]:
    """Does the TPM open every volume at the next start, and why it was not read. The answer
    is that of phylactery-volume-list slots: the volume list, this TPM and the present PCR 7."""
    c = runner(["phylactery-volume-list", "slots", *(f"{name}={cfg.devices[name]}" for name in cfg.unlock_order)], timeout=60)
    if not c.ok:
        return {"state": "not_read", "volumes": []}, c.describe()
    answer = dict(line.split() for line in c.stdout.splitlines() if len(line.split()) == 2)
    if list(answer) != cfg.unlock_order:
        return {"state": "not_read", "volumes": []}, f"phylactery-volume-list slots: not understood: {c.stdout!r}"
    shut = [name for name, state in answer.items() if state != "fits"]
    return {"state": "passphrase" if shut else "unattended", "volumes": shut}, None


def read_secure_boot_keys(cert: Path, efivars: Path | None, runner: Runner) -> tuple[dict, tuple[str, str] | None]:
    """When the present Secure Boot keys were made (the certificate's notBefore) and whether the
    firmware's db holds them; with it (operation, why) when one of the two was not read.
    being_replaced: <pki>/rekey is there, which phylactery-sb-rekey makes in its first run and removes at
    the end of its second; the banner and tpm-unlock-status look at the same directory."""
    c = runner(["openssl", "x509", "-noout", "-startdate", "-in", str(cert)], timeout=60)
    if not c.ok:
        return {"state": "not_read", "created": None}, (f"read {cert}", c.describe())
    try:
        made = datetime.strptime(c.stdout.strip().removeprefix("notBefore="), "%b %d %H:%M:%S %Y GMT").replace(tzinfo=timezone.utc)
        der = ssl.PEM_cert_to_DER_cert(cert.read_text())
    except (OSError, ValueError) as e:
        return {"state": "not_read", "created": None}, (f"read {cert}", f"not understood: {e}")
    created = made.strftime("%Y-%m-%dT%H:%M:%SZ")
    if (cert.parent.parent.parent / "rekey").exists():
        return {"state": "being_replaced", "created": created}, None
    if efivars is None:
        return {"state": "not_read", "created": created}, None
    try:
        held = der in (efivars / DB_VAR).read_bytes()
    except FileNotFoundError:
        held = False   # cleared: setup mode
    except OSError as e:
        return {"state": "not_read", "created": created}, (f"read {efivars / DB_VAR}", str(e))
    return {"state": "enrolled" if held else "not_enrolled", "created": created}, None


def is_signed(image: Path) -> bool:
    """Does a PE file carry a signature: the size in its certificate table's directory entry."""
    with image.open("rb") as f:
        head = f.read(4096)
    pe = int.from_bytes(head[60:64], "little")
    if head[:2] != b"MZ" or head[pe:pe + 4] != b"PE\0\0" or len(head) < pe + 176:
        raise ValueError(f"{image} is not a PE image")
    # The fifth data directory: at 112 of the optional header in PE32+ (magic 0x20b), at 96 in PE32.
    entry = pe + 24 + (112 if head[pe + 24:pe + 26] == b"\x0b\x02" else 96) + 4 * 8
    return int.from_bytes(head[entry + 4:entry + 8], "little") > 0


def count_signed_images(esp: Path) -> tuple[int | None, tuple[str, str] | None]:
    """How many boot entries on the ESP carry a signature, whosever: each may start this machine."""
    where = esp / "EFI/Linux"
    try:
        return sum(is_signed(p) for p in where.iterdir() if p.suffix.lower() == ".efi"), None
    except (OSError, ValueError) as e:
        return None, (f"count the signed images in {where}", str(e))


def slots_stage(devices: list[dict]) -> str:
    """The stage of a box whose volumes are all bound and whose ESP key is gone, as far
    as the key slots say: only recovery + TPM on every volume is `secured`. No recovery
    slot comes first: it can lose the data, the others can only open it."""
    states = {d["key_slots"] for d in devices}
    if "no_recovery" in states:
        return "no_recovery_slot"
    if "extra_slot" in states:
        return "extra_key_slot"
    if "not_in_order" in states:
        return "slots_not_in_order"
    return "secured"


def check_stage(volume_check: str) -> str:
    """The same box when its slots are right: did this boot check its volumes? The
    first-boot profile is the one the initrd recorded: the booted system compared with
    the present generation's misses the entry of an older one."""
    return {"checked": "secured", "not_read": "not_read", "enrolled_since": "enrolled_reboot_pending",
            "first_boot_profile": "boot2_bound_reboot_pending"}.get(volume_check, "volumes_not_checked")


def stage_of(secure_boot: str, esp_key: str, devices: list[dict], units: dict, volume_check: str = "checked",
             passphrase_record: str = "recorded", on_stick: bool = False, next_start: str = "unattended",
             secure_boot_keys: str = "enrolled") -> tuple[str, str | None, str | None]:
    """Returns (stage, enroll_failure, bind_failure). `on_stick`: the firmware
    state and the volume check were skipped on purpose (the stick's own boot is not
    the installed system's), so the stage is judged by tokens, key and the installed
    units, and is one that claims neither."""
    if esp_key == "not_read" or any(d["key_slots"] == "not_read" for d in devices):
        # A fact the stage rests on was not read: say so, never conclude from a gap.
        return "not_read", None, None
    if secure_boot == "not_read" and not on_stick:
        return "not_read", None, None
    unbound = [d for d in devices if d["tpm_bound"] != "bound"]
    enroll, bind = units["secureboot-enroll"], units["tpm-auto-enroll"]
    record_stage = {"recorded": "secured", "no_record": "passphrase_not_recorded", "not_read": "not_read"}[passphrase_record]
    if on_stick:
        if not unbound and esp_key == "absent":
            stage = slots_stage(devices)
            stage = record_stage if stage == "secured" else stage
            return ("slots_secured" if stage == "secured" else stage), None, None
        if enroll["result"] == "failed":
            return "enrollment_not_finished", classify_enroll_failure(enroll["last_line"]), None
        if bind["result"] == "failed":
            return "enrollment_not_finished", None, "unit_failed"
        return "enrollment_not_finished", None, None
    if secure_boot_keys == "being_replaced":
        # Before every other state: the tool knows its own next step, tpm-enroll among them.
        return "keys_being_replaced", None, None
    if secure_boot != "enforcing":
        if secure_boot == "off_setup_mode":
            return "boot1_enroll_failed", classify_enroll_failure(enroll["last_line"]), None
        return "boot1_keys_enrolled", None, None
    if unbound or esp_key == "present":
        if bind["result"] == "failed":
            return "boot2_bind_incomplete", None, "unit_failed"
        if bind["result"] == "not_run":
            return "boot2_bind_incomplete", None, "unit_not_run"
        return "boot2_bind_incomplete", None, "unknown"
    # not_compared: one of the other stages is why.
    start_stage = {"unattended": "secured", "passphrase": "next_start_passphrase", "not_compared": "secured", "not_read": "not_read"}[next_start]
    for stage in (slots_stage(devices), start_stage, check_stage(volume_check), record_stage):
        if stage != "secured":
            return stage, None, None
    return "secured", None, None


def read_unlock(cfg: ProbeConfig, runner: Runner, journal: LiveJournal | OfflineJournal, *,
                efivars: Path | None, key_file: Path | None, profile_root: Path | None, record_root: Path) -> tuple[dict, list[dict]]:
    """The section and the probe errors it produced. `efivars` None = do not read
    the machine's firmware state (the stick); `key_file` None = the ESP is not
    mounted, so the key's presence is not read; `profile_root` None = not booted, so
    neither a profile nor the volume check of a boot; `record_root` = the installed
    system's root, for the record about the recovery passphrase."""
    errors: list[dict] = []
    sb, why = secure_boot_state(efivars) if efivars is not None else ("not_read", None)
    if why:
        errors.append(why)
    record, why = read_passphrase_record(record_root / PASSPHRASE_RECORD)
    if why:
        errors.append({"section": "unlock", "operation": f"stat {record_root / PASSPHRASE_RECORD}", "message": why})
    if key_file is None:
        esp_key = "not_read"
        errors.append({"section": "unlock", "operation": f"stat {cfg.first_boot_key_file}",
                       "message": "the ESP is not mounted; whether the first-boot key is still on it is not read"})
    else:
        try:
            esp_key = "present" if key_file.is_file() else "absent"
        except OSError as e:
            esp_key = "not_read"
            errors.append({"section": "unlock", "operation": f"stat {key_file}", "message": str(e)})
    devices = []
    for name, dev in cfg.devices.items():
        d, why = read_device(name, dev, runner)
        if d["key_slots"] == "recovery_and_tpm" and esp_key != "absent":
            # The one slot besides the TPM's can be the first-boot key's: only trying the
            # file tells, which tpm-auto-enroll does.
            d["key_slots"] = "tpm_and_other"
        devices.append(d)
        if why:
            errors.append({"section": "unlock", "operation": f"cryptsetup luksDump --dump-json-metadata {dev}",
                           "message": f"key slots not read: {why}"})
    units = {}
    for u in UNITS:
        r = journal.unit(f"{u}.service")
        if r.error:
            errors.append({"section": "unlock", "operation": f"unit {u}", "message": r.error})
        units[u] = {"result": r.result, "last_line": r.last_line}
    check: dict = {"state": "not_read", "reason": None}
    if profile_root is not None:
        check, why = read_volume_check(profile_root / VOLUME_CHECK)
        if why:
            errors.append({"section": "unlock", "operation": f"read {profile_root / VOLUME_CHECK}", "message": why})
    if cfg.secure_boot_cert is None:
        keys, why_keys = {"state": "not_read", "created": None}, ("find the Secure Boot keys", "probe.json does not name their certificate: written before it did")
    else:
        keys, why_keys = read_secure_boot_keys(record_root / cfg.secure_boot_cert.lstrip("/"), efivars, runner)
    # Compared only where the answer decides the stage: before that there is no list yet, or
    # none that this boot took; while the keys are being replaced it can be signed with a key that the
    # firmware does not hold any more. One run reads every header once and asks the TPM twice.
    next_start: dict = {"state": "not_compared", "volumes": []}
    if (sb == "enforcing" and esp_key == "absent" and all(d["key_slots"] == "recovery_and_tpm" for d in devices)
            and keys["state"] != "being_replaced" and check["state"] in ("checked", "enrolled_since", "first_boot_profile")):
        next_start, why = read_next_start(cfg, runner)
        if why:
            errors.append({"section": "unlock", "operation": "compare the TPM slots with the volume list", "message": why})
    # Without the ESP the error above says why.
    images, why_images = count_signed_images(key_file.parent) if key_file is not None else (None, None)
    errors += [{"section": "unlock", "operation": w[0], "message": w[1]} for w in (why_keys, why_images) if w]
    stage, enroll_failure, bind_failure = stage_of(sb, esp_key, devices, units, check["state"], record,
                                                   on_stick=efivars is None, next_start=next_start["state"], secure_boot_keys=keys["state"])
    section = {"read": {"ok": True}, "stage": stage, "secure_boot": sb, "esp_key": esp_key,
               "volume_check": check, "next_start": next_start, "passphrase_record": record,
               "secure_boot_keys": keys, "signed_images": images, "devices": devices, "units": units}
    if enroll_failure:
        section["enroll_failure"] = enroll_failure
    if bind_failure:
        section["bind_failure"] = bind_failure
    return section, errors
