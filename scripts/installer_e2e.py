#!/usr/bin/env python3
"""Real end-to-end installer test.

Boots the actual installer ISO in QEMU with Secure-Boot-capable firmware (AAVMF
in setup mode) and an emulated TPM, drives the *real* interactive installer over
the serial console, then lets the machine reboot naturally and watches the whole
unattended lifecycle:

    install -> reboot
      -> firstboot profile unlocks via the ESP key (SB still in setup mode)
         + activation creates SB keys, secureboot-enroll enrolls them
      -> reboot (SB now enforcing)
      -> firstboot unlocks via the key; tpm-auto-enroll binds the TPM, clears the
         firstboot boot-entry override, removes the key's slot from every volume
         and wipes the file. Checked with a copy of LUKSKEY.BIN saved on boot 1
         (it opens nothing any more) and on the raw ESP (neither the key nor the
         recovery passphrase is on it) (#13)
      -> reboot
      -> steady profile unlocks via the TPM only (no key file, no prompt)
      -> new Secure Boot keys, docs/sb-rekey.md from its start to `secured` (#17); then the
         firmware is told to start the image saved before it, and has to refuse it
    -> power off; the stick boots again on the installed disks (status/, #11):
       its console shows the install locked, Unlock with the recovery passphrase
       opens everything read-only and shows the installed system's status, the
       page and /status.json are served on :80, Verify backups restores the
       latest snapshot into a RAM pool and compares every file.

Every ISO console runs the stick's operator console (bootstrap/iso.nix); the
harness drives it by the menu texts of status/texts.json and picks "Install"
to reach the installer.

The firmware is SB-capable but starts in *setup mode*, matching the real-world
hard requirement: the installer refuses to touch a disk unless SB is in setup
mode (so the system can enroll keys + bind the TPM). The negative side of that
requirement - that the installer refuses without setup mode - is proven fast and
deterministically by scripts/test_setupmode_guard.sh (a full e2e negative is
impossible: user-mode firmware enforces SB and rejects the unsigned ISO before
the installer could even run).

Nothing in installer.sh is mocked: it runs disko + nixos-install for real and
pulls from the binary caches over QEMU user-net, exactly like a real install.

PCR7 (the Secure Boot register the LUKS key is sealed to) is read and logged on
every boot, and the run prints whether it stays identical between the TPM-bind
boot and the TPM-unlock boot - the concrete proof of whether PCR7 is stable or
"churns". Firmware is overridable (E2E_CODE/E2E_VARS) so the harness can run
UTM's own edk2 build instead of AAVMF and reproduce UTM's exact behavior.

E2E_BESIDE=1 (#29): the disks are not empty. disk1 has an ext4 partition at its start, whose journal
is not replayed (so that a read-only mount writes to it) and whose type is that of /home, disk2 a LUKS volume of somebody else in its middle; the installer is told to install beside
them. The first install is made to fail (its nix-env is killed) and the installer started
again, which has to let go of what the first one left open and replace its partitions. After
the install, and again after the TPM-only boot, every byte and the table entry of the two
partitions is compared with what was written before. Needs sfdisk, cryptsetup and e2fsprogs here.

E2E_UPGRADE_TO=<toplevel> (scripts/upgrade-e2e.sh, #18): the ISO and the installed system are of
an older tree; once that box is secured it is switched to this system, which has to be in the
local cache. Then: the switch itself, an unattended start of the new system, one of the old
generation (the way back), one of the new again. Ends there, before the re-key and the stick.

Run inside the Lima/devcontainer VM via scripts/installer-e2e.sh (which provides
qemu, swtpm, OVMFFull, sshpass and pexpect). Phase gating: set
E2E_STOP_AFTER=install|firstboot|sb-enroll|tpm-bind|lifecycle to stop early
(lifecycle = after the TPM-only boot, before the stick phase).

Remote VM host (E2E_VM_HOST=user@host, E2E_VM_SSH_OPTS): the harness runs where it is
launched and builds there; the test VM runs on that host, started through the host's
e2e launcher (terra-config site/e2e-launcher.py): qemu, swtpm and QMP go over ssh,
the serial console is the qemu ssh session, the guest's sshd is reached through the
launcher's `connect`. E2E_STATE must be a directory both sides see (/e2e on terra's
dev VM); the ISO and firmware are copied into it. scripts/vmhost-e2e.sh is the wrapper.
"""
from __future__ import annotations

import gzip
import hashlib
import json
import os
import re
import shlex
import socket
import shutil
import subprocess
import sys
import time
from pathlib import Path

import pexpect

REPO = Path(os.environ.get("E2E_REPO", os.getcwd()))
# A path flake, not `.`: a git flake leaves out the gitignored install-time
# files (keys/admin.pub, hosts/*/disks.json) that ci-prep.sh and the prefetch
# write, and the host config then fails its "root has no SSH key" assertion.
FLAKE = f"path:{REPO}"
# Keep state OUTSIDE the repo: a `path:` flake input copies the whole tree, and
# the live qmp.sock (a socket) makes `nix build` reject the source.
STATE = Path(os.environ.get("E2E_STATE", f"{REPO}-e2e-state"))
HOST = os.environ.get("E2E_HOST", "luna")  # single-disk = simplest real install
UPGRADE_TO = os.environ.get("E2E_UPGRADE_TO", "")
STOP_AFTER = os.environ.get("E2E_STOP_AFTER", "")  # "", install, firstboot, sb-enroll, tpm-bind, lifecycle
SSH_PORT = int(os.environ.get("E2E_SSH_PORT", "2222"))  # host-side fwd to guest :22
ARCH = os.environ.get("E2E_ARCH", "aarch64-linux")

# Accelerator: "kvm" inside a Linux VM/container (CI, devcontainer), "hvf" for
# qemu running natively on macOS (one virtualization level, near-native CPU).
ACCEL = os.environ.get("E2E_ACCEL", "kvm")

# Remote VM host: see the module docstring. Unset -> qemu runs here, as before.
VM_HOST = os.environ.get("E2E_VM_HOST", "")
VM_SSH_OPTS = shlex.split(os.environ.get("E2E_VM_SSH_OPTS", ""))
REMOTE = bool(VM_HOST)


def vm_ssh(*args: str) -> list[str]:
    """ssh to the VM host's launcher; `-e none`: the serial stream must never hit an
    ssh escape sequence."""
    return ["ssh", "-e", "none", "-o", "BatchMode=yes", *VM_SSH_OPTS, VM_HOST, *args]


# The fast-KDF cryptsetup shim is for NESTED KVM (see inject_fast_kdf). A remote VM
# host runs the test VM on its own KVM, one level, like hvf on a Mac.
FAST_KDF = os.environ.get(
    "E2E_FAST_KDF", "1" if ACCEL == "kvm" and not REMOTE else "0") == "1"

# Firmware: E2E_CODE/E2E_VARS win when set (e.g. UTM's edk2 on a Mac);
# otherwise both derive from the OVMFFull store path in E2E_OVMF.
_ovmf = os.environ.get("E2E_OVMF")
OVMF = Path(_ovmf) if _ovmf else None
def _fw(env_key: str, fv_name: str) -> Path:
    v = os.environ.get(env_key)
    if v:
        return Path(v)
    if OVMF:
        return OVMF / "FV" / fv_name
    sys.exit(f"{env_key} is not set and E2E_OVMF is missing to derive it")
_FW_NAMES = {"aarch64-linux": ("AAVMF_CODE.fd", "AAVMF_VARS.fd"),
             "x86_64-linux": ("OVMF_CODE.fd", "OVMF_VARS.fd")}
CODE = _fw("E2E_CODE", _FW_NAMES[ARCH][0])
VARS_TEMPLATE = _fw("E2E_VARS", _FW_NAMES[ARCH][1])  # empty -> setup mode

VARS = STATE / "vars.fd"
# The VM host reads firmware only from the shared state dir.
CODE_USED = STATE / "code.fd" if REMOTE else CODE
DISK = STATE / "disk1.qcow2"
DISK2 = STATE / "disk2.qcow2"  # terra is a 2-disk ZFS mirror
TWO_DISKS = HOST == "terra"
BESIDE = os.environ.get("E2E_BESIDE", "0") == "1"
FOREIGN: dict[str, tuple[str, str, str]] = {}  # name -> (disk serial, sha256, sfdisk's entry)

# Which host configuration the test installs. The `-lab` variant matches
# production except that the initrd emergency shell is open, so a failed unlock
# is debuggable over serial instead of a locked-root dead end. E2E_LAB=0 tests
# the exact closure real hardware gets. Must agree with scripts/e2e-prefetch.sh,
# or we would serve one variant's closures and install the other's.
LAB = os.environ.get("E2E_LAB", "1") == "1"
HOST_ATTR = f"{HOST}-{ARCH}-lab" if LAB else f"{HOST}-{ARCH}"
QMP_SOCK = STATE / "qmp.sock"
CACHE_LOG = STATE / "cache-server.log"   # the cache server's request log and errors
TPM_DIR = STATE / "tpm"
SERIAL_LOG = STATE / "serial.log"
SSH_KEY = STATE / "harness_ed25519"
CACHE_DIR = STATE / "cache"
CACHE_PORT = 15959  # installer probes http://<gateway>:15959 == 10.0.2.2 from the guest

# Hermetic mode (set by the wrappers after scripts/e2e-prefetch.sh has run):
# host-side nix goes --offline and the served cache carries a "hermetic"
# marker that makes the guest use it as the ONLY substituter. Test timing then
# cannot depend on the network; anything missing is a loud prefetch bug.
HERMETIC = os.environ.get("E2E_HERMETIC", "0") == "1"

NIX = ["nix", "--extra-experimental-features", "nix-command flakes"] + (
    ["--offline"] if HERMETIC else []
)


def log(msg: str) -> None:
    print(f"\n=== [e2e] {msg} ===", flush=True)


# --------------------------------------------------------------------------- #
# The stick's operator console (status/phylactery_status/stick.py): the login
# program of every ISO console. Driven by the texts of status/texts.json, so a
# renamed menu entry fails here, loudly, instead of a typed number going astray.
# --------------------------------------------------------------------------- #
TEXTS = json.loads((REPO / "status" / "texts.json").read_text())
CONSOLE_PROMPT = r"0 returns here from any operation\."


def console_screen(child: pexpect.spawn, timeout: int) -> str:
    """Wait until the console has drawn its menu; return that screen (from its
    last clear-screen on), so state texts can be asserted against it."""
    child.expect(CONSOLE_PROMPT, timeout=timeout)
    return (child.before or "").rsplit("\x1b[2J", 1)[-1]


def console_pick(child: pexpect.spawn, screen: str, op: str) -> None:
    """Choose an operation by its menu line `N) <text>`."""
    text = TEXTS["enums"]["op"][op]["text"]
    m = re.search(r"(\d+)\) " + re.escape(text), screen)
    if not m:
        raise RuntimeError(f"console menu offers no {op} ({text!r}); screen:\n{screen}")
    log(f"console: {m.group(1)}) {op}")
    child.sendline(m.group(1))


def expect_volumes(screen: str, state: str, tag: str) -> None:
    text = TEXTS["enums"]["volumes"][state]["text"]
    if text not in screen:
        raise RuntimeError(f"{tag}: console does not show volumes={state} ({text!r}); screen:\n{screen}")
    log(f"{tag}: console shows {text!r}")


def save_console(tag: str, screen: str) -> None:
    (STATE / f"console-{tag}.txt").write_text(screen)


def capture_stick_status(tag: str) -> dict | None:
    """The document the console published on the ISO (/run/phylactery/status.json),
    saved under STATE as status-<tag>.json like capture_status does for the
    installed system."""
    out = ssh_iso("cat /run/phylactery/status.json")
    start = out.find("{")
    try:
        doc = json.loads(out[start:]) if start >= 0 else None
    except json.JSONDecodeError as e:
        log(f"{tag}: stick document not understood ({e}): {out[-300:]}")
        return None
    if doc is None:
        log(f"{tag}: stick document NOT captured: {out[-300:]}")
        return None
    path = STATE / f"status-{tag}.json"
    path.write_text(json.dumps(doc, indent=2) + "\n")
    log(f"{tag}: stick document saved to {path}: volumes {doc['env'].get('volumes')}, "
        f"probe {doc['probe']['state']}, {len(doc['probe']['errors'])} probe error(s)")
    return doc


def run(cmd: list[str], **kw) -> subprocess.CompletedProcess:
    return subprocess.run(cmd, check=True, **kw)


# PCR7 (the Secure Boot policy register the LUKS key is sealed to) read on each
# boot, so the run can PROVE whether it actually moves - no hand-waving about
# "firmware churn". The bind boot (phase3) and the TPM-unlock boot (phase4) MUST
# report the same PCR7 or the TPM can't unseal; phase2 (SB still in setup mode)
# legitimately differs because that boot unlocks via the key file, not the TPM.
PCR7_BY_PHASE: dict[str, str] = {}
_EFI_GUID = "8be4df61-93ca-11d2-aa0d-00e098032b8c"


def record_pcr7(phase: str) -> None:
    out = ssh_installed(
        "pcr7=$(tpm2_pcrread sha256:7 2>/dev/null | sed -n 's/.*7 *: 0x//p' | tr -d '[:space:]'); "
        f"sb=$(od -An -tu1 -j4 /sys/firmware/efi/efivars/SecureBoot-{_EFI_GUID} 2>/dev/null | tr -d '[:space:]'); "
        f"su=$(od -An -tu1 -j4 /sys/firmware/efi/efivars/SetupMode-{_EFI_GUID} 2>/dev/null | tr -d '[:space:]'); "
        'echo "PCR7=${pcr7:-NONE} SecureBoot=${sb:-?} SetupMode=${su:-?}"'
    ).stdout.strip()
    log(f"[{phase}] {out}")
    m = re.search(r"PCR7=(\S+)", out)
    if m:
        PCR7_BY_PHASE[phase] = m.group(1)


# --------------------------------------------------------------------------- #
# QMP (control channel): eject the CD so reboots boot from disk; reset; quit.
# --------------------------------------------------------------------------- #
class Qmp:
    def __init__(self, path: Path):
        if REMOTE:
            # the launcher's `qmp` relays stdin/stdout to the socket on the VM host
            self.proc = subprocess.Popen(vm_ssh("qmp", str(path)), text=True,
                                         stdin=subprocess.PIPE, stdout=subprocess.PIPE)
            self.r, self.w = self.proc.stdout, self.proc.stdin
        else:
            for _ in range(100):
                try:
                    self.s = socket.socket(socket.AF_UNIX)
                    self.s.connect(str(path))
                    break
                except OSError:
                    time.sleep(0.1)
            else:
                raise RuntimeError("QMP socket never appeared")
            self.r = self.w = self.s.makefile("rw")
        self._recv()  # greeting
        self._cmd("qmp_capabilities")

    def _recv(self) -> dict:
        while True:
            line = self.r.readline()
            if not line:
                raise RuntimeError("QMP closed")
            obj = json.loads(line)
            if "event" in obj:
                continue
            return obj

    def _cmd(self, execute: str, **args) -> dict:
        self.w.write(json.dumps({"execute": execute, "arguments": args}) + "\n")
        self.w.flush()
        return self._recv()

    def quit(self) -> None:
        """Ask qemu to quit and close the channel. qemu closes the socket as it
        exits, often before its reply: that closure is the result of our own
        `quit` and is not reported. Anything else is."""
        try:
            self._cmd("quit")
        except (BrokenPipeError, ConnectionResetError):
            pass    # qemu already gone, closed by this quit or an earlier one
        except RuntimeError as e:
            if str(e) != "QMP closed":
                raise
        finally:
            self.close()

    def close(self) -> None:
        try:
            if REMOTE:
                self.w.close()
                self.proc.wait(timeout=10)
            else:
                self.r.close()
                self.s.close()
        except (BrokenPipeError, ConnectionResetError):
            pass    # the flush on close meets the socket qemu closed on our quit
        except subprocess.TimeoutExpired:
            log("QMP relay over ssh did not exit 10 s after quit; killing it")
            self.proc.kill()


# --------------------------------------------------------------------------- #
# SSH helpers
# --------------------------------------------------------------------------- #
SSH_BASE = [
    "-o", "StrictHostKeyChecking=no",
    "-o", "UserKnownHostsFile=/dev/null",
    "-o", "ConnectTimeout=5",
    # remote VM host: the guest's forwarded sshd is on the VM host's loopback
    *(["-o", "ProxyCommand=" + shlex.join(vm_ssh("connect", str(SSH_PORT)))] if REMOTE else []),
    # 127.0.0.1, not localhost: the hostfwd binds the IPv4 loopback, and a host
    # whose `localhost` resolves to ::1 only (terra's compartments) never reaches it.
    "-p", str(SSH_PORT), "root@127.0.0.1",
]


def ssh_iso(cmd: str) -> str:
    """Run a command on the booted ISO (root password 'root').

    Password auth is driven with pexpect instead of sshpass so the harness
    runs on hosts without sshpass (macOS)."""
    child = pexpect.spawn("ssh", [*SSH_BASE, cmd],
                          encoding="utf-8", codec_errors="replace", timeout=300)
    i = child.expect([r"(?i)password:", pexpect.EOF])
    if i == 0:
        child.sendline("root")
        child.expect(pexpect.EOF)
    out = child.before or ""
    child.close()
    return out


def ssh_installed(cmd: str, timeout: int = 10) -> subprocess.CompletedProcess:
    """Run a command on the installed system (harness key)."""
    return subprocess.run(
        ["ssh", "-i", str(SSH_KEY), *SSH_BASE, cmd],
        capture_output=True, text=True, timeout=timeout,
    )


def wait_installed_ssh(timeout: int = 360) -> None:
    """Block until the installed system answers SSH with the harness key.

    Reaching this point at all proves the initrd unlocked the encrypted root
    unattended (a failed unlock hangs in initrd and SSH never comes up).
    """
    deadline = time.time() + timeout
    last = ""
    while time.time() < deadline:
        r = ssh_installed("true", timeout=10)
        if r.returncode == 0:
            return
        last = r.stderr.strip()
        time.sleep(3)
    raise TimeoutError(f"installed system SSH never came up; last: {last}")


# The LUKS volumes of each layout by partition label (hosts/<host>/disko.nix).
VOLUMES = {"luna": ["sys", "store"], "terra": ["sys", "data1", "data2"]}[HOST]


def opens_volumes(secret: bytes, what: str) -> dict[str, bool]:
    """Which volumes of the installed box `secret` opens. It goes over stdin, never
    into an argument list, a file on the box or the log. cryptsetup's exit 2 is "no key
    available with this passphrase"; any other failure is an error, not a "no"."""
    result = {}
    for label in VOLUMES:
        r = subprocess.run(
            ["ssh", "-i", str(SSH_KEY), *SSH_BASE,
             f"cryptsetup open --test-passphrase --key-file - /dev/disk/by-partlabel/{label}"],
            input=secret, capture_output=True, timeout=180)
        if r.returncode not in (0, 2):
            raise RuntimeError(f"{what} on {label}: cryptsetup exited {r.returncode}: {r.stderr.decode(errors='replace')[-300:]}")
        result[label] = r.returncode == 0
    log(f"{what} opens: " + ", ".join(f"{k} {'yes' if v else 'no'}" for k, v in result.items()))
    return result


def on_raw_esp(needles: dict[str, bytes]) -> dict[str, bool]:
    """Which of `needles` the ESP partition holds anywhere, as it is on the disk: written
    back first, read past the page cache. 512 MiB, mostly zeros, so compressed on the
    way, and searched in pieces: whole, it does not fit next to the VM in terra's
    compartment (8 GiB)."""
    size, step, keep = 0, 8 * 1024 * 1024, max(len(n) for n in needles.values()) - 1
    found = {name: False for name in needles}
    with open(STATE / "raw-esp.stderr", "w+") as err:
        p = subprocess.Popen(
            ["ssh", "-i", str(SSH_KEY), *SSH_BASE,
             "set -o pipefail; dev=$(findmnt -no SOURCE /boot) && sync && "
             "timeout 240 dd if=$dev bs=4M iflag=direct status=none | gzip -1"],
            stdout=subprocess.PIPE, stderr=err)
        try:
            tail = b""
            with gzip.GzipFile(fileobj=p.stdout) as z:
                while piece := z.read(step):
                    size += len(piece)
                    piece = tail + piece      # a needle across two pieces
                    for name, needle in needles.items():
                        found[name] = found[name] or needle in piece
                    tail = piece[-keep:]
        finally:
            p.stdout.close()
            rc = p.wait(timeout=30)
        err.seek(0)
        if rc != 0 or size != 512 * 1024 * 1024:
            raise RuntimeError(f"reading the raw ESP: exit {rc}, {size} bytes of 512 MiB: {err.read()[-300:]}")
    log("raw ESP: " + ", ".join(f"{name} {'FOUND' if f else 'not found'}" for name, f in found.items()))
    return found


def reboot_and_expect_unattended(child: pexpect.spawn, phase: str) -> None:
    """Cleanly reboot the installed system and assert the next boot unlocks the
    encrypted root WITHOUT a passphrase prompt.

    We watch the serial console (not just SSH) so QEMU never blocks on a full
    serial pipe while we wait, and so a passphrase prompt is caught explicitly.
    `BdsDxe:` (the UEFI boot dispatcher) only prints on a real firmware reset, so
    matching it first guarantees we're looking at the *new* boot, not the login
    banner still on screen.
    """
    log(f"{phase}: rebooting the installed system")
    try:
        ssh_installed("systemctl reboot", timeout=10)  # drops the connection
    except Exception:
        pass
    child.expect(r"BdsDxe:", timeout=180)  # firmware re-init => actually rebooted
    i = child.expect(
        [r"login:", r"(?i)enter passphrase", r"(?i)passphrase for"],
        timeout=420,
    )
    if i != 0:
        raise RuntimeError(f"{phase}: prompted for a passphrase -> unattended unlock failed")
    log(f"{phase}: reached login with no passphrase prompt")
    wait_installed_ssh()


def ssh_checked(cmd: str, what: str, timeout: int = 120) -> str:
    r = ssh_installed(cmd, timeout=timeout)
    if r.returncode != 0:
        raise RuntimeError(f"{what}: exit {r.returncode}:\n{r.stdout[-3000:]}\n{r.stderr[-1000:]}")
    return r.stdout


def reboot_and_type_passphrase(child: pexpect.spawn, phase: str, passphrase: str) -> None:
    """The next boot has to ask for the recovery passphrase: for the first volume, and for each
    later one that did not take it from there."""
    log(f"{phase}: rebooting the installed system")
    reboot_installed()
    child.expect(r"BdsDxe:", timeout=180)
    prompt = r"(?i)(?:enter passphrase|passphrase for)"
    if child.expect([prompt, r"login:"], timeout=180) != 0:
        raise RuntimeError(f"{phase}: reached login without asking for the recovery passphrase")
    for _ in VOLUMES:
        child.sendline(passphrase)
        if child.expect([r"login:", prompt], timeout=180) == 0:
            log(f"{phase}: asked for the recovery passphrase, then reached login")
            wait_installed_ssh()
            return
    raise RuntimeError(f"{phase}: asks for more than the {len(VOLUMES)} volumes, or refuses the passphrase")


def reboot_installed() -> None:
    try:
        ssh_installed("systemctl reboot", timeout=10)
    except subprocess.TimeoutExpired:
        pass    # the connection hangs when sshd is gone before it answers; the caller waits for the firmware


# A boot entry for \EFI\saved\one.efi on the ESP, and BootNext on it (UEFI 2.10, 3.1.3 and 10.3.5).
BOOT_THE_SAVED_IMAGE = r"""
import os, subprocess, uuid
from struct import pack
out = lambda *a: subprocess.run(a, check=True, capture_output=True, text=True).stdout.strip()
esp = os.path.realpath(out("findmnt", "-t", "vfat", "-no", "SOURCE", "/boot"))
fact = lambda name: int(open(f"/sys/class/block/{os.path.basename(esp)}/{name}").read())
disk = pack("<IQQ", fact("partition"), fact("start"), fact("size")) + uuid.UUID(out("lsblk", "-ndo", "PARTUUID", esp)).bytes_le + b"\2\2"
file = "\\EFI\\saved\\one.efi\0".encode("utf-16-le")
path = pack("<BBH", 4, 1, 4 + len(disk)) + disk + pack("<BBH", 4, 4, 4 + len(file)) + file + b"\x7f\xff\4\0"
for name, value in (("Boot0099", pack("<IH", 1, len(path)) + "saved\0".encode("utf-16-le") + path), ("BootNext", pack("<H", 0x99))):
    with open(f"/sys/firmware/efi/efivars/{name}-8be4df61-93ca-11d2-aa0d-00e098032b8c", "wb", buffering=0) as f:
        f.write(pack("<I", 7) + value)
"""


def rekey_phase(child: pexpect.spawn, passphrase: str) -> None:
    """docs/sb-rekey.md: the new keys go into the firmware from the running system, one start asks for the passphrase.
    Catches: the image saved before still starts; the box does not come back to `secured`."""
    began = time.time()
    ssh_checked(f"cp -r /boot/EFI /root/saved && printf %s {passphrase} > /run/recovery", "re-key: saving the images")
    tool = "echo yes | RECOVERY_KEY_FILE=/run/recovery phylactery-sb-rekey 2>&1"
    print(ssh_checked(tool, "re-key, first run", timeout=300))
    reboot_and_type_passphrase(child, "re-key, first start with the new keys", passphrase)
    print(ssh_checked(f"printf %s {passphrase} > /run/recovery; {tool}", "re-key, second run", timeout=300))
    # Whoever kept an image puts it back and lets the firmware start it.
    ssh_checked("set -e; mkdir /boot/EFI/saved; cp $(ls /root/saved/Linux/nixos-generation-1-*.efi | grep -v -e -specialisation-) /boot/EFI/saved/one.efi; "
                "cp -n /root/saved/nixos/* /boot/EFI/nixos/; sync -f /boot; "
                # The installed system has no efibootmgr and no python3 on its PATH; the tool brings one.
                "py=$(grep -o '/nix/store/[^:\"]*-python3-3[^:\"]*/bin' \"$(command -v phylactery-sb-rekey)\" | head -n 1)\n"
                f"\"$py/python3\" - <<'E'\n{BOOT_THE_SAVED_IMAGE}E", "re-key: putting the saved image back")
    reboot_installed()
    refused = r'failed to load Boot[0-9A-F]{4} "saved"[^\r\n]*(?:Access Denied|Security Violation)'
    if child.expect([refused, r"(?i)passphrase for", r"login:"], timeout=240) != 0:
        raise RuntimeError("re-key: the firmware did not refuse the image that was saved before")
    log("re-key: " + child.after)
    if child.expect([r"login:", r"(?i)passphrase for"], timeout=240) != 0:
        raise RuntimeError("re-key: asks for the passphrase after the volumes were bound again")
    wait_installed_ssh()
    doc = capture_status("rekeyed")
    ssh_checked("systemctl start tpm-unlock-status", "re-key: tpm-unlock-status")
    if not doc or doc["unlock"].get("stage") != "secured":
        raise RuntimeError(f"re-key: the status document says {doc and doc['unlock'].get('stage')!r}, expected 'secured'")
    ssh_checked("rm -r /boot/EFI/saved /root/saved", "re-key: removing the saved image")
    log(f"RE-KEY OK in {time.time() - began:.0f} s: the saved image is refused, the box is secured, unattended")


UPGRADE_FILE = {"luna": "/root/upgrade-e2e", "terra": "/data/upgrade-e2e"}[HOST]


def expect_generation(phase: str, version: str, failed_before: set[str]) -> None:
    """This boot runs `version`, was checked by its initrd, is secured, and has no failed unit
    that the old system did not have."""
    r = ssh_checked("nixos-version; uname -r; cat /run/phylactery/volume-check; "
                    "findmnt /firstboot-key > /run/fb 2>&1 && echo FIRSTBOOT_PROFILE || echo STEADY_PROFILE; "
                    "zpool list -Ho name,health; "
                    f"cat {UPGRADE_FILE}; systemctl start tpm-unlock-status && echo STATUS_SECURED || echo STATUS_FAILED", phase)
    print(r)
    for want in (version, "state=checked", "STEADY_PROFILE", "ONLINE", "written before the upgrade", "STATUS_SECURED"):
        if want not in r:
            raise RuntimeError(f"{phase}: {want!r} missing in:\n{r}")
    new = failed_units() - failed_before
    if new:
        logs = ssh_installed("journalctl -b --no-pager -n 40 " + " ".join(f"-u {u}" for u in sorted(new)), timeout=60).stdout
        raise RuntimeError(f"{phase}: units failed that did not before: {sorted(new)}\n{logs[-5000:]}")
    doc = capture_status(phase)
    if not doc or doc["unlock"].get("stage") != "secured":
        raise RuntimeError(f"{phase}: the status document says {doc and doc['unlock'].get('stage')!r}, expected 'secured'")


def failed_units() -> set[str]:
    # is-system-running --wait: the boot's jobs are done. Its exit code tells `degraded`, which the list below names.
    out = ssh_checked("timeout 180 systemctl is-system-running --wait; systemctl list-units --state=failed --plain --no-legend", "failed units", timeout=200)
    return {line.split()[0] for line in out.splitlines()[1:] if line.strip()}


def upgrade_phase(child: pexpect.spawn) -> None:
    """What `nixos-rebuild switch` does with a system that is built: copy, profile, switch; `boot` where NixOS refuses the switch."""
    began = time.time()
    old = ssh_checked("/run/current-system/sw/bin/nixos-version", "upgrade: the old version").split()[0]
    failed = failed_units()
    log(f"upgrade: from {old}; failed units before: {sorted(failed) or 'none'}")
    ssh_checked(f"echo written before the upgrade > {UPGRADE_FILE} && sync", "upgrade: the test file")
    ssh_checked(f"nix --extra-experimental-features nix-command copy --no-check-sigs --from http://10.0.2.2:{CACHE_PORT} {UPGRADE_TO}",
                "upgrade: copying the new system", timeout=1200)
    new = ssh_checked(f"{UPGRADE_TO}/sw/bin/nixos-version", "upgrade: the new version").split()[0]
    if new == old:
        raise RuntimeError(f"upgrade: both systems are {old}; this run would prove nothing")
    ssh_checked(f"nix-env -p /nix/var/nix/profiles/system --set {UPGRADE_TO}", "upgrade: the system profile")

    def activate(action: str) -> subprocess.CompletedProcess:
        # In a unit of its own, as nixos-rebuild does: a switch may restart what this ssh session hangs on.
        r = ssh_installed("systemd-run --collect --no-ask-password --pipe --quiet --service-type=exec --unit=e2e-switch "
                          f"--setenv=LOCALE_ARCHIVE {UPGRADE_TO}/bin/switch-to-configuration {action} 2>&1", timeout=900)
        print(r.stdout[-8000:])
        log(f"upgrade: {action} from {old} to {new} exited {r.returncode}")
        return r

    r = activate("switch")
    if r.returncode != 0 and "Pre-switch check 'switchInhibitors' failed" in r.stdout:
        # NixOS does not exchange some parts below a running system (26.05 -> 26.11: the D-Bus daemon).
        # The operator is told to use `boot`; that is the way tested from here.
        log("upgrade: NixOS refuses the live switch (above); going on with `boot`")
        r = activate("boot")
    if r.returncode != 0:
        raise RuntimeError(f"upgrade: switch-to-configuration exited {r.returncode}: {r.stderr[-1500:]}")
    late = failed_units() - failed
    if late:
        raise RuntimeError(f"upgrade: units failed before the reboot: {sorted(late)}")
    reboot_and_expect_unattended(child, "upgrade, first start of the new system")
    expect_generation("upgrade-new", new, failed)
    record_pcr7("upgrade-new")
    # The way back: the generation the installer made.
    ssh_checked("bootctl set-oneshot \"$(basename $(ls /boot/EFI/Linux/nixos-generation-1-*.efi | grep -v -e -specialisation-))\"", "upgrade: choosing the old generation")
    reboot_and_expect_unattended(child, "upgrade, back to the old generation")
    expect_generation("upgrade-back", old, failed)
    reboot_and_expect_unattended(child, "upgrade, the new system again")
    expect_generation("upgrade-again", new, failed)
    log(f"UPGRADE OK in {time.time() - began:.0f} s: {old} -> {new}, unattended; the old generation starts too")


# --------------------------------------------------------------------------- #
# QEMU
# --------------------------------------------------------------------------- #
def qemu_cmd(with_cd: bool, iso: Path, cd_first: bool = False) -> list[str]:
    """`cd_first`: the CD gets bootindex 0, so OVMF boots it ahead of an installed
    disk (the stick phase); the install boots leave the order to the firmware."""
    x86 = ARCH == "x86_64-linux"
    args = [
        "qemu-system-x86_64" if x86 else "qemu-system-aarch64",
        # OVMFFull (x86) is built with SMM_REQUIRE: q35 with SMM, and the varstore
        # flash writable from SMM only, or Secure Boot enrollment cannot persist.
        *(["-machine", f"q35,accel={ACCEL},smm=on",
           "-global", "driver=cfi.pflash01,property=secure,value=on"] if x86 else
          ["-machine", f"virt,accel={ACCEL},gic-version=3"]),
        # 8 GiB: the full-system flake eval in the guest is memory-hungry and
        # GC-thrashes (CPU pegged, no progress) at 4 GiB. argon2id's RAM-scaled
        # KDF cost — the original reason to starve the guest — is pinned by the
        # fast-KDF cryptsetup shim, so more RAM is now safe and much faster.
        "-cpu", "host", "-smp", str(os.environ.get("E2E_SMP", "4")),
        "-m", os.environ.get("E2E_MEM_MB", "8192"),
        "-drive", f"if=pflash,format=raw,readonly=on,file={CODE_USED}",
        "-drive", f"if=pflash,format=raw,file={VARS}",
        "-drive", f"if=none,id=d1,file={DISK},format=qcow2",
        # serial= -> /dev/disk/by-id/virtio-<serial>, which the installer's
        # get_disks relies on (a virtio-blk with no serial has no by-id link).
        "-device", "virtio-blk-pci,drive=d1,serial=disk1",
        *(["-drive", f"if=none,id=d2,file={DISK2},format=qcow2",
           "-device", "virtio-blk-pci,drive=d2,serial=disk2"] if TWO_DISKS else []),
        # Host-backed entropy: without it cryptsetup luksFormat blocks for
        # minutes in getrandom() until the guest CRNG seeds (no HW RNG here).
        "-device", "virtio-rng-pci",
        "-chardev", f"socket,id=chrtpm,path={TPM_DIR}/swtpm.sock",
        "-tpmdev", "emulator,id=tpm0,chardev=chrtpm",
        "-device", "tpm-tis,tpmdev=tpm0" if x86 else "tpm-tis-device,tpmdev=tpm0",
        "-nic", f"user,model=virtio-net-pci,hostfwd=tcp:127.0.0.1:{SSH_PORT}-:22",
        "-qmp", f"unix:{QMP_SOCK},server,nowait",
        "-display", "none", "-monitor", "none", "-serial", "stdio",
        # x86: the ISO boots without console=ttyS0, so systemd would start no serial
        # getty (where the ISO runs the installer). The credential getty.ttys.serial,
        # read by systemd from SMBIOS type 11 in a VM, starts one on ttyS0. ARM's
        # virt machine gets its serial console from the firmware.
        *(["-smbios", "type=11,value=io.systemd.credential:getty.ttys.serial=ttyS0"] if x86 else []),
    ]
    if with_cd:
        args += [
            "-device", "virtio-scsi-pci,id=scsi0",
            "-drive", f"if=none,id=cd0,media=cdrom,readonly=on,format=raw,file={iso}",
            "-device", "scsi-cd,drive=cd0,id=cd0" + (",bootindex=0" if cd_first else ""),
        ]
    return args


# --------------------------------------------------------------------------- #
# Phases
# --------------------------------------------------------------------------- #
def build_iso() -> Path:
    if os.environ.get("E2E_CACHE_PREBUILT") == "1" or os.environ.get("E2E_CACHE_REMOTE") == "1":
        iso = STATE / "installer.iso"
        if not iso.exists():
            sys.exit(f"prebuilt ISO expected at {iso} but missing — the "
                     "container must build + copy it to the Mac first")
        log(f"ISO (prebuilt): {iso}")
        return iso
    log("building installer ISO")
    out = subprocess.run(
        [*NIX, "build", f"{FLAKE}#packages.{ARCH}.installerIso",
         "--no-link", "--print-out-paths", "--no-write-lock-file"],
        cwd=REPO, capture_output=True, text=True, check=True,
    ).stdout.strip().splitlines()[-1]
    iso = next(Path(out, "iso").glob("*.iso"))
    log(f"ISO: {iso}")
    if REMOTE:  # the VM host reads it from the shared state dir
        STATE.mkdir(parents=True, exist_ok=True)
        shared = STATE / "installer.iso"
        shutil.copyfile(iso, shared)
        log(f"ISO copied for the VM host: {shared}")
        return shared
    return iso


def serve_local_cache():
    """Serve the host's (this VM's) store closure for the target to the nested
    guest as http://10.0.2.2:15959 (the installer's LOCAL_CACHE probe).

    Why: the install over double-NAT to cache.nixos.org is slow, and xz NAR
    decompression pegs the 4-core guest for minutes. We build the closure once
    in this VM (fast, single NAT), re-export it UNCOMPRESSED, and serve it over
    local virtio-net so the guest neither downloads far nor decompresses. The
    installer already sets require-sigs=false for this cache, so no signing.
    """
    if os.environ.get("E2E_LOCAL_CACHE", "1") != "1":
        if HERMETIC:
            raise RuntimeError("E2E_HERMETIC=1 requires the local cache "
                               "(E2E_LOCAL_CACHE=0 contradicts it)")
        return None
    if os.environ.get("E2E_CACHE_REMOTE") == "1":
        # VM-on-Mac flow: the cache is served by the dev container and reached
        # via a Mac-side port forward (10.0.2.2:15959 -> Mac localhost ->
        # container). The container owns the cache dir, marker and path files;
        # this driver serves nothing. Sanity-check the forward is answering.
        try:
            import urllib.request
            urllib.request.urlopen(
                f"http://127.0.0.1:{CACHE_PORT}/nix-cache-info", timeout=5).read()
        except Exception as e:
            raise RuntimeError(
                f"E2E_CACHE_REMOTE=1 but the forwarded cache at "
                f"127.0.0.1:{CACHE_PORT} is not answering ({e}). "
                "Start the container cache server + Mac forwarder first.")
        log(f"cache is REMOTE (dev container via forward on {CACHE_PORT}); "
            "guest reaches it at 10.0.2.2")
        return None
    if os.environ.get("E2E_CACHE_PREBUILT") == "1":
        # Mac flow: phase A ran in the devcontainer and exported the cache,
        # path files, ISO and firmware to the shared state dir. This host has
        # no (Linux) nix — verify completeness and serve, nothing else.
        missing = [f for f in
                   ("nix-cache-info", f"toplevel-{HOST}", f"disko-script-{HOST}")
                   if not (CACHE_DIR / f).exists()]
        if missing:
            raise RuntimeError(
                f"prebuilt cache incomplete ({missing}) — run "
                "scripts/e2e-prefetch.sh with E2E_EXPORT_ARTIFACTS=1 first")
        marker = CACHE_DIR / "hermetic"
        if HERMETIC:
            marker.write_text("1\n")
            log("hermetic: guest will use the local cache as its ONLY substituter")
        elif marker.exists():
            marker.unlink()
        log(f"serving PREBUILT cache {CACHE_DIR} on 0.0.0.0:{CACHE_PORT} "
            f"(guest sees 10.0.2.2:{CACHE_PORT})")
        return subprocess.Popen(
            ["python3", "-c",
             "import http.server,socketserver,sys,os;os.chdir(sys.argv[1]);"
             "socketserver.ThreadingTCPServer.allow_reuse_address=True;"
             f"socketserver.ThreadingTCPServer(('0.0.0.0',{CACHE_PORT}),"
             "http.server.SimpleHTTPRequestHandler).serve_forever()",
             str(CACHE_DIR)],
            stdout=subprocess.DEVNULL, stderr=open(CACHE_LOG, "w"))
    cfg = f"{FLAKE}#nixosConfigurations.{HOST_ATTR}.config.system.build"
    # Bake the harness's deterministic disk ids (qemu serial=disk1/disk2 ->
    # /dev/disk/by-id/virtio-diskN) before evaluating — the guest consumes
    # these closures without re-evaluating, so the disk identity is fixed HERE.
    # Same content e2e-prefetch.sh writes, so this stays a cached no-op.
    disks = {"disk1": "virtio-disk1"}
    if TWO_DISKS:
        disks["disk2"] = "virtio-disk2"
    if BESIDE:
        disks["beside"] = list(disks)
    (REPO / "hosts" / HOST / "disks.json").write_text(
        json.dumps(disks, indent=2) + "\n")
    # With prefetch (scripts/e2e-prefetch.sh) done, both steps are fast no-ops;
    # in hermetic mode --offline turns a missed prefetch into a loud failure.
    log("populating local cache (no-op when scripts/e2e-prefetch.sh ran)")
    paths = run([*NIX, "build", "--no-link", "--no-write-lock-file",
                 "--print-out-paths", f"{cfg}.toplevel", f"{cfg}.diskoScript"],
                cwd=REPO, capture_output=True, text=True).stdout.strip().splitlines()
    toplevel, disko_script = paths[-2], paths[-1]
    run([*NIX, "copy", "--to", f"file://{CACHE_DIR}?compression=none",
         f"{cfg}.toplevel", f"{cfg}.diskoScript"], cwd=REPO)
    # Publish the evaluated store paths next to the NARs: a hermetic guest
    # consumes these (disko + nixos-install --system) instead of re-running
    # the whole flake eval on emulated CPU — the single biggest source of
    # run-to-run variance this harness had.
    (CACHE_DIR / f"toplevel-{HOST}").write_text(toplevel + "\n")
    (CACHE_DIR / f"disko-script-{HOST}").write_text(disko_script + "\n")
    log(f"published pre-evaluated paths for {HOST}: {toplevel}")
    marker = CACHE_DIR / "hermetic"
    if HERMETIC:
        marker.write_text("1\n")
        log("hermetic: guest will use the local cache as its ONLY substituter")
    elif marker.exists():
        marker.unlink()
    log(f"serving {CACHE_DIR} on 0.0.0.0:{CACHE_PORT} (guest sees 10.0.2.2:{CACHE_PORT})")
    return subprocess.Popen(
        ["python3", "-c",
         "import http.server,socketserver,sys,os;os.chdir(sys.argv[1]);"
         "socketserver.ThreadingTCPServer.allow_reuse_address=True;"
         f"socketserver.ThreadingTCPServer(('0.0.0.0',{CACHE_PORT}),"
         "http.server.SimpleHTTPRequestHandler).serve_forever()",
         str(CACHE_DIR)],
        stdout=subprocess.DEVNULL, stderr=open(CACHE_LOG, "w"))


def foreign_content(kind: str) -> bytes:
    """The first 128 MiB of a partition of somebody else."""
    image = STATE / "foreign-content"
    run(["truncate", "-s", "128M", str(image)])
    if kind == "luks":
        run(["cryptsetup", "luksFormat", "-q", "--type", "luks2", "--pbkdf", "pbkdf2", "--pbkdf-force-iterations", "1000", str(image), "-"],
            input=b"somebody else's")
    else:
        run(["mkfs.ext4", "-q", str(image)])
        # A transaction in the journal that is not in the file system: jo, jw, jc open it, write and close.
        run(["debugfs", "-w", "-f", "-", str(image)], input=b"jo\njw -b 5000 /dev/zero\njc\n", stdout=subprocess.DEVNULL)
        if b"needs_recovery" not in run(["dumpe2fs", "-h", str(image)], capture_output=True).stdout:
            raise RuntimeError("the ext4 of the test has no journal to replay, so it would not show a mount")
    content = image.read_bytes()
    image.unlink()
    return content


def disk_with_data(disk: Path, serial: str, size: str, name: str, entry: str, kind: str) -> None:
    """A disk with one partition of somebody else, which FOREIGN remembers."""
    raw = disk.with_suffix(".raw")
    run(["truncate", "-s", size, str(raw)])
    run(["sfdisk", "-q", str(raw)], input=f"label: gpt\nname={name}, {entry}\n", text=True)
    p = json.loads(run(["sfdisk", "--json", str(raw)], capture_output=True, text=True).stdout)["partitiontable"]["partitions"][0]
    start, length, ends = p["start"] * 512, p["size"] * 512, 64 * 1024 * 1024
    with open(raw, "r+b") as f:
        f.seek(start)
        f.write(foreign_content(kind))
        f.seek(start + length - ends)
        f.write(os.urandom(ends))
        f.seek(start)
        digest = hashlib.sha256()
        for at in range(0, length, 1024 * 1024):
            digest.update(f.read(min(1024 * 1024, length - at)))
    line = next(ln for ln in run(["sfdisk", "--dump", str(raw)], capture_output=True, text=True).stdout.splitlines() if f'name="{name}"' in ln)
    FOREIGN[name] = (serial, digest.hexdigest(), " ".join(line[line.index("start="):].split()))
    run(["qemu-img", "convert", "-f", "raw", "-O", "qcow2", str(raw), str(disk)])
    raw.unlink()
    log(f"{serial}: {name}: {FOREIGN[name][2]}, sha256 {digest.hexdigest()[:16]}...")


def expect_foreign_untouched(ask, phase: str) -> None:
    """Each partition of FOREIGN: every byte, and its entry in the partition table."""
    for name, (serial, sha, entry) in FOREIGN.items():
        out = " ".join(ask(f"sfdisk --dump /dev/disk/by-id/virtio-{serial} | grep {name}; sha256sum /dev/disk/by-partlabel/{name}").split())
        if entry not in out or sha not in out:
            raise RuntimeError(f"{phase}: the partition {name} of {serial} is not as it was. Before: {entry}, sha256 {sha}. Now: {out}")
        log(f"{phase}: {name} on {serial} untouched: same bytes, same entry")


def setup_state() -> None:
    # Fresh slate: stale TPM state or firmware vars would taint the lifecycle.
    if TPM_DIR.exists():
        run(["rm", "-rf", str(TPM_DIR)])
    STATE.mkdir(parents=True, exist_ok=True)
    TPM_DIR.mkdir(parents=True, exist_ok=True)
    # shutil instead of `cp --no-preserve=mode`: BSD cp (macOS) lacks the flag.
    shutil.copyfile(VARS_TEMPLATE, VARS)
    os.chmod(VARS, 0o644)
    if REMOTE:
        shutil.copyfile(CODE, CODE_USED)
        os.chmod(CODE_USED, 0o444)
    # luna's disko sizes sys=100G + ESP + store(rest); qcow2 is thin so the
    # large virtual size costs almost nothing until written.
    size = os.environ.get("E2E_DISK_SIZE", "128G")
    if BESIDE:
        # The type is that of /home, which systemd mounts by itself unless it is told not to (modules/tpm-unlock.nix).
        disk_with_data(DISK, "disk1", size, "photos",
                       'start=2048, size=512MiB, type=933AC7E1-2EB4-4F13-B844-0E14E2AEF915, attrs="LegacyBIOSBootable"', "ext4")
        if TWO_DISKS:
            disk_with_data(DISK2, "disk2", size, "vault", "start=20GiB, size=256MiB", "luks")
    else:
        run(["qemu-img", "create", "-f", "qcow2", str(DISK), size],
            stdout=subprocess.DEVNULL)
        if TWO_DISKS:  # terra: second disk for the ZFS mirror
            run(["qemu-img", "create", "-f", "qcow2", str(DISK2), size],
                stdout=subprocess.DEVNULL)
    if not SSH_KEY.exists():
        run(["ssh-keygen", "-t", "ed25519", "-N", "", "-q", "-f", str(SSH_KEY)])


def start_swtpm() -> subprocess.Popen:
    if REMOTE:
        p = subprocess.Popen(vm_ssh("swtpm", str(TPM_DIR)), stdin=subprocess.DEVNULL)
        for _ in range(100):  # qemu must not start before the socket exists
            if (TPM_DIR / "swtpm.sock").exists():
                return p
            time.sleep(0.1)
        raise RuntimeError("swtpm on the VM host: socket never appeared")
    return subprocess.Popen([
        "swtpm", "socket", "--tpm2",
        "--tpmstate", f"dir={TPM_DIR}",
        "--ctrl", f"type=unixio,path={TPM_DIR}/swtpm.sock",
    ])


def disko_cryptsetup_path() -> str | None:
    """The exact cryptsetup the diskoScript calls (it pins its own PATH)."""
    cfg = f"{FLAKE}#nixosConfigurations.{HOST_ATTR}.config.system.build.diskoScript"
    ds = subprocess.run(
        [*NIX, "build", cfg, "--no-link", "--print-out-paths", "--no-write-lock-file"],
        cwd=REPO, capture_output=True, text=True, check=True,
    ).stdout.strip().splitlines()[-1]
    # One store-path component (no ':' from PATH, no '/'): <hash>-cryptsetup-X-bin
    m = re.search(r"/nix/store/[^:/]*cryptsetup-[\d.]+-bin", Path(ds).read_text())
    return m.group(0) if m else None


def inject_fast_kdf(cs_bin: str) -> None:
    """Test-only: shim disko's cryptsetup so luksFormat uses a cheap, FIXED KDF, and
    luksAddKey (the installer's recovery slot; the ISO's cryptsetup is the same store path).

    argon2id mis-benchmarks and thrashes under nested KVM (the vCPU gets
    descheduled mid-measurement), hanging luksFormat for many minutes; on real
    hardware this path is never taken. We realize the exact cryptsetup the
    diskoScript uses from the local cache, then bind-mount a wrapper over its
    binary that forces fixed argon2 params. disko.nix and the installed system
    stay untouched (the key is 128-bit random, so KDF cost is moot anyway).
    """
    real = f"{cs_bin}/bin/cryptsetup"
    script = f"""set -e
nix-store -r {cs_bin} --option substituters http://10.0.2.2:{CACHE_PORT} \
  --option require-sigs false >/dev/null 2>&1 || true
cp {real} /tmp/cryptsetup.real
cat > /tmp/cs-wrap <<'EOF'
#!/bin/sh
for a in "$@"; do
  if [ "$a" = luksFormat ] || [ "$a" = luksAddKey ]; then
    exec /tmp/cryptsetup.real --pbkdf argon2id --pbkdf-memory 131072 \
      --pbkdf-force-iterations 4 "$@"
  fi
done
exec /tmp/cryptsetup.real "$@"
EOF
chmod +x /tmp/cs-wrap /tmp/cryptsetup.real
mount --bind /tmp/cs-wrap {real}
echo CSWRAP_OK
"""
    out = ssh_iso(script)
    print(out)
    if "CSWRAP_OK" not in out:
        raise RuntimeError("failed to inject fast-KDF cryptsetup shim")


def remove_fast_kdf(cs_bin: str) -> None:
    """Undo the shim once disko is done, BEFORE nixos-install copies the closure.

    The shim bind-mounts a wrapper over cryptsetup's store binary; that mutates
    a content-addressed store path, so copying it into /mnt fails with a fatal
    'hash mismatch' (in hermetic mode the local cache is the ONLY substituter,
    so there is no clean copy to fall back to and the install wedges). disko
    only needs the shim for its one luksFormat, so we drop the bind-mount the
    moment partitioning finishes — the path reverts to the ISO's real binary
    and the closure copy sees the correct hash.
    """
    real = f"{cs_bin}/bin/cryptsetup"
    out = ssh_iso(f"umount {real} 2>/dev/null || umount -l {real} 2>/dev/null; "
                  f"grep -q {real} /proc/mounts && echo STILL_MOUNTED || echo CSWRAP_REMOVED")
    print(out)
    if "CSWRAP_REMOVED" not in out:
        raise RuntimeError("failed to remove fast-KDF shim before closure copy")


def wait_iso_ssh(timeout: int = 120) -> None:
    """The installer menu only waits for DHCP; sshd on the ISO can come up a
    few seconds later. Poll it rather than assume."""
    deadline = time.time() + timeout
    while time.time() < deadline:
        try:
            if "ISO_SSH_OK" in ssh_iso("echo ISO_SSH_OK"):
                return
        except Exception:
            pass
        time.sleep(3)
    raise RuntimeError("ISO sshd did not come up")


def choose_disk(child: pexpect.spawn, beside: str) -> None:
    """The first disk offered; on one that holds something, the first choice, which is `beside`."""
    child.expect(r"Select \(1-", timeout=60)
    child.sendline("1")
    if BESIDE:
        child.expect(r"This disk \[1-3\]:", timeout=60)
        if beside not in child.before:
            raise RuntimeError(f"the disk's screen does not offer {beside!r}:\n{child.before}")
        child.sendline("1")


def answer_menu(child: pexpect.spawn, beside: str = "") -> None:
    """The installer's menu, up to the start of the long part."""
    child.sendline("2" if HOST == "luna" else "1")  # luna single disk
    choose_disk(child, beside)
    if HOST == "terra":
        # terra is single-disk capable now; with a second disk present the
        # installer asks before using it as the mirror. The e2e tests the mirror.
        child.expect(r"Add a data mirror disk now\? \(yes/no\):", timeout=60)
        child.sendline("yes")
        choose_disk(child, beside)
    child.expect(r"Continue\? \(yes/no\):", timeout=60)
    said = child.before
    if BESIDE == ("ERASED" in said) or any(f"not touched: 1 {name}" not in said for name in FOREIGN):
        raise RuntimeError(f"what the installer says it will do is not what was chosen:\n{said}")
    child.sendline("yes")

    log("installer running disko + nixos-install (this pulls from caches)...")
    if child.expect([r"Installing NixOS", r"The installer exited with code \d+"], timeout=int(os.environ.get("E2E_DISKO_TIMEOUT", "900"))):
        raise RuntimeError(f"the installer stopped before the install:\n{child.before[-3000:]}")


def expect_foreign_pool_refused() -> None:
    """A ZFS pool of somebody else with the name of ours, on a third disk: disko would import it and
    write to it, so the installer has to refuse. Asked of its tool, with a loop device as the disk."""
    pool = "store" if HOST == "luna" else "tank"
    plan = " ".join(f"{role}:beside:virtio-{role}" for role in (("disk1", "disk2") if TWO_DISKS else ("disk1",)))
    out = ssh_iso(f"set -e; truncate -s 128M /tmp/pool; zpool create -R /run/foreign {pool} /tmp/pool; zpool export {pool}; "
                  f"loop=$(losetup -f --show /tmp/pool); udevadm settle; rc=0; "
                  f"phylactery-partitions check /etc/nixos-installer/hosts/{HOST}/partitions.json {plan} 2>&1 || rc=$?; "
                  f"losetup -d $loop; rm /tmp/pool; udevadm settle; echo LOOP $loop CHECK $rc")
    m = re.search(r"LOOP (\S+) CHECK (\d+)", out)
    if not m or m[2] != "1" or f"ZFS pool {pool}: {m[1]}" not in out:
        raise RuntimeError(f"a pool named {pool} on another disk was not refused:\n{out}")
    log(f"a foreign pool named {pool} on another disk: refused")


def fail_and_return(child: pexpect.spawn) -> None:
    """Ends the running install with an error, with everything still open and mounted, and starts
    the installer again from the console."""
    log("killing nix-env: this install has to fail")
    # [n]: the pattern must not match the shell that runs this line
    out = ssh_iso("for i in $(seq 300); do pkill -f '[n]ix-env --store /mnt' && echo KILLED && break; sleep 0.1; done")
    if "KILLED" not in out:
        raise RuntimeError(f"no nix-env of nixos-install to kill within 30 s: {out[-300:]}")
    child.expect(r"The install stopped before its end", timeout=120)
    child.expect(r"Enter to return to the console\.", timeout=60)
    if child.before.count("The others were not touched.") != len(FOREIGN) or "erased, and no usable system" in child.before:
        raise RuntimeError(f"the failed install says something else about the disks:\n{child.before}")
    print(ssh_iso("lsblk -o NAME,FSTYPE,PARTLABEL,MOUNTPOINTS; zpool list"))
    child.sendline("")
    screen = console_screen(child, timeout=120)
    save_console("stick-after-failed-install", screen)
    console_pick(child, screen, "install")
    # Up to the comma or the full stop: the name is on the console letter by letter, and `vd` is no disk.
    child.expect(r"These disks carry a Phylactery install: (\w+)[,.]", timeout=60)
    child.sendline(child.match.group(1))
    child.expect(r"Choice \[1-3\]:", timeout=300)


def drive_install(child: pexpect.spawn, cs_bin: str | None) -> str:
    """Drive the stick's console to the installer, then the real interactive
    menu; return the recovery passphrase."""
    log("waiting for the stick's console on the blank disks")
    screen = console_screen(child, timeout=300)
    save_console("stick-none-found", screen)
    expect_volumes(screen, "none_found", "stick on blank disks")
    console_pick(child, screen, "install")
    log("waiting for installer menu")
    child.expect(r"Choice \[1-3\]:", timeout=300)
    log("waiting for the ISO's sshd")
    wait_iso_ssh()
    capture_stick_status("stick-none-found")
    if cs_bin:
        log(f"injecting test-only fast-KDF cryptsetup shim over {cs_bin}")
        inject_fast_kdf(cs_bin)
    if BESIDE:
        expect_foreign_pool_refused()
    answer_menu(child, "Install in the free space. Not touched: 1.")
    if BESIDE:
        fail_and_return(child)
        answer_menu(child, "Replace phylactery's ")
    if cs_bin:
        # disko is done once the installer announces the install step; drop the
        # cryptsetup shim NOW, before the closure copy reads that store path.
        log("disko done -> removing fast-KDF shim before the closure copy")
        remove_fast_kdf(cs_bin)
    # An operator who looks whether the long part is alive. It must not answer the
    # question at the end: the installer would export the pools and reboot under main()'s
    # inspection of /mnt.
    child.sendline("")
    # copying the ~2.5 GB system closure into /mnt; generous ceiling.
    child.expect(r"RECOVERY PASSPHRASE", timeout=int(os.environ.get("E2E_INSTALL_TIMEOUT", "3600")))
    # The serial console emits CR-CR-LF, so allow >1 CR around the value line.
    child.expect(r"\r*\n\s+(\S+)\r*\n", timeout=30)
    passphrase = child.match.group(1).strip()
    log(f"captured recovery passphrase: {passphrase}")
    child.expect(r"Type its last 4 characters to reboot: ", timeout=120)
    return passphrase


def capture_status(phase: str) -> dict | None:
    """Save the installed system's status document (status/, #11) for this boot
    phase under STATE as status-<phase>.json: the captured fixtures of the state
    gallery (copy into test/fixtures/status/ with a `fixture` header). Runs the
    probe first so the document is of this moment, not the timer's last one.
    Returns the document, None when there is none to understand (logged)."""
    r = ssh_installed("systemctl start phylactery-status.service; cat /run/phylactery/status.json", timeout=120)
    if r.returncode != 0 or not r.stdout.strip():
        log(f"{phase}: status document NOT captured (exit {r.returncode}): {r.stderr.strip()[-300:]}")
        return None
    out = STATE / f"status-{phase}.json"
    out.write_text(r.stdout)
    try:
        doc = json.loads(r.stdout)
        log(f"{phase}: status document saved to {out}: probe {doc['probe']['state']}, "
            f"stage {doc['unlock'].get('stage')}, {len(doc['probe']['errors'])} probe error(s)")
        return doc
    except (json.JSONDecodeError, KeyError) as e:
        log(f"{phase}: status document saved to {out} but not understood: {e}")
        return None


def spawn_vm(iso: Path, with_cd: bool, cd_first: bool = False, append_log: bool = False) -> tuple[pexpect.spawn, Qmp]:
    cmd = qemu_cmd(with_cd=with_cd, iso=iso, cd_first=cd_first)
    if REMOTE:
        cmd = vm_ssh(*cmd)
    # echo off: over ssh the local pty stays cooked and would echo what we send
    child = pexpect.spawn(cmd[0], cmd[1:], echo=not REMOTE,
                          encoding="utf-8", codec_errors="replace", timeout=120)
    child.logfile = open(SERIAL_LOG, "a" if append_log else "w")
    return child, Qmp(QMP_SOCK)


def stick_phase(child: pexpect.spawn, qmp: Qmp, tpm: subprocess.Popen, iso: Path,
                passphrase: str) -> tuple[pexpect.spawn, Qmp, subprocess.Popen]:
    """Phase 5: the installed box powered off, the stick booted on its disks as an
    operator would. Unlock with the recovery passphrase, the page on :80, Verify
    backups. Returns the new (child, qmp, tpm) for main's cleanup.

    Secure Boot: the stick is unsigned, so the box's enforcing firmware refuses
    it; an operator turns Secure Boot off in the firmware setup first. OVMF has
    no such switch reachable from outside, so the harness resets the variable
    store to the setup-mode template: Secure Boot off for this boot, as on real
    hardware, but the enrolled keys are gone too (a real firmware keeps them).
    The lifecycle assertions are complete before this; nothing after needs them.
    """
    # Snapshots for Verify backups: sanoid's timer may not have fired within the
    # run, so run it once, as the timer would. luna's sanoid is prune-only.
    # luna's sanoid takes none, and without one Verify backups and the contract
    # check's verify-snapshot are not exercised: one dataset, one snapshot of it.
    # text: 300 MB that the pool's compression makes a few KB of (zeros would become holes,
    # which count nowhere), so a RAM pool sized from `referenced` runs out of space.
    # link: its target is on no machine; docker: a link to a directory.
    r = ssh_installed("set -e; pool=$(zpool list -H -o name | grep -v '^boot' | head -n1); ds=\"$pool/e2e-verify\"; "
                      "zfs create -o mountpoint=/e2e-verify \"$ds\"; cd /e2e-verify; "
                      "head -c 1048576 /dev/urandom > payload; echo e2e > small; "
                      "yes 'the restored data is not compressed' | head -c 300000000 > text; "
                      "ln -s /e2e/no/such/target link; mkdir dir; ln -s dir to-dir; sync; cd /; "
                      "zfs snapshot \"$ds@e2e\"; echo \"$ds@e2e\"; "
                      "zfs get -Hp -o value referenced,logicalreferenced \"$ds@e2e\"", timeout=60)
    if r.returncode != 0:
        raise RuntimeError(f"stick: creating the e2e snapshot exited {r.returncode}: {r.stderr[-500:]}")
    e2e_snap, referenced, logical = r.stdout.split()
    log(f"stick: e2e snapshot {e2e_snap}: 3 files, 2 links, {int(referenced) / 1e6:.0f} MB stored, {int(logical) / 1e6:.0f} MB uncompressed")
    if int(logical) < 300e6 or int(referenced) > 50e6:
        raise RuntimeError(f"stick: the e2e snapshot does not test the RAM pool's size: referenced {referenced}, logicalreferenced {logical}")
    r = ssh_installed("systemctl start sanoid.service; zfs list -H -t snapshot -o name", timeout=180)
    snaps = [ln for ln in r.stdout.splitlines() if "@" in ln]
    log(f"stick: sanoid ran (exit {r.returncode}); {len(snaps)} snapshot(s) on the box"
        + (": " + ", ".join(snaps[:5]) if snaps else ""))
    log("stick: powering the installed system off")
    try:
        ssh_installed("systemctl poweroff", timeout=10)  # drops the connection
    except subprocess.TimeoutExpired as e:
        log(f"stick: poweroff ssh did not return ({e}); waiting for qemu to exit anyway")
    child.expect(pexpect.EOF, timeout=300)
    child.logfile.close()
    child.close()
    qmp.quit()
    tpm.terminate()
    tpm.wait(timeout=30)
    if REMOTE:
        subprocess.run(vm_ssh("cleanup"), check=False)
    log("stick: Secure Boot off for the stick's boot: variable store reset to the setup-mode template")
    shutil.copyfile(VARS_TEMPLATE, VARS)
    os.chmod(VARS, 0o644)
    tpm = start_swtpm()
    time.sleep(1)
    child, qmp = spawn_vm(iso, with_cd=True, cd_first=True, append_log=True)
    out = (child, qmp, tpm)

    log("stick: waiting for the console on the installed disks")
    screen = console_screen(child, timeout=420)
    save_console("stick-locked", screen)
    expect_volumes(screen, "locked", "stick on the installed disks")
    if f"install of {HOST}" not in screen:
        raise RuntimeError(f"stick: the console does not name the install ({HOST}); screen:\n{screen}")
    wait_iso_ssh()
    capture_stick_status("stick-locked")

    console_pick(child, screen, "unlock")
    child.expect(r"Recovery passphrase", timeout=60)
    child.sendline(passphrase)
    screen = console_screen(child, timeout=900)   # argon2 per volume, read-only imports, the probe
    save_console("stick-opened", screen)
    expect_volumes(screen, "opened_readonly", "stick after Unlock")
    doc = capture_stick_status("stick-opened")
    if not doc or doc["probe"]["state"] == "failed":
        raise RuntimeError("stick: no document after Unlock, or its probe failed")
    if doc["host"]["role"] != HOST:
        raise RuntimeError(f"stick: the opened install's role is {doc['host']['role']!r}, expected {HOST!r}")
    for err in doc["probe"]["errors"]:
        log(f"stick: probe error after Unlock: {err['section']}: {err['operation']}: {err['message']}")
    # The stick reads the installed system's slots and record, not its Secure Boot state.
    if doc["unlock"].get("stage") != "slots_secured":
        raise RuntimeError(f"stick: the unlock stage is {doc['unlock'].get('stage')!r}, expected 'slots_secured'")
    log(f"stick: {doc['host']['name']} opened read-only; stage {doc['unlock'].get('stage')}, "
        f"pools {[p['name'] + ' ' + p['state'] for p in doc['pools'].get('items', [])]}")
    r = ssh_iso("curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1/; echo; "
                "curl -s http://127.0.0.1/status.json | head -c 160")
    if "200" not in r or '"schema_version"' not in r:
        raise RuntimeError(f"stick: the page or /status.json is not served on :80: {r[-400:]}")
    log("stick: page and /status.json served on :80")

    console_pick(child, screen, "verify_backups")
    i = child.expect([r"No snapshots in the imported pools\.", r"Number to verify, 0 to go back:"], timeout=600)
    if i == 0:
        log("stick: Verify backups found no snapshots (luna: prune-only sanoid, nothing received)")
        child.expect(r"Enter to return", timeout=30)
        child.sendline("")
        console_screen(child, timeout=120)
        log("STICK CONSOLE OK (no snapshot to verify): locked -> Unlock -> opened read-only, page served")
        return out
    offered = [ln.strip() for ln in (child.before or "").splitlines() if re.match(r"\s*\d+\) ", ln)]
    log("stick: datasets offered: " + "; ".join(offered))
    # terra has sanoid's snapshots of tank/docker beside it, so not always the first
    pick = next((ln.split(")")[0] for ln in offered if f") {e2e_snap.split('@')[0]}:" in ln), None)
    if pick is None:
        raise RuntimeError(f"stick: {e2e_snap} is not among the datasets offered: {offered}")
    child.sendline(pick)
    child.expect(r"Enter to return to the console\.", timeout=int(os.environ.get("E2E_VERIFY_TIMEOUT", "1800")))
    m = re.search(r"(equal|differs|no_files|incomplete|did_not_fit|restore_failed): \d+ files, \d+ equal, \d+ differ, \d+ s", child.before or "")
    log(f"stick: Verify backups said: {m.group(0) if m else (child.before or '')[-400:]}")
    child.sendline("")
    screen = console_screen(child, timeout=120)
    save_console("stick-verified", screen)
    doc = capture_stick_status("stick-verified")
    v = (doc or {}).get("verify_backups")
    if not v:
        raise RuntimeError("stick: the document carries no verify_backups after Verify")
    if v["result"] != "equal":
        raise RuntimeError(f"stick: Verify backups {v['result']}: {v['error']}; differing: {v['differing'][:10]}")
    if (v["snapshot"], v["files"], v["snapshot_b"]) != (e2e_snap, 5, int(logical)):
        raise RuntimeError(f"stick: Verify backups compared {v['files']} files and links of {v['snapshot']}, {v['snapshot_b']} B; expected 5 of {e2e_snap}, {logical} B")
    log(f"STICK CONSOLE OK: Unlock, page served, Verify backups equal: {v['files']} files, "
        f"{v['snapshot_b']} B restored into RAM in {v['seconds']} s")
    return out


def capture_diag(tag: str) -> None:
    """Dump comprehensive guest diagnostics to STATE/diag-<tag>.txt so a failure
    can be analysed offline (the old `journalctl | tail -15` hid the cause)."""
    cmd = (
        "echo '### secureboot'; "
        "od -An -tu1 -j4 /sys/firmware/efi/efivars/SecureBoot-8be4df61-93ca-11d2-aa0d-00e098032b8c 2>/dev/null; "
        "echo; echo '### lsblk'; lsblk -o NAME,LABEL,FSTYPE,MOUNTPOINT 2>/dev/null; "
        "echo '### crypttab (running system)'; cat /etc/crypttab 2>/dev/null; "
        "echo '### per-device LUKS tokens (is there a tpm2 token?)'; "
        "for d in sys data1 data2 store; do p=/dev/disk/by-partlabel/$d; "
        "  if [ -e \"$p\" ]; then echo \"--- $d ($p) ---\"; "
        "    cryptsetup luksDump \"$p\" 2>&1 | grep -iE 'tokens:|tpm2|keyslots:|[0-9]+: '; fi; done; "
        "echo '### tpm-auto-enroll unit (what NAME=DEVICE args it was invoked with)'; "
        "systemctl cat tpm-auto-enroll 2>/dev/null; "
        "echo '### tpm-auto-enroll status'; systemctl status tpm-auto-enroll --no-pager 2>/dev/null; "
        "echo '### FULL tpm-auto-enroll journal (all boots)'; "
        "journalctl -u tpm-auto-enroll --no-pager 2>/dev/null; "
        "echo '### systemd-cryptenroll lines'; journalctl --no-pager 2>/dev/null | grep -i cryptenroll; "
        "echo '### tpm/enroll/crypt errors'; "
        "journalctl --no-pager 2>/dev/null | grep -iE 'tpm|enroll|crypt' | grep -iE 'error|fail|invalid|refus|not '; "
    )
    try:
        out = ssh_installed(cmd, timeout=90).stdout
    except Exception as e:
        out = f"(diag capture failed: {e})"
    (STATE / f"diag-{tag}.txt").write_text(out)

    # FULL guest journal for this boot — every unit, incl. the initrd's unlock
    # attempts (the "internal logs"), not a filtered slice.
    try:
        journal = ssh_installed(
            "journalctl -b --no-pager -o short-precise 2>/dev/null", timeout=120).stdout
    except Exception as e:
        journal = f"(journal capture failed: {e})"
    (STATE / f"journal-{tag}.txt").write_text(journal)

    # snapshot the full serial console up to this point (survives later phases)
    try:
        SERIAL_LOG.exists() and shutil.copyfile(SERIAL_LOG, STATE / f"serial-{tag}.log")
    except Exception:
        pass
    log(f"detailed logs saved: diag-{tag}.txt ({len(out)}B), "
        f"journal-{tag}.txt ({len(journal)}B), serial-{tag}.log")


def stop_proc(p: subprocess.Popen, name: str, logfile: Path | None = None,
              zero_exit_expected: bool = False) -> None:
    """Stop a helper the harness started. One that already exited is reported
    with its code and log tail; the SIGTERM sent here is ours and is not.
    zero_exit_expected: exit 0 before the stop is ours too (swtpm: qemu shuts
    it down over the control socket when our QMP quit ends qemu)."""
    rc = p.poll()
    if rc == 0 and zero_exit_expected:
        return
    if rc is not None:
        tail = ""
        if logfile and logfile.exists():
            tail = "; log tail: " + logfile.read_text(errors="replace").strip()[-500:]
        log(f"{name} had exited on its own with code {rc}{tail}")
        return
    p.terminate()
    try:
        p.wait(timeout=10)
    except subprocess.TimeoutExpired:
        log(f"{name} did not stop 10 s after SIGTERM; killing it")
        p.kill()


def main() -> int:
    iso = build_iso()
    setup_state()
    cache = serve_local_cache()
    # The fast-KDF cryptsetup shim exists because argon2 mis-benchmarks under
    # NESTED KVM. Under hvf (native macOS, one virt level) the CPU is
    # near-native, the benchmark behaves, and skipping the shim also avoids
    # poisoning the store path for the later /mnt copy.
    cs_bin = disko_cryptsetup_path() if FAST_KDF else None
    if REMOTE:  # leftovers of an aborted run hold the TPM socket and the ssh port
        subprocess.run(vm_ssh("cleanup"), check=False)
    tpm = start_swtpm()
    time.sleep(1)

    child, qmp = spawn_vm(iso, with_cd=True)

    try:
        passphrase = drive_install(child, cs_bin)

        # Inspect/assert installer effects on /mnt before the reboot, and inject
        # the harness key so later phases can SSH into the installed system.
        log("installer finished; inspecting /mnt over the ISO ssh")
        pub = SSH_KEY.with_suffix(".pub").read_text().strip()
        print(ssh_iso(
            "set -x; "
            "findmnt -no SOURCE / ; "
            "ls -l /mnt/boot/LUKSKEY.BIN ; "
            "ls /mnt/boot/loader/entries/ 2>/dev/null ; "
            "ls /mnt/boot/EFI/Linux/ 2>/dev/null ; "
            "cat /mnt/boot/loader/loader.conf 2>/dev/null ; "
            "cryptsetup luksDump /dev/disk/by-partlabel/sys | grep -i tpm2 || echo NO_TPM2_TOKEN ; "
            f"mkdir -p /mnt/root/.ssh && chmod 700 /mnt/root/.ssh && "
            f"echo '{pub}' >> /mnt/root/.ssh/authorized_keys && "
            f"chmod 600 /mnt/root/.ssh/authorized_keys && echo KEY_INJECTED"
        ))

        expect_foreign_untouched(ssh_iso, "install")

        # Confirm the *real* installer pointed BootNext at the disk. We do NOT fix
        # up boot entries OR export the pool here on purpose: making the installer
        # boot unattended into a cleanly-imported pool is exactly what this test
        # must cover, so the installer has to do both itself (set_next_boot_to_esp
        # + finalize_disk). A previous version of this harness ran `zpool export`
        # itself, which masked a real installer bug -> terra dropped to emergency.
        log("checking the installer's BootNext (no harness fix-ups)")
        print(ssh_iso(
            "efibootmgr | grep -E '^(BootNext|BootOrder|Boot[0-9A-Fa-f]{4}\\* NixOS)'; "
            "echo CHECKED"))

        if STOP_AFTER == "install":
            log("E2E_STOP_AFTER=install -> stopping before reboot")
            return 0

        # Let the installer drive its own reboot: answer its question so it runs
        # finalize_disk (sync + umount + zpool export) and `reboot`. The CD stays
        # inserted so the ISO's shutdown binaries are reachable; BootNext steers
        # the firmware to the disk anyway. This exercises the real export path.
        log("typing the passphrase's last 4 characters -> installer exports the pool and reboots into the disk")
        child.sendline(passphrase[-4:])

        # ---- Phase 2: first disk boot, unattended unlock via the ESP key ---- #
        log("waiting for unattended first boot (must NOT prompt for a passphrase)")
        i = child.expect(
            [r"login:", r"(?i)enter passphrase", r"(?i)passphrase for",
             r"(?i)emergency mode", r"(?i)root account is locked"],
            timeout=420,
        )
        if i in (1, 2):
            raise RuntimeError("first boot prompted for a passphrase "
                               "-> firstboot profile was not selected")
        if i in (3, 4):
            raise RuntimeError("first boot dropped to EMERGENCY mode (no sshd) "
                               "-> a required mount/unlock failed; check the serial log")
        log("reached login prompt with no passphrase prompt -> ESP-key unlock OK")
        wait_installed_ssh()
        # The pool import is the exact thing that broke terra: disko creates it
        # under the ISO hostid, so without the installer's export it can't import
        # and the box drops to emergency (no sshd). Assert every pool is healthy.
        r = ssh_installed(
            "findmnt -no SOURCE / ; test -e /boot/LUKSKEY.BIN && echo KEY_PRESENT ; "
            "zpool list -Ho name,health || echo NO_POOLS ; "
            # The ZFS datasets must actually be MOUNTED, not just imported: a
            # disko/zfs-mount vs systemd .mount race left tank imported but /data
            # unmounted -> local-fs.target failed -> emergency. Print each target
            # mount so a regression is obvious and asserted below.
            "for m in /data /data/docker; do findmnt -no TARGET \"$m\" "
            "|| echo \"UNMOUNTED:$m\"; done ; "
            "ls /var/lib/sbctl/keys >/dev/null 2>&1 && echo SBKEYS_CREATED ; "
            "systemctl is-active secureboot-enroll || true ; "
            "journalctl -u secureboot-enroll --no-pager | tail -5"
        ).stdout
        print(r)
        pools = [ln.split() for ln in r.splitlines() if "ONLINE" in ln or "DEGRADED" in ln
                 or "FAULTED" in ln or "UNAVAIL" in ln]
        if not any(p and p[1] == "ONLINE" for p in pools):
            raise RuntimeError("phase2: no ZFS pool imported ONLINE "
                               "-> installer did not export the pool (emergency-mode bug)")
        if TWO_DISKS and "UNMOUNTED:" in r:
            raise RuntimeError("phase2: a ZFS dataset imported but did not MOUNT "
                               "-> disko/zfs-mount vs systemd .mount race (use "
                               "mountpoint=legacy)")
        # #13: the key on the ESP is a real first-boot key now (it opens every volume, and
        # the raw read below finds it), and the recovery passphrase is not on the ESP.
        k = subprocess.run(["ssh", "-i", str(SSH_KEY), *SSH_BASE, "cat /boot/LUKSKEY.BIN"],
                           capture_output=True, timeout=30)
        saved_key = k.stdout
        if k.returncode != 0 or len(saved_key) != 32:
            raise RuntimeError(f"phase2: LUKSKEY.BIN not read as 32 bytes: exit {k.returncode}, {len(saved_key)} bytes")
        # What a shell variable drops: catches disko's passwordFile coming back.
        if not saved_key.endswith(b"\0\n"):
            raise RuntimeError("phase2: LUKSKEY.BIN does not end in a NUL byte and a newline")
        if not all(opens_volumes(saved_key, "phase2: LUKSKEY.BIN").values()):
            raise RuntimeError("phase2: the first-boot key does not open every volume")
        if not all(opens_volumes(passphrase.encode(), "phase2: the recovery passphrase").values()):
            raise RuntimeError("phase2: the recovery passphrase does not open every volume")
        esp = on_raw_esp({"first-boot key": saved_key, "recovery passphrase": passphrase.encode()})
        if not esp["first-boot key"]:
            raise RuntimeError("phase2: LUKSKEY.BIN was not found on the raw ESP, so the search proves nothing")
        if esp["recovery passphrase"]:
            raise RuntimeError("phase2: the recovery passphrase is on the raw ESP")

        record_pcr7("phase2")  # SB still in setup mode; unlock is via the key file
        capture_status("phase2")

        if STOP_AFTER == "firstboot":
            return 0

        # ---- Phase 3: SB now enforcing -> firstboot unlocks via the key, then
        #      tpm-auto-enroll binds the TPM, wipes the key, clears the override ---- #
        reboot_and_expect_unattended(child, "phase3 (SB enforcing -> TPM bind)")
        # tpm-auto-enroll binds the LUKS devices SEQUENTIALLY (sys is bound
        # LAST) and is slow (argon2, ~20s), running in the background while we
        # reach the login prompt. Wait for the oneshot to finish before
        # asserting tokens — otherwise the check RACES the enrollment. terra
        # (3 devices, sys last) loses that race where luna (2) usually wins;
        # this was misdiagnosed as a terra bug until the full journal showed
        # sys does get bound, just after the premature check.
        log("waiting for tpm-auto-enroll to finish (avoids racing the bind)")
        ssh_installed(
            "for i in $(seq 1 300); do "
            "  [ \"$(systemctl show -p SubState --value tpm-auto-enroll 2>/dev/null)\" = exited ] "
            "  && break; sleep 1; done", timeout=320)
        capture_diag("phase3")  # full logs BEFORE any assertion can abort the run
        r = ssh_installed(
            "sb=$(od -An -tu1 -j4 "
            "  /sys/firmware/efi/efivars/SecureBoot-8be4df61-93ca-11d2-aa0d-00e098032b8c "
            "  2>/dev/null | tr -d ' '); echo \"SECUREBOOT=$sb\"; "
            "cryptsetup luksDump /dev/disk/by-partlabel/sys | grep -qi tpm2 "
            "  && echo TPM2_BOUND || echo TPM2_MISSING; "
            "test -e /boot/LUKSKEY.BIN && echo KEY_PRESENT || echo KEY_WIPED; "
            "journalctl -u tpm-auto-enroll --no-pager | tail -15"
        ).stdout
        print(r)
        if "SECUREBOOT=1" not in r:
            raise RuntimeError("phase3: Secure Boot is not enforcing after enrollment")
        if "TPM2_BOUND" not in r:
            raise RuntimeError("phase3: LUKS device was not bound to the TPM")
        if "KEY_WIPED" not in r:
            raise RuntimeError("phase3: first-boot key was not wiped after TPM bind")
        # #13, item 5: what was on the ESP opens nothing, and the passphrase never was there.
        # Catches: one secret for both again, or the slot removal dropped.
        if any(opens_volumes(saved_key, "phase3: the saved copy of LUKSKEY.BIN").values()):
            raise RuntimeError("phase3: the saved copy of LUKSKEY.BIN still opens a volume")
        if not all(opens_volumes(passphrase.encode(), "phase3: the recovery passphrase").values()):
            raise RuntimeError("phase3: the recovery passphrase no longer opens every volume")
        esp = on_raw_esp({"first-boot key": saved_key, "recovery passphrase": passphrase.encode()})
        if esp["recovery passphrase"]:
            raise RuntimeError("phase3: the recovery passphrase is on the raw ESP")
        if esp["first-boot key"]:
            raise RuntimeError("phase3: the deleted LUKSKEY.BIN can be read back from the raw ESP")
        r = ssh_installed("; ".join(f"echo {v}: $(phylactery-luks-slots /dev/disk/by-partlabel/{v})" for v in VOLUMES)
                          # start waits for the unit's own run and tells how it ended
                          + "; systemctl start tpm-unlock-status && echo STATUS_SECURED || echo STATUS_FAILED",
                          timeout=120).stdout
        print(r)
        if r.count("recovery_and_tpm") != len(VOLUMES) or "STATUS_SECURED" not in r:
            raise RuntimeError(f"phase3: not every volume holds exactly recovery + TPM, or tpm-unlock-status failed:\n{r}")

        record_pcr7("phase3")  # SB enforcing, TPM just bound to THIS PCR7
        capture_status("phase3")

        if STOP_AFTER in ("sb-enroll", "tpm-bind"):
            return 0

        # ---- Phase 4: clean default profile -> TPM-only unseal, no key file ---- #
        reboot_and_expect_unattended(child, "phase4 (TPM-only unlock)")
        r = ssh_installed(
            "findmnt -no SOURCE / ; "
            "findmnt /firstboot-key >/dev/null 2>&1 "
            "  && echo FIRSTBOOT_PROFILE || echo STEADY_PROFILE; "
            "test -e /boot/LUKSKEY.BIN && echo KEY_PRESENT || echo KEY_WIPED; "
            "cryptsetup luksDump /dev/disk/by-partlabel/sys | grep -qi tpm2 "
            "  && echo TPM2_BOUND || echo TPM2_MISSING; "
            "cat /run/phylactery/volume-check; journalctl -b -u 'phylactery-volume-check*' -o cat --no-pager; "
            "systemctl is-active tpm-unlock-status"
        ).stdout
        print(r)
        # #12: the initrd checked every volume of this boot against the signed list.
        if "state=checked" not in r:
            raise RuntimeError("phase4: the initrd did not check the volumes")
        # The key is gone, so reaching login proves the TPM released the key; the
        # steady (non-firstboot) profile proves the override was cleared.
        if "STEADY_PROFILE" not in r:
            raise RuntimeError("phase4: still booting the firstboot profile (override not cleared)")
        if "KEY_WIPED" not in r or "TPM2_BOUND" not in r:
            raise RuntimeError("phase4: unexpected state (key present or TPM token missing)")
        expect_foreign_untouched(lambda cmd: ssh_installed(cmd, timeout=120).stdout, "phase4")
        record_pcr7("phase4")  # SB enforcing, unsealed via the TPM only
        doc = capture_status("phase4")
        if not doc or doc["unlock"].get("stage") != "secured":
            raise RuntimeError(f"phase4: the status document says {doc and doc['unlock'].get('stage')!r}, expected 'secured'")

        # Hard evidence: did PCR7 actually move? The bind boot (phase3) and the
        # TPM-unlock boot (phase4) must report the SAME PCR7 or the unseal in
        # phase4 could not have happened. Print all of them + the firmware's own
        # per-boot log so there's nothing to argue about.
        log("PCR7 per boot (phase3==phase4 is what TPM-only unlock requires):")
        for ph, v in PCR7_BY_PHASE.items():
            print(f"    {ph}: {v}")
        bind, unlock = PCR7_BY_PHASE.get("phase3"), PCR7_BY_PHASE.get("phase4")
        if bind and unlock:
            print(f"    phase3==phase4 ? "
                  f"{'YES - PCR7 stable across boots' if bind == unlock else 'NO - PCR7 CHURNED (firmware)'}")

        log("FULL LIFECYCLE OK: install -> unattended key unlock -> SB enroll "
            "-> TPM bind + first-boot slot removed + key wipe -> TPM-only unlock")
        if STOP_AFTER == "lifecycle":
            return 0

        if UPGRADE_TO:
            upgrade_phase(child)
            return 0

        # ---- New Secure Boot keys ---- #
        rekey_phase(child, passphrase)

        # ---- Phase 5: the stick on the installed box ---- #
        child, qmp, tpm = stick_phase(child, qmp, tpm, iso, passphrase)
        return 0
    finally:
        child.logfile.close()
        try:
            qmp.quit()
        except Exception as e:
            log(f"cleanup: QMP quit failed: {e!r}")
        try:
            child.terminate(force=True)
        except Exception as e:
            log(f"cleanup: terminating the qemu console child failed: {e!r}")
        stop_proc(tpm, "swtpm", zero_exit_expected=True)
        if REMOTE:
            c = subprocess.run(vm_ssh("cleanup"), check=False, capture_output=True, text=True)
            if c.returncode != 0:
                log(f"cleanup on the VM host exited {c.returncode}: {c.stderr.strip()[-500:]}")
        if cache:
            stop_proc(cache, "cache server", CACHE_LOG)
        log(f"serial log: {SERIAL_LOG}")


if __name__ == "__main__":
    sys.exit(main())
