"""The `unlock` section: where the box is in the install-enrollment lifecycle.

Same facts the console banner in modules/tpm-unlock.nix reads (Secure Boot and
setup-mode efivars, TPM tokens on each LUKS volume, the first-boot key on the
ESP, the booted profile) plus the two enrollment units' results, classified
into one `stage` so every surface says the same thing.
"""
from __future__ import annotations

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


def tpm_bound(device: str, runner: Runner) -> str:
    c = runner(["cryptsetup", "luksDump", device], timeout=60)
    if not c.ok:
        log.warning("TPM token of %s not read: %s", device, c.describe())
        return "not_read"
    return "bound" if "systemd-tpm2" in c.stdout else "unbound"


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


def stage_of(secure_boot: str, esp_key: str, devices: list[dict], profile: str | None, units: dict,
             on_stick: bool = False) -> tuple[str, str | None, str | None]:
    """Returns (stage, enroll_failure, bind_failure). `on_stick`: the firmware
    state was skipped on purpose (the stick's own boot is not the installed
    system's), so the stage is judged by tokens, key and the installed units."""
    if esp_key == "not_read" or any(d["tpm_bound"] == "not_read" for d in devices):
        # A fact the stage rests on was not read: say so, never conclude from a gap.
        return "not_read", None, None
    if secure_boot == "not_read" and not on_stick:
        return "not_read", None, None
    unbound = [d for d in devices if d["tpm_bound"] != "bound"]
    enroll, bind = units["secureboot-enroll"], units["tpm-auto-enroll"]
    if secure_boot == "not_read":
        if not unbound and esp_key == "absent":
            return "secured", None, None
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
    if profile == "firstboot":
        return "boot2_bound_reboot_pending", None, None
    return "secured", None, None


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
    devices = [{"name": name, "device": dev, "tpm_bound": tpm_bound(dev, runner)} for name, dev in cfg.devices.items()]
    for d in devices:
        if d["tpm_bound"] == "not_read":
            errors.append({"section": "unlock", "operation": f"cryptsetup luksDump {d['device']}", "message": "token not read"})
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
