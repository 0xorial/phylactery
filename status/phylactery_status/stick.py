"""The stick's operator console: scan, unlock read-only, operations, loop.

Runs as root on the ISO's tty1 (bootstrap/iso.nix). Nothing here writes to
the machine's disks: volumes are opened read-only, pools imported read-only,
the sys volume mounted read-only. The only operation that writes is Install,
which hands over to the installer and asks for the disk's name first when an
install is already on it.
"""
from __future__ import annotations

import json
import logging
import os
import subprocess
import sys
from datetime import datetime, timezone
from getpass import getpass
from pathlib import Path

from . import config as config_mod
from . import document as doc_mod
from . import run as run_mod
from .console import render
from .probe import StickState, stick_document
from .run import Runner
from .system import in_root, primary_ip

log = logging.getLogger("phylactery.stick")

import re

# Phylactery partition labels: sys, data1, data2, store (hosts/*/disko.nix) and
# the mirrored two-disk layout of #1 (sys1, sys2, bulk1, bulk2, as terra runs it).
LABEL_RE = re.compile(r"^(sys|store|sys[12]|data[12]|bulk[12])$")
MOUNT_ROOT = Path("/mnt/phylactery")
UNLOCK_TIMEOUT_S = 240   # argon2id on a slow CPU can take tens of seconds per volume
IMPORT_TIMEOUT_S = 180


def scan(runner: Runner) -> StickState:
    ip = primary_ip(runner)
    ls = runner(["lsblk", "-J", "-b", "-o", "NAME,PATH,TYPE,SIZE,MODEL,PARTLABEL,PKNAME,FSTYPE"], timeout=30)
    if not ls.ok:
        log.error("disks not listed: %s", ls.describe())
        return StickState(ip, "none_found", None, False, [], [], extra_errors=[{"section": "env", "operation": " ".join(ls.argv), "message": ls.describe()}])
    try:
        devs = json.loads(ls.stdout)["blockdevices"]
    except (json.JSONDecodeError, KeyError) as e:
        log.error("lsblk output not understood: %s", e)
        return StickState(ip, "none_found", None, False, [], [], extra_errors=[{"section": "env", "operation": "lsblk -J", "message": str(e)}])
    boot = runner(["findmnt", "-n", "-o", "SOURCE", "/iso"], timeout=10)
    boot_src = boot.stdout.strip() if boot.ok else ""
    disks, volumes, labels = [], [], set()
    for d in devs:
        if d.get("type") != "disk":
            continue
        parts = d.get("children") or []
        plabels = [p.get("partlabel") for p in parts if p.get("partlabel")]
        is_boot = bool(boot_src) and (boot_src == d.get("path") or any(p.get("path") == boot_src for p in parts))
        disks.append({"dev": d.get("name", "?"), "model": (d.get("model") or "").strip() or "unknown model",
                      "size_b": d.get("size"), "partlabels": plabels, "is_boot_medium": is_boot})
        for p in parts:
            lab = p.get("partlabel")
            if lab and LABEL_RE.match(lab) and p.get("fstype") == "crypto_LUKS":
                labels.add(lab)
                u = runner(["cryptsetup", "luksUUID", p["path"]], timeout=30)
                volumes.append({"name": f"{lab}-crypt", "device": f"/dev/disk/by-partlabel/{lab}", "luks_uuid": u.stdout.strip() if u.ok else None})
    guess = "luna" if "store" in labels else "terra" if any(l.startswith("sys") for l in labels) else None
    return StickState(ip, "locked" if volumes else "none_found", guess, bool(volumes), disks, volumes)


def unlock(state: StickState, passphrase: str, runner: Runner) -> None:
    state.passphrase_attempts += 1
    for v in state.volumes_found:
        if Path("/dev/mapper", v["name"]).exists():
            continue
        c = runner(["cryptsetup", "open", "--readonly", "--key-file=-", v["device"], v["name"]], timeout=UNLOCK_TIMEOUT_S, stdin=passphrase)
        if not c.ok:
            state.volumes = "passphrase_refused"
            state.passphrase_error = c.describe()
            log.warning("unlock of %s refused: %s", v["name"], c.describe())
            return
    state.passphrase_error = None
    state.opened_at = datetime.now(timezone.utc)
    # Pools first (the installed root may be a dataset of a `sys` pool), then the
    # sys volume for the installed system's /etc/phylactery/probe.json and
    # journal, then whatever pools that config names on top.
    failed = import_pools(state, importable_pools(runner), runner)
    sys_mount = MOUNT_ROOT / "sys"
    sys_mount.mkdir(parents=True, exist_ok=True)
    if not os.path.ismount(sys_mount):
        if Path("/dev/mapper/sys-crypt").exists():
            m = runner(["mount", "-o", "ro", "/dev/mapper/sys-crypt", str(sys_mount)], timeout=60)
            if not m.ok and "journal" in (m.stderr or ""):
                # The box was not shut down cleanly: ext4 wants to replay its journal,
                # which a read-only LUKS mapping forbids. noload reads it as it lies.
                log.warning("sys volume needs journal replay (%s); mounting with noload", m.describe())
                m = runner(["mount", "-o", "ro,noload", "/dev/mapper/sys-crypt", str(sys_mount)], timeout=60)
                if m.ok:
                    state.extra_errors.append({"section": "config", "operation": "mount -o ro /dev/mapper/sys-crypt",
                                               "message": "the installed system was not shut down cleanly; its files are read "
                                                          "without journal replay (mount -o noload) and may be stale"})
        else:   # the mirrored layout: root is the dataset sys/root (terra-config:site/disk-layout.nix)
            m = runner(["mount", "-t", "zfs", "-o", "ro,zfsutil", "sys/root", str(sys_mount)], timeout=60)
        if not m.ok:
            state.extra_errors.append({"section": "config", "operation": " ".join(m.argv), "message": m.describe()})
            log.error("sys volume not mounted: %s", m.describe())
    if os.path.ismount(sys_mount):
        state.sys_mount = sys_mount
        state.esp_mounted = mount_esp(state, runner, sys_mount)
        try:
            # in_root: /etc/phylactery/probe.json is an absolute link into the
            # installed system's /nix/store, not the stick's.
            state.cfg = config_mod.load(in_root(sys_mount, "etc/phylactery/probe.json"))
        except (config_mod.ConfigError, OSError) as e:
            state.config_error = str(e)
            log.error("installed probe.json: %s", e)
    if state.cfg:
        failed += import_pools(state, state.cfg.pools, runner)
    state.volumes = "open_failed" if failed else "opened_readonly"


def mount_esp(state: StickState, runner: Runner, sys_mount: Path) -> bool:
    """Mount the install's ESP read-only at <sys_mount>/boot, where the first-boot
    key (tpm-unlock.firstBootKeyFile) lives; disko labels it `disk-<disk>-ESP`."""
    boot = sys_mount / "boot"
    if os.path.ismount(boot):
        return True
    ls = runner(["lsblk", "-J", "-o", "PATH,FSTYPE,PARTLABEL"], timeout=30)
    esps = []
    if ls.ok:
        try:
            for d in json.loads(ls.stdout)["blockdevices"]:
                for p in [d] + (d.get("children") or []):
                    if p.get("fstype") == "vfat" and re.search(r"ESP$", p.get("partlabel") or ""):
                        esps.append(p["path"])
        except (json.JSONDecodeError, KeyError) as e:
            ls.stderr = f"lsblk output not understood: {e}"
    if not esps:
        why = ls.describe() if not ls.ok or ls.stderr else "no vfat partition labelled *ESP on these disks"
        state.extra_errors.append({"section": "unlock", "operation": "find the ESP (lsblk -J -o PATH,FSTYPE,PARTLABEL)", "message": why})
        log.error("ESP not found: %s", why)
        return False
    m = runner(["mount", "-o", "ro", sorted(esps)[0], str(boot)], timeout=60)
    if not m.ok:
        state.extra_errors.append({"section": "unlock", "operation": " ".join(m.argv), "message": m.describe()})
        log.error("ESP not mounted: %s", m.describe())
        return False
    return True


def import_pools(state: StickState, pools: list[str], runner: Runner) -> list[str]:
    """Import each pool read-only unless already imported; returns the ones that failed."""
    failed = []
    for pool in pools:
        if runner(["zpool", "list", "-H", "-o", "name", pool], timeout=30).ok:
            continue
        c = runner(["zpool", "import", "-o", "readonly=on", "-N", "-f", "-d", "/dev/mapper", pool], timeout=IMPORT_TIMEOUT_S)
        if not c.ok:
            failed.append(pool)
            state.extra_errors.append({"section": "pools", "operation": " ".join(c.argv), "message": c.describe()})
            log.error("pool %s not imported read-only: %s", pool, c.describe())
    return failed


def importable_pools(runner: Runner) -> list[str]:
    c = runner(["zpool", "import", "-d", "/dev/mapper"], timeout=IMPORT_TIMEOUT_S)
    names = [line.split(":", 1)[1].strip() for line in c.stdout.splitlines() if line.strip().startswith("pool:")]
    if not c.ok and not names:
        log.warning("importable pools not listed: %s", c.describe())
    return names


def publish(state: StickState, runner: Runner) -> dict:
    doc = stick_document(state, runner)
    doc_mod.publish(doc)
    return doc


def _clear() -> None:
    sys.stdout.write("\033[2J\033[H")


def op_install(state: StickState) -> None:
    if state.install_found:
        targets = [d["dev"] for d in state.disks if any(LABEL_RE.match(l) for l in d["partlabels"])]
        print(f"These disks carry a Phylactery install: {', '.join(targets)}. The installer asks what to do with each disk you choose in it.")
        typed = input("Type one of those disk names to continue, or Enter to go back: ").strip()
        if typed not in targets:
            print("Not continuing.")
            return
    print("Handing over to the installer. It returns here when it exits.")
    rc = subprocess.call(["installer"])  # bootstrap/installer.sh on the ISO's PATH
    if rc != 0:
        log.error("installer exited with %d", rc)
        print(f"The installer exited with code {rc}. Its output is above.")
    input("Enter to return to the console.")


def op_shell() -> None:
    print("Root shell. `exit` returns to the console.")
    print("After `zpool import` here, before the reboot: zpool export -a. The installed system refuses a pool that was not exported.")
    rc = subprocess.call(["bash", "-l"])
    if rc != 0:
        log.info("shell exited with %d", rc)


def op_verify(state: StickState, runner: Runner) -> None:
    from .verify import choose_snapshot, verify_snapshot
    snap = choose_snapshot(state, runner, input)
    if snap is None:
        return
    print(f"Restoring {snap} into a RAM pool and comparing every file. This can take minutes.")
    state.verify_backups = verify_snapshot(snap, runner, progress=lambda m: print(m))
    r = state.verify_backups
    print(f"{r['result']}: {r['files']} files, {r['equal']} equal, {r['differ']} differ, {r['seconds']:.0f} s")
    input("Enter to return to the console.")


def main_loop(runner: Runner = run_mod.run) -> int:
    texts = doc_mod.load_texts()
    state = scan(runner)
    while True:
        doc = publish(state, runner)
        _clear()
        print("\n".join(render(doc, texts)))
        try:
            choice = input("> ").strip()
        except EOFError:
            return 0
        menu = texts["menus"][state.volumes]
        if choice in ("", "0"):
            continue
        if not choice.isdigit() or not 1 <= int(choice) <= len(menu):
            print(f"Type a number from 1 to {len(menu)}.")
            input("Enter to continue.")
            continue
        op = menu[int(choice) - 1]
        if op == "unlock":
            pw = getpass("Recovery passphrase (not echoed): ")
            if pw:
                unlock(state, pw, runner)
        elif op == "install":
            op_install(state)
            state = scan(runner)
        elif op == "verify_backups":
            op_verify(state, runner)
        elif op == "shell":
            op_shell()
            state_after = scan(runner)
            state_after.passphrase_attempts, state_after.opened_at = state.passphrase_attempts, state.opened_at
            if state.volumes in ("opened_readonly", "open_failed") and Path("/dev/mapper/sys-crypt").exists():
                state_after.volumes, state_after.sys_mount, state_after.cfg = state.volumes, state.sys_mount, state.cfg
                state_after.esp_mounted = state.esp_mounted
            state = state_after
        elif op == "reboot":
            subprocess.call(["systemctl", "reboot"])
            return 0
        else:
            log.error("menu offered an operation the console does not implement: %s", op)
            input("Enter to continue.")
