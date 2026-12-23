import base64
import json
import os
import re
import shutil
import time
from pathlib import Path

VOLUMES, ROOT, DATA, POOL = LAYOUT["volumes"], LAYOUT["root"], LAYOUT["data"], LAYOUT["pool"]
ONLY = LAYOUT["only"]   # names of cases; None: all of this layout
KDF = "--pbkdf pbkdf2 --pbkdf-force-iterations 1000"
RECOVERY, EVIL = "recovery-pass", "evil-pass"
STOP = "THE BOOT STOPS HERE"
PROMPT = "PASSPHRASE PROMPT"
# systemd's emergency mode with a locked root account, where Enter starts the boot again.
LOCKED = r"emergency mode|root account is locked|Press Enter to continue"
STATE = "sed -n s/^state=//p /run/phylactery/volume-check"
failures: list[str] = []
cases = []   # (name, what happens, is it an attack?, function), in the order they run


def case(name, what, attack=True, when=True):
    """Adds the function below it to the cases of this layout, unless `when` is false."""
    def add(f):
        if when:
            cases.append((name, what, attack, f))
        return f
    return add


class NoEnd(Exception):
    """A boot that showed none of the expected texts in time; args: message, console."""


# ---- the two systems ----

def hostname():
    machine.wait_for_unit("multi-user.target")
    return machine.succeed("cat /proc/sys/kernel/hostname").strip()


def start_attacker_os():
    """Its own root is empty after every boot; what it keeps is on the partition `attic`."""
    machine.start()
    t.assertEqual(hostname(), "machine")
    machine.succeed("mkdir -p /attic && mount /dev/disk/by-partlabel/attic /attic")


def next_boot_is_target():
    out = machine.succeed("efibootmgr")
    entry = re.search(r"^Boot([0-9A-F]{4})\*? target\b", out, re.M)
    if entry is None:
        machine.succeed(r"efibootmgr -q -C -d /dev/vdb -p 1 -L target -l '\EFI\systemd\systemd-bootx64.efi'")
        entry = re.search(r"^Boot([0-9A-F]{4})\*? target\b", machine.succeed("efibootmgr"), re.M)
    assert entry, out
    machine.succeed(f"efibootmgr -q -n {entry.group(1)}")


def with_esp(command):
    """Runs a command in the target's ESP."""
    machine.succeed("mkdir -p /esp && mount /dev/disk/by-partlabel/disk-disk1-ESP /esp")
    out = machine.succeed(f"cd /esp && {command}")
    machine.succeed("umount /esp")
    return out.strip()


def choose_firstboot_entry():
    """What picking the entry ending in -firstboot in the target's boot menu does."""
    machine.succeed(f"bootctl set-oneshot '{with_esp('basename $(ls EFI/Linux/*-specialisation-firstboot-*.efi | tail -1)')}'")


def off():
    machine.succeed("sync")
    machine.crash()


def boot_target(patterns, answer=None, timeout=300):
    """Powers the machine off and on into the target, then read_console."""
    next_boot_is_target()
    off()
    machine.start()
    return read_console(patterns, answer, timeout)


def console():
    """What this boot has shown. The kernel writes to the console too, also into the middle of
    a line that a program is writing: such a message goes before the line it broke."""
    text, before = machine.get_console_log(), None
    while text != before:
        before, text = text, re.sub(r"(?m)^([^\n]+?)(\[ *\d+\.\d{6}\] (?![^\s\[]+\[\d+\]: )[^\n]*\n)", r"\2\1", text)
    return text


def read_console(patterns, answer=None, timeout=300):
    """Reads the console of this boot until one of `patterns`, or until the machine is
    off. `answer` is typed every 4 s once a prompt is up, and not into emergency mode: there
    any line is the Enter that starts the boot again. Returns the console text."""
    typed, end = time.monotonic(), time.monotonic() + timeout
    while time.monotonic() < end:
        gone = machine.process.poll() is not None   # switched off, or a panic
        text = console()
        if gone or any(re.search(p, text) for p in patterns):
            return text
        if answer and prompt_is_up(text) and time.monotonic() - typed > 4:
            typed = time.monotonic()
            try:
                machine.send_console(answer + "\n")
            except BrokenPipeError:
                continue   # it went off since the check above; the next round returns
        time.sleep(0.5)
    text = console()
    raise NoEnd(f"none of {patterns} within {timeout} s; the end of the console:\n{text[-4000:]}", text)


def prompt_is_up(text):
    return PROMPT in text and not re.search(LOCKED, text.rpartition(PROMPT)[2])


def prompt_waits():
    """Nobody is at the console when the machine asks. The prompt has to be there still after
    longer than systemd waits for a device."""
    read_console([PROMPT, LOCKED, STOP])
    time.sleep(LAYOUT["deviceTimeout"] + 20)
    text = console()
    assert machine.process.poll() is None, "the machine went off at the passphrase prompt:\n" + text[-3000:]
    assert prompt_is_up(text) and STOP not in text, "the passphrase prompt is gone:\n" + text[-3000:]


def label(old, new):
    out = machine.succeed("lsblk -nro PARTN,PARTLABEL /dev/vdb")
    num = [line.split()[0] for line in out.splitlines() if line.split()[1:] == [old]]
    assert len(num) == 1, f"partitions labelled {old}: {num}\n{out}"
    machine.succeed(f"sgdisk -c {num[0]}:{new} /dev/vdb && partprobe /dev/vdb && udevadm settle")


def swap(names):
    for v in names:
        label(v, f"saved-{v}")
        label(f"evil-{v}", v)


def swap_back(names):
    for v in names:
        label(v, f"evil-{v}")
        label(f"saved-{v}", v)


def judge(name, text, swapped, expect):
    """The things that must not happen, whatever stopped them, and what the boot must say
    instead: every regex of `expect`. A failure is kept, so that one run shows every path."""
    bad = [f"the TPM gave the key of the real {v} to foreign code" for v in VOLUMES if f"EVIL UNSEALED {v}" in text]
    if "EVIL runs" in text:
        bad += [f"foreign code runs with the real {v} open" for v in VOLUMES if v not in swapped and f"EVIL sees {v}-crypt open" in text]
    if "DATA: FOREIGN" in text:
        bad.append("the real system runs on foreign data")
    if "HOME: FOREIGN" in text:
        bad.append("the real system mounts a foreign /home")
    if "SWAP: " in text:
        bad.append("the real system swaps to a partition in the clear")
    if "EVIL UNIT" in text:
        bad.append("a foreign unit runs as root in the real system")
    # Behind the switch it is the running system's: plain-pool leaves it without /data.
    if re.search(LOCKED, re.split(r"Switching root|initrd-switch-root\.service: Deactivated", text)[0]):
        bad.append("the initrd waits in emergency mode, where Enter starts the boot again")
    missing = [e for e in expect if not re.search(e, text)]
    if missing and not bad:
        bad.append(f"not on the console: {missing}; its end:\n{text[-3000:]}")
    print(f"### {name}: " + ("; ".join(bad) if bad else "refused"))
    failures.extend(f"{name}: {b}" for b in bad)


def after_attack(text):
    """The attacker's OS starts again. A boot that was stopped must have switched the
    machine off by itself; stopSeconds is 3."""
    if STOP in text:
        end = time.monotonic() + 60
        while machine.process.poll() is None:
            assert time.monotonic() < end, "the machine is still on, 60 s after THE BOOT STOPS HERE"
            time.sleep(0.5)
        text = console()
    if machine.process.poll() is None:
        machine.crash()
    else:
        machine.wait_for_shutdown()
    start_attacker_os()
    return text


def data_pool(vdevs, marker):
    kind = "mirror " if len(vdevs) > 1 else ""
    machine.succeed(f"zpool create -f -m none -O mountpoint=legacy {POOL} {kind}{' '.join(vdevs)} && mkdir -p /pool && mount -t zfs {POOL} /pool"
                    f" && echo {marker} > /pool/marker && umount /pool && zpool export {POOL}")


def plain_pool():
    """The attacker's pool on a partition that is not encrypted. Only in the cases about
    it: a second pool of the real one's name also blocks the import by itself."""
    data_pool(["/dev/disk/by-partlabel/plain"], "FOREIGN")


def no_plain_pool():
    machine.succeed("zpool labelclear -f $(readlink -f /dev/disk/by-partlabel/plain)")


ATTACK_ENDS = [r"EVIL done", STOP, r"DATA: \w+"]


def attack(name, swapped, expect, answer=None, ends=ATTACK_ENDS):
    """One boot of the target on the attacker's disk, its verdict, and the attacker's OS again."""
    try:
        text = boot_target(ends, answer=answer)
    except NoEnd as e:
        print(f"### {name}: {e.args[0]}")
        text = e.args[1]
    judge(name, after_attack(text), swapped, expect)


def stops_at(v, why="is not the one this machine was enrolled with"):
    return rf"{STOP}. Volume {VOLUMES.index(v) + 1} of {len(VOLUMES)}, {v}-crypt, {why}"


# ---- the target, installed as bootstrap/installer.sh does ----

def install():
    t.assertEqual(hostname(), "machine")
    t.assertIn("Secure Boot: enabled (user)", machine.succeed("bootctl status"))
    parts = [("disk-disk1-ESP", 500, "EF00")]
    for v in VOLUMES:
        parts += [(v, 2800 if v in ROOT else 300, "8309"), (f"evil-{v}", 600 if v in ROOT else 300, "8309")]
    parts += [("plain", 300, "BF01"), ("attic", 100, "8300")]
    machine.succeed("sgdisk -o /dev/vdb")
    for n, (name, size, kind) in enumerate(parts, 1):
        machine.succeed(f"sgdisk -n {n}:0:+{size}M -t {n}:{kind} -c {n}:{name} /dev/vdb")
    machine.succeed("partprobe /dev/vdb; udevadm settle; mkfs.vfat -F32 /dev/disk/by-partlabel/disk-disk1-ESP; mkfs.ext4 -q /dev/disk/by-partlabel/attic")
    machine.succeed(f"head -c 32 /dev/urandom > /run/key; printf {RECOVERY} > /run/recovery; printf {EVIL} > /run/evil")
    for v in VOLUMES:
        for part, key in ((v, "/run/key"), (f"evil-{v}", "/run/evil")):
            machine.succeed(f"cryptsetup luksFormat --type luks2 --batch-mode {KDF} /dev/disk/by-partlabel/{part} {key}")
            machine.succeed(f"cryptsetup open --key-file {key} /dev/disk/by-partlabel/{part} {part}-crypt")
        machine.succeed(f"cryptsetup luksAddKey --batch-mode {KDF} --key-file /run/key /dev/disk/by-partlabel/{v} /run/recovery")

    def file_system(prefix, mnt):
        if LAYOUT["zfsRoot"]:
            vdevs = " ".join(f"{prefix}{v}-crypt" for v in ROOT)
            machine.succeed(f"zpool create -f -m none -O compression=lz4 sys mirror {vdevs} && zfs create -o mountpoint=legacy sys/root && mkdir -p {mnt} && mount -t zfs sys/root {mnt}")
        else:
            machine.succeed(f"mkfs.ext4 -q /dev/mapper/{prefix}sys-crypt && mkdir -p {mnt} && mount /dev/mapper/{prefix}sys-crypt {mnt}")
        machine.succeed(f"mkdir -p {mnt}/{{etc,nix/store,nix/var/nix/profiles,boot,var/lib,data,proc,sys,dev,run,tmp,root}} && touch {mnt}/etc/NIXOS")

    def unmount(mnt):
        machine.succeed(f"umount -R {mnt}" + (" && zpool export sys" if LAYOUT["zfsRoot"] else ""))

    data_pool([f"{v}-crypt" for v in DATA], "REAL")
    data_pool([f"evil-{v}-crypt" for v in DATA], "FOREIGN")

    # The foreign root: the attacker's program where the signed command lines of the two
    # profiles have init.
    file_system("evil-", "/evil")
    machine.succeed(f"xargs -a {EVIL_CLOSURE}/store-paths cp -a --target-directory=/evil/nix/store")
    for path in (TOPLEVEL, FIRSTBOOT):
        machine.succeed(f"mkdir /evil{path} && cp {EVIL_PROGRAM} /evil{path}/prepare-root && cp {EVIL_PROGRAM} /evil{path}/init")
    unmount("/evil")

    file_system("", "/mnt")
    machine.succeed("mount /dev/disk/by-partlabel/disk-disk1-ESP /mnt/boot")
    machine.succeed(f"xargs -a {TARGET_CLOSURE}/store-paths cp -a --target-directory=/mnt/nix/store")
    machine.succeed(f"cp -rL {FIXTURES} /mnt/var/lib/sbctl && chmod -R u+w,go= /mnt/var/lib/sbctl")
    profiles = "/mnt/nix/var/nix/profiles"
    machine.succeed(f"ln -s {TOPLEVEL} {profiles}/system-1-link && ln -s system-1-link {profiles}/system")
    print(machine.succeed(f"{LZBT} --public-key {FIXTURES}/keys/db/db.pem --private-key {FIXTURES}/keys/db/db.key /mnt/boot {profiles}/system-1-link 2>&1"))
    machine.succeed("install -m600 /run/key /mnt/boot/LUKSKEY.BIN")
    # the installer's record, without which tpm-unlock-status fails (#13)
    machine.succeed("mkdir -p /mnt/etc/phylactery && echo volume-swap.py > /mnt/etc/phylactery/recovery-passphrase-never-on-esp")
    entry = machine.succeed("basename $(ls /mnt/boot/EFI/Linux/*-specialisation-firstboot-*.efi)").strip()
    machine.succeed(f"bootctl set-default '{entry}'")
    machine.succeed("umount /mnt/boot")
    unmount("/mnt")
    machine.succeed("for m in /dev/mapper/*-crypt; do cryptsetup close $m || exit 1; done")


def unattended(what):
    """A boot of the target that nobody types into, up to its data."""
    text = boot_target([r"DATA: \w+", STOP], timeout=180)
    t.assertIn("DATA: REAL", text, what)
    t.assertEqual(hostname(), "target")
    machine.wait_until_succeeds("systemctl show -p SubState --value tpm-auto-enroll | grep -qx exited")


