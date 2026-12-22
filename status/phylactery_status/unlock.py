"""The `unlock` section: where the box is in the install-enrollment lifecycle.

Same facts the console banner in modules/tpm-unlock.nix reads (Secure Boot and
setup-mode efivars, the key slots of each LUKS volume, the first-boot key on the
ESP, the booted profile) plus the two enrollment units' results, classified
into one `stage` so every surface says the same thing. `secured` needs exactly
the recovery slot and one TPM slot on every volume (docs/key-slots.md).
"""
from __future__ import annotations

import json
import logging
from pathlib import Path

from .config import ProbeConfig
from .run import Runner
from .systemd import LiveJournal, OfflineJournal

log = logging.getLogger("phylactery.status.unlock")

EFI_GUID = "8be4df61-93ca-11d2-aa0d-00e098032b8c"
EFIVARS = Path("/sys/firmware/efi/efivars")
UNITS = ("secureboot-enroll", "tpm-auto-enroll")


def read_efivar_byte(name: str, efivars: Path = EFIVARS) -> int | None:
    """Value byte of a boolean efivar (4-byte attribute header first), or None."""
    p = efivars / f"{name}-{EFI_GUID}"
    try:
        data = p.read_bytes()
    except FileNotFoundError:
        return None
    except OSError as e:
        log.warning("efivar %s not read: %s", p, e)
        return None
    return data[4] if len(data) >= 5 else None


def secure_boot_state(efivars: Path = EFIVARS) -> str:
    sb, setup = read_efivar_byte("SecureBoot", efivars), read_efivar_byte("SetupMode", efivars)
    if sb is None:
        return "not_read"
    if sb == 1:
        return "enforcing"
    return "off_setup_mode" if setup == 1 else "off_user_mode"


def classify_slots(metadata: dict) -> tuple[str, dict]:
    """(key_slots enum value, {"tpm": [...], "other": [...]}) from the LUKS2 header's
    JSON metadata. The header does not say what a slot's key is: a TPM slot is one a
    systemd-tpm2 token points to, the recovery slot is the one that is left. A token
    whose slot was killed keeps an empty or stale list; only existing slots count.
    modules/luks-slots.nix classifies the same way for the units and the banner."""
    existing = {int(n) for n in metadata["keyslots"]}
    tokens = (metadata.get("tokens") or {}).values()
    tpm = {int(n) for t in tokens if t["type"] == "systemd-tpm2" for n in t["keyslots"]} & existing
    other = existing - tpm
    if not tpm:
        state = "no_tpm"
    elif not other:
        state = "no_recovery"
    elif len(tpm) == 1 and len(other) == 1:
        state = "recovery_and_tpm"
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


def slots_stage(devices: list[dict]) -> str:
    """The stage of a box whose volumes are all bound and whose ESP key is gone: only
    recovery + TPM on every volume is `secured`. No recovery slot comes first: it can
    lose the data, an extra slot can only open it."""
    states = {d["key_slots"] for d in devices}
    if "no_recovery" in states:
        return "no_recovery_slot"
    if "extra_slot" in states:
        return "extra_key_slot"
    return "secured"


def stage_of(secure_boot: str, esp_key: str, devices: list[dict], profile: str | None, units: dict,
             on_stick: bool = False) -> tuple[str, str | None, str | None]:
    """Returns (stage, enroll_failure, bind_failure). `on_stick`: the firmware
    state was skipped on purpose (the stick's own boot is not the installed
    system's), so the stage is judged by tokens, key and the installed units."""
    if esp_key == "not_read" or any(d["key_slots"] == "not_read" for d in devices):
        # A fact the stage rests on was not read: say so, never conclude from a gap.
        return "not_read", None, None
    if secure_boot == "not_read" and not on_stick:
        return "not_read", None, None
    unbound = [d for d in devices if d["tpm_bound"] != "bound"]
    enroll, bind = units["secureboot-enroll"], units["tpm-auto-enroll"]
    if secure_boot == "not_read":
        if not unbound and esp_key == "absent":
            return slots_stage(devices), None, None
        if enroll["result"] == "failed":
            return "boot1_enroll_failed", classify_enroll_failure(enroll["last_line"]), None
        if bind["result"] == "failed":
            return "boot2_bind_incomplete", None, "unit_failed"
        return "boot1_keys_enrolled", None, None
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
    stage = slots_stage(devices)
    if stage == "secured" and profile == "firstboot":
        return "boot2_bound_reboot_pending", None, None
    return stage, None, None


def read_unlock(cfg: ProbeConfig, runner: Runner, journal: LiveJournal | OfflineJournal, *,
                efivars: Path | None, key_file: Path | None, profile_root: Path | None) -> tuple[dict, list[dict]]:
    """The section and the probe errors it produced. `efivars` None = do not read
    the machine's firmware state (the stick); `key_file` None = the ESP is not
    mounted, so the key's presence is not read; `profile_root` None = not booted."""
    errors: list[dict] = []
    sb = secure_boot_state(efivars) if efivars is not None else "not_read"
    if efivars is not None and sb == "not_read":
        errors.append({"section": "unlock", "operation": f"read {efivars}/SecureBoot-{EFI_GUID}",
                       "message": "not present or not readable: no UEFI firmware state (BIOS boot, or efivarfs not mounted)"})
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
    profile = booted_profile(profile_root) if profile_root is not None else None
    stage, enroll_failure, bind_failure = stage_of(sb, esp_key, devices, profile, units, on_stick=efivars is None)
    section = {"read": {"ok": True}, "stage": stage, "secure_boot": sb, "esp_key": esp_key, "devices": devices, "units": units}
    if enroll_failure:
        section["enroll_failure"] = enroll_failure
    if bind_failure:
        section["bind_failure"] = bind_failure
    return section, errors
