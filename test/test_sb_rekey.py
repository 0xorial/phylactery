"""phylactery-sb-rekey without a VM: real certificates, signatures, rename-exchange and nix-env (a store
of its own); stubs for the machine around it, which do what the real tools do as far as the tool sees it.
Every command and every file it changes is a place where the power can go, or the tool be killed: the run is
cut before each of them, once, and run again.

Wrong changes it catches: an order in which some cut leaves an ESP whose images the firmware of
that moment refuses, or no key set in <pki>/keys; a run that does not finish what a cut one
began; anything changed after a refusal, a wrong passphrase or an answer that is not yes; an old
image, generation or private key left at the end; the old key left in the firmware taken for
a finished re-key; the old keys deleted before the firmware has the new ones or before the volumes are
bound; the volumes bound in the boot that wrote the keys into the firmware, whose PCR 7 is not that of the next
start; a firmware that refuses the new keys taken for one that has them; a switch let through while the images need both signatures, or with keys that the firmware does
not hold; one refused that would start; no way back after a switch that was refused; a lab machine taken for
a production one while a lab image with the new signature is there; a way back that is cut and leaves a default entry
that the firmware refuses; a next step that does nothing on this firmware, or that names one start at the console less; a volume that only the TPM opens and nobody
named; an old TPM slot left in a header when the old keys go.
With real firmware, a TPM and lanzaboote: test/secureboot-rekey.py.
Usage: pytest test_sb_rekey.py; env SB_REKEY (the tool), EFI_BINARY (any PE image to sign)
"""
import base64
import importlib.util
import json
import os
import re
import shutil
import subprocess
import textwrap
import uuid
from pathlib import Path

import pytest

spec = importlib.util.spec_from_file_location("sb_rekey", os.environ["SB_REKEY"])
tool = importlib.util.module_from_spec(spec)
spec.loader.exec_module(tool)
GUID = tool.HIERARCHY
NUMBER = 4   # the generation that runs


class Cut(BaseException):
    """The power goes. Not an Exception: nothing in the tool may catch it."""


def key_set(where):
    for name in GUID:
        (where / name).mkdir(parents=True)
        subprocess.run(["openssl", "req", "-new", "-x509", "-newkey", "rsa:2048", "-nodes", "-subj", f"/CN={where.name} {name}",
                        "-keyout", where / name / f"{name}.key", "-out", where / name / f"{name}.pem"], check=True, capture_output=True)
        variable(where / "efi" / f"{name}-{GUID[name]}", name, where)


def variable(path, name, *sets):
    """A firmware variable with the certificates of these sets, one signature list each."""
    data = b"\x27\0\0\0"
    for s in sets:
        cert = tool.der(s / name / f"{name}.pem")
        data += tool.X509 + b"".join(x.to_bytes(4, "little") for x in (28 + 16 + len(cert), 0, 16 + len(cert))) + bytes(16) + cert
    path.parent.mkdir(exist_ok=True)
    path.write_bytes(data)


@pytest.fixture(scope="session")
def key_sets(tmp_path_factory):
    d = tmp_path_factory.mktemp("sets")
    for name in ("old", "new", "third"):
        key_set(d / name)
    return d


@pytest.fixture(scope="session")
def built(tmp_path_factory):
    """nix build of a system, as a function of what it says about itself (None: from before it did), in a
    store of its own: the system and its first-boot specialisation, each a store path."""
    d = tmp_path_factory.mktemp("nix")
    os.environ.update({f"NIX_{k}_DIR": str(d / k.lower()) for k in ("STORE", "STATE", "LOG", "CONF", "DATA")}, NIX_REMOTE="", CACHE=str(d))
    done = {}

    def add(name, build, specialisation=None):
        tree = d / "trees" / f"nixos-system-{name}-{len(done)}-{'child' if specialisation is None else 'parent'}"
        (tree / "specialisation").mkdir(parents=True)
        (tree / "init").write_text(name)
        if specialisation:
            (tree / "specialisation/firstboot").symlink_to(specialisation)
        if build is not None:
            (tree / "phylactery-build").write_text(build)
        return Path(subprocess.run(["nix-store", "--add", tree], check=True, capture_output=True, text=True).stdout.strip())

    def system(name, build="volume-check=1\nlab=0\n", firstboot=None):
        if (name, build, firstboot) not in done:
            done[name, build, firstboot] = add(name, build, add(name, firstboot or build))
        return done[name, build, firstboot]
    return system


LAB = "volume-check=1\nlab=1\n"


def signed_by(image, keys):
    return subprocess.run(["sbverify", "--cert", keys / "db/db.pem", image], capture_output=True).returncode == 0


STUBS = {
    # The new sets come ready-made: three RSA keys take seconds. reset: the firmware takes the deletion of the platform key
    # when that key signed it. reset-refused, reset-ignored: one that does not; setup-late: SetupMode changes at the next start,
    # when the key was deleted and when one went in.
    "sbctl": """
        if [ "$1" = create-keys ]; then
          mkdir -p "$(dirname "$3")"; s=new; [ "$(cat "$ROOT/pki/keys/db/db.pem")" != "$(cat "$SETS/new/db/db.pem")" ] || s=third
          for n in PK KEK db; do mkdir -p "$3/$n"; cp "$SETS/$s/$n"/* "$3/$n"; done; exit
        fi
        [ "$1 $3" = "--config reset" ]; pk="$(echo "$ROOT"/efi/PK-*)" keydir="$(sed -n 's/^keydir: //p' "$2")"
        [ -e "$ROOT/mutable" ] || { echo "File is immutable: $pk"; exit 1; }
        [ ! -e "$ROOT/reset-ignored" ] || exit 0
        if [ -e "$ROOT/reset-refused" ] || ! openssl x509 -in "$keydir/PK/PK.pem" -outform der | cmp - <(tail -c +49 "$pk"); then
          echo "could not reset PK: permission denied" >&2; exit 1
        fi
        unlink "$pk"
        [ -e "$ROOT/setup-late" ] || printf '\\6\\0\\0\\0\\1' > "$(echo "$ROOT"/efi/SetupMode-*)" """,
    "chattr": '[ "$1" = -i ] && [ -e "$2" ] && touch "$ROOT/mutable"',
    # secureboot-enroll.service (modules/secure-boot.nix); keys-stop: it fails after so many of the variables.
    "secureboot-enroll": """
        cd "$ROOT/efi"; is() { [ "$(od -An -tu1 -j4 "$1"-*)" -eq "$2" ]; }
        say() { echo "$*" >> "$ROOT/journal"; }
        if is SecureBoot 1 && ! is SetupMode 1; then say "Secure Boot already enabled, skipping enrollment"; exit 0; fi
        if ! is SetupMode 1; then say "setup mode is disabled"; exit 1; fi
        for s in old new third; do cmp -s "$SETS/$s/db/db.pem" "$ROOT/pki/keys/db/db.pem" && break; done
        left=3; [ ! -e "$ROOT/keys-stop" ] || left="$(cat "$ROOT/keys-stop")"
        for n in db KEK PK; do
          [ "$left" -gt 0 ] || { say "sbctl enroll-keys failed with exit 1. Its output:"; say "could not write $n"; exit 1; }
          left=$((left - 1)); cp "$SETS/$s/efi/$n-"* .
        done
        [ -e "$ROOT/setup-late" ] || printf '\\6\\0\\0\\0\\0' > "$(echo SetupMode-*)"; say "Secure Boot keys enrolled successfully!" """,
    "systemctl": '[ "$*" = "restart secureboot-enroll" ]; secureboot-enroll || { echo "Job for secureboot-enroll.service failed" >&2; exit 1; }',
    "journalctl": '[ "$1" = --sync ] || tail -n 6 "$ROOT/journal"',
    "findmnt": '[ ! -e "$ROOT/no-esp" ]',
    # lzbt install --public-key P --private-key K TREE LINK...: the entries of these generations, and no
    # other file of lanzaboote's stays. An entry's name depends on the system and the key: one
    # that is there is not signed again. The boot loader is replaced when this key did not sign it, or
    # when the system has another version (newer-loader).
    "lzbt": """
        cert="$2" key="$4" tree="$5" keep=" "; shift 5
        signed() { # NAME INIT: the image of NAME signed with this key; made once, signing takes time
          local f; f="$CACHE/$(cat "$cert" - <<<"$2" | sha256sum | cut -c1-16).efi"
          if [ ! -e "$f" ]; then
            printf 'init=%s loglevel=4' "$2" > "$f.cmdline"
            objcopy --add-section .cmdline="$f.cmdline" --set-section-flags .cmdline=data,readonly --change-section-vma .cmdline=0x30000000 "$EFI_BINARY" "$f.unsigned"
            sbsign --key "$key" --cert "$cert" --output "$f" "$f.unsigned"
          fi
          cp "$f" "$tree/EFI/$1"
        }
        mkdir -p "$tree"/EFI/{Linux,nixos,systemd,BOOT} "$tree/loader"
        echo kernel > "$tree/EFI/nixos/kernel.efi"; echo timeout > "$tree/loader/loader.conf"
        for link in "$@"; do
          n="$(basename "$link")"; n="${n#system-}"; n="${n%-link}"
          for at in "" /specialisation/firstboot; do
            s="$(readlink -f "$link$at")"
            name="nixos-generation-$n${at:+-specialisation-firstboot}-$(cat "$cert" - <<<"$s" | sha256sum | cut -c1-8).efi"
            [ -e "$tree/EFI/Linux/$name" ] || signed "Linux/$name" "$s/init"
            keep+="$name "
          done
        done
        for f in "$tree"/EFI/Linux/nixos-*; do case "$keep" in *" $(basename "$f") "*) ;; *) unlink "$f" ;; esac; done
        for f in "$tree"/EFI/nixos/*; do [ "$(basename "$f")" = kernel.efi ] || unlink "$f"; done
        loader=loader; [ ! -e "$ROOT/newer-loader" ] || loader=newer-loader
        for f in systemd/systemd-bootx64.efi BOOT/BOOTX64.EFI; do
          [ -e "$tree/EFI/$f" ] && sbverify --cert "$cert" "$tree/EFI/$f" && grep -aq "init=$loader " "$tree/EFI/$f" || signed "$f" "$loader"
        done""",
    "cryptsetup": """
        case "$1 $2" in
          "open --test-passphrase") [ "$(cat "$4")" = recovery ] || { echo "No key available with this passphrase." >&2; exit 2; } ;;
          "isLuks --type") [ -d "$ROOT/luks/$(basename "$4")" ] && [ ! -e "$ROOT/luks/$(basename "$4")/version-1" ] ;;
          *) echo "stub cryptsetup: unexpected call: $*" >&2; exit 1 ;;
        esac""",
    "blkid": 'for d in "$ROOT"/luks/*; do echo "/dev/$(basename "$d")"; done',
    # A header is a directory luks/VOLUME: slot 0 the passphrase's, the others the TPM's, each with what it is bound to.
    "phylactery-luks-slots": """
        cd "$ROOT/luks/$(basename "$1")"; [ ! -e version-1 ]
        tpm="$(ls | grep -v '^0$' | paste -sd,)" other="$(ls | grep -x 0 || true)"
        case "$tpm|$other" in "|0") c=no_tpm ;; *"|") c=no_recovery ;; *,*) c=extra_slot ;; *) c=recovery_and_tpm ;; esac
        echo "$c ${tpm:--} ${other:--}" """,
    # The volume list and the slots are good in a boot with the PCR 7 they were made under.
    "phylactery-volume-list": """
        [ "$1" = slots ]; shift; now="$(cat "$ROOT/pcr7")"
        [ "$(cat "$ROOT/list")" = "$now" ] || { echo "the list was refused" >&2; exit 1; }
        for v in "$@"; do
          state=none
          for f in "$ROOT/luks/$(basename "${v#*=}")"/[1-9]*; do
            if [ "$(cat "$f")" = "$now" ]; then state=fits; elif [ "$state" = none ]; then state=other; fi
          done
          echo "${v%%=*} $state"
        done""",
    # As systemd-cryptenroll --wipe-slot=tpm2 for one volume after the other: the new slot, then the old ones go.
    # enroll-stops: the power goes after so many of these steps; no-wipe: an old slot cannot be removed.
    "tpm-enroll": """
        [ ! -e "$ROOT/no-tpm" ] || exit 1
        [ "$(cat "$RECOVERY_KEY_FILE")" = recovery ]
        echo "$*" >> "$ROOT/tpm-enroll.calls"; left=99 rc=0
        [ ! -e "$ROOT/enroll-stops" ] || left="$(cat "$ROOT/enroll-stops")"
        step() { [ "$left" -gt 0 ] || exit 137; left=$((left - 1)); }
        step; cp "$ROOT/pcr7" "$ROOT/list"
        for v in sys data; do
          d="$ROOT/luks/$v"; old="$(ls "$d" | grep -v '^0$' || true)"; new=$(($(ls "$d" | sort -n | tail -1) + 1))
          step; cp "$ROOT/list" "$d/$new"
          for s in $old; do
            step; if [ -e "$ROOT/no-wipe" ]; then echo "Failed to wipe slot $s, continuing" >&2; rc=1; else unlink "${d:?}/${s:?}"; fi
          done
        done
        exit $rc""",
}


class Box:
    def __init__(self, root, sets, built, monkeypatch):
        self.root, self.sets, self.built = root, sets, built
        self.esp, self.pki, self.efi, self.profiles = root / "esp", root / "pki", root / "efi", root / "profiles"
        for d in (self.esp, self.pki, self.efi, self.profiles, root / "bin", root / "run", root / "luks"):
            d.mkdir()
        for name, text in STUBS.items():
            p = root / "bin" / name
            p.write_text(f"#!{shutil.which('bash')}\nset -eu\nshopt -s nullglob\n" + textwrap.dedent(text) + "\n")
            p.chmod(0o755)
        monkeypatch.setenv("PATH", f"{root}/bin:{os.environ['PATH']}")
        monkeypatch.setenv("ROOT", str(root))
        monkeypatch.setenv("SETS", str(sets))
        monkeypatch.setenv("RECOVERY_KEY_FILE", str(root / "passphrase"))
        monkeypatch.setattr(os, "geteuid", lambda: 0)
        (root / "passphrase").write_text("recovery")
        shutil.copytree(sets / "old", self.pki / "keys")
        for n in (2, 3, NUMBER):
            (self.profiles / f"system-{n}-link").symlink_to(built(f"g{n}"))
        (self.profiles / "system").symlink_to(f"system-{NUMBER}-link")
        self.boot(built(f"g{NUMBER}"))
        self.firmware(sets / "old", sb=1)
        self.cfg = {"pki": str(self.pki), "db_key": str(self.pki / "keys/db/db.key"), "db_cert": str(self.pki / "keys/db/db.pem"),
                    "profile": str(self.profiles / "system"), "marker": str(root / "lab"), "esps": [str(self.esp)],
                    "install": str(root / "bin/lzbt"), "volumes": [["sys", "/dev/sys"], ["data", "/dev/data"]], "efivars": str(self.efi), "run": str(root / "run"), "boot_id": str(root / "boot_id")}
        self.lanzaboote()
        (self.esp / "EFI/nixos/initrd-of-2.efi").write_text("initrd")
        now = (root / "pcr7").read_text()
        (root / "list").write_text(now)
        for name in ("sys", "data"):
            self.volume(name, now)
        self.saved = root / "saved.efi"
        shutil.copy(next((self.esp / "EFI/Linux").glob("nixos-generation-2-*")), self.saved)

    def volume(self, name, *tpm, passphrase=True):
        """A LUKS volume with these TPM slots."""
        d = self.root / "luks" / name
        d.mkdir()
        for n, text in enumerate(("passphrase",) * passphrase + tpm, 0 if passphrase else 1):
            (d / str(n)).write_text(text)

    def tpm_slots(self):
        return {d.name: sorted(p.name for p in d.iterdir() if p.name != "0") for d in (self.root / "luks").iterdir()}

    def boot(self, system):
        """This boot runs that system."""
        (self.root / "run/booted-system").unlink(missing_ok=True)
        (self.root / "run/booted-system").symlink_to(system)

    def lanzaboote(self):
        """What a switch does to the ESP: every generation of the profile, signed with <pki>/keys."""
        subprocess.run([self.root / "bin/lzbt", "--public-key", self.pki / "keys/db/db.pem", "--private-key", self.pki / "keys/db/db.key", self.esp,
                        *sorted(self.profiles.glob("system-*-link"))], check=True, capture_output=True)

    def nixos_rebuild(self, system, action="switch", check=True):
        """`nixos-rebuild switch` or `boot` once the system is built, in its order: the profile, the check
        (left out: NIXOS_NO_CHECK=1), the ESP. What the check refuses stays in the profile. The refusal, or None."""
        subprocess.run(["nix-env", "--profile", self.profiles / "system", "--set", system], check=True, capture_output=True)
        if check:
            rc, why = self.main("--check-switch", str(system), action)
            if rc:
                return why
        self.lanzaboote()

    def current(self):
        """The number the profile points to."""
        return int(os.readlink(self.profiles / "system").split("-")[1])

    def sh(self, command):
        """A command as the owner types it."""
        r = subprocess.run(command, shell=True, capture_output=True, text=True)
        assert r.returncode == 0, f"{command}: exit {r.returncode}: {r.stderr}"
        return r.stdout

    def firmware(self, *sets, sb, setup=0, names=GUID):
        """The machine has started, with the certificates of these sets in PK, KEK and db."""
        for name, guid in GUID.items():
            path = self.efi / f"{name}-{guid}"
            path.unlink(missing_ok=True)
            if name in names and sets:
                variable(path, name, *sets)
        for name, value in (("SecureBoot", sb), ("SetupMode", setup)):
            (self.efi / f"{name}-{GUID['PK']}").write_bytes(b"\x06\0\0\0" + bytes([value]))
        self.measure()

    def measure(self):
        """What is new in each boot: its id, and PCR 7, which stays what it was when the machine started."""
        (self.root / "boot_id").write_text(f"{uuid.uuid4()}\n")
        (self.root / "pcr7").write_text(self.sh(f"cat {self.efi}/* | sha256sum"))
        (self.root / "mutable").unlink(missing_ok=True)

    def start(self):
        """Off and on, into the default entry. Does this start ask for the passphrase? Once it is up, secureboot-enroll runs.
        off: the owner has switched Secure Boot off, and it stays off whatever keys go in."""
        n = self.default()
        assert self.starts(n), f"the default entry, generation {n}, does not start"
        entries = (self.esp / "EFI/Linux").glob(f"nixos-generation-{n}-*")      # cut while the images went, only the -firstboot one can be left
        self.boot(tool.system_of(min(entries, key=lambda f: "specialisation" in f.name)))
        pk = (self.efi / f"PK-{GUID['PK']}").exists()
        for name, value in (("SecureBoot", pk and not (self.root / "off").exists()), ("SetupMode", not pk)):
            (self.efi / f"{name}-{GUID['PK']}").write_bytes(b"\x06\0\0\0" + bytes([value]))
        self.measure()
        asks = " fits\n" * 2 not in re.sub(r"(?m)^\w+", "", subprocess.run([self.root / "bin/phylactery-volume-list", "slots", "sys=/dev/sys", "data=/dev/data"],
                                                                           capture_output=True, text=True).stdout)
        subprocess.run([self.root / "bin/secureboot-enroll"])   # may fail: keys-stop
        return asks

    def refused_first_run(self):
        """The first run on a firmware that does not give up its platform key. It stays that way."""
        (self.root / "reset-refused").touch()
        rc, why = self.main()
        assert rc == 1 and "the firmware keeps its platform key" in why and "--firmware-setup" in why, why

    def holds(self):
        """The sets that PK, KEK and db have certificates of."""
        return {s: found for s in ("old", "new", "third") if (found := tool.Machine(self.cfg).enrolled(self.sets / s))}

    def to_the_end(self):
        """What the texts say from here: the tool, a reboot, the tool. Unattended after it."""
        for _ in range(4):
            rc, why = self.main()
            if not (self.pki / "rekey").exists():
                break
            assert rc == 0 or "Reboot: that start asks" in why or "Secure Boot is not on in this boot" in why, why
            assert self.start(), "no volume is bound, and it did not ask"
        assert (rc, why) == (0, "") and not self.start(), f"{why}: the start after it asks"

    def main(self, *argv, answer="yes"):
        """(exit code, last message) of one run."""
        r, w = os.pipe()
        os.write(w, answer.encode() + b"\n")
        os.close(w)
        with open(r) as f, pytest.MonkeyPatch.context() as mp:
            mp.setattr("sys.stdin", f)
            try:
                return tool.main(self.cfg, list(argv)), ""
            except tool.Failure as e:
                return 1, str(e)

    def everything(self):
        """All that a refused run must leave alone."""
        return {str(p.relative_to(self.root)): (os.readlink(p) if p.is_symlink() else p.read_bytes())
                for top in (self.esp, self.pki, self.profiles, self.efi, self.root / "luks") for p in sorted(top.rglob("*")) if p.is_file() or p.is_symlink()}

    def images(self):
        return sorted(p.name for p in (self.esp / "EFI/Linux").iterdir())

    def default(self):
        """The entry that the boot loader takes: the highest generation on the ESP."""
        return max(int(name.split("-")[2]) for name in self.images())

    def starts(self, number=NUMBER):
        """Would the firmware, as it is, start this box into this generation?"""
        path = self.efi / f"db-{GUID['db']}"
        off = not (self.efi / f"SecureBoot-{GUID['PK']}").read_bytes()[4] or not (self.efi / f"PK-{GUID['PK']}").exists()
        db = tool.certificates(path.read_bytes()[4:]) if path.exists() else set()
        ok = lambda f: off or any(signed_by(f, self.sets / s) for s in ("old", "new", "third") if tool.der(self.sets / s / "db/db.pem") in db)  # noqa: E731
        return all(ok(self.esp / "EFI" / f) for f in ("BOOT/BOOTX64.EFI", "systemd/systemd-bootx64.efi")) \
            and any(ok(p) for p in (self.esp / "EFI/Linux").glob(f"nixos-generation-{number}-*.efi"))


@pytest.fixture
def box(tmp_path, key_sets, built, monkeypatch):
    return Box(tmp_path, key_sets, built, monkeypatch)


@pytest.fixture
def finished(box):
    def check():
        assert not list(box.pki.glob("rekey*"))
        assert tool.der(box.pki / "keys/db/db.pem") == tool.der(box.sets / "new/db/db.pem")
        old = (box.sets / "old/db/db.key").read_bytes()
        assert not [p for p in box.root.rglob("*.key") if p.read_bytes() == old], "the old private key is still there"
        assert [p.name for p in box.profiles.iterdir() if "-" in p.name] == [f"system-{NUMBER}-link"]
        assert len(box.images()) == 2 and all(n.startswith(f"nixos-generation-{NUMBER}-") for n in box.images())
        assert sorted(p.name for p in (box.esp / "EFI/nixos").iterdir()) == ["kernel.efi"]
        assert not signed_by(box.saved, box.pki / "keys")
        assert box.starts()
    return check


ALL = ["PK", "KEK", "db"]


def test_the_whole_procedure(box, finished, capsys):
    before = box.everything()
    rc, why = box.main(answer="y")
    assert (rc, why) == (1, "no yes: nothing was changed.")
    out = capsys.readouterr().out
    assert "no way back to them: 2, 3;" in out and "nixos-generation-2-" in out
    assert "THE NEXT START WAITS AT THE CONSOLE FOR THE RECOVERY PASSPHRASE" in out.split("Type yes")[0]
    assert 'does not start until then ("Security Violation")' in out.split("Type yes")[0]
    assert box.everything() == before

    assert box.main() == (0, "")
    assert "systemctl reboot " in capsys.readouterr().out.split("Type yes")[1]
    for image in box.images():
        assert signed_by(box.esp / "EFI/Linux" / image, box.sets / "old") and signed_by(box.esp / "EFI/Linux" / image, box.sets / "new")
    assert box.holds() == {"new": ALL} and box.starts()
    # In the same boot: PCR 7 is the old one, and every slot fits it.
    waiting = box.everything()
    rc, why = box.main()
    assert rc == 1 and "Reboot: that start asks" in why
    rc, why = box.main("--undo")
    assert rc == 1 and "does not hold the old keys any more" in why
    assert box.main("--check-switch", str(box.built("g5")), "boot") == (0, "")
    assert box.everything() == waiting and not (box.root / "tpm-enroll.calls").exists()

    assert box.start()
    (box.root / "no-tpm").touch()
    rc, why = box.main()
    assert rc == 1 and "the old keys are kept" in why and (box.pki / "rekey/keys/db/db.key").exists()
    (box.root / "no-tpm").unlink()
    assert box.main() == (0, "")
    assert (box.root / "tpm-enroll.calls").read_text() == "--force\n"
    finished()
    assert not box.start()


@pytest.mark.parametrize("how", ["reset-refused", "reset-ignored"])
def test_a_firmware_that_keeps_its_platform_key(box, finished, how):
    (box.root / how).touch()
    for _ in range(2):      # the first run; a second one tries it again
        rc, why = box.main()
        assert rc == 1 and "Reset to\n     Setup Mode" in why and "Factory Key Provision" in why and "phylactery-sb-rekey --undo" in why, why
        assert ("permission denied" if how == "reset-refused" else "exit 0") in why
        assert box.holds() == {"old": ALL} and box.main("--check-switch", str(box.built("g5")), "boot")[0] == 1
        assert not box.start(), "the images start with the old keys, and the TPM opens the volumes"
    # at the firmware screen the owner deletes the platform key; the start after it enrolls
    (box.efi / f"PK-{GUID['PK']}").unlink()
    assert box.start() and box.holds() == {"new": ALL}
    rc, why = box.main()
    assert rc == 1 and "Secure Boot is not on in this boot" in why and "That start asks" in why
    assert box.start() and box.main() == (0, "")
    finished()
    assert not box.start()


@pytest.mark.parametrize("sb", [1, 0])
def test_a_firmware_that_takes_the_keys_later(box, finished, capsys, sb):
    """The first time it refused. 0: its owner has switched Secure Boot off since, and new keys do not switch it on."""
    box.refused_first_run()
    box.firmware(box.sets / "old", sb=sb)
    (box.root / "reset-refused").unlink()
    if not sb:
        (box.root / "off").touch()
    capsys.readouterr()
    assert box.main() == (0, "") and box.holds() == {"new": ALL}
    assert ("Secure Boot is switched off: switch it on there" in capsys.readouterr().out) == (not sb)
    why = box.main()[1]
    assert ("Reboot: that start asks" in why, "Secure Boot is not on in this boot" in why) == (bool(sb), not sb), why
    if not sb:      # a plain reboot all the same: this boot started with the new keys
        assert box.start()
        why = box.main()[1]
        assert "or it is switched off" in why and "this boot started before that" not in why and not (box.root / "tpm-enroll.calls").exists(), why
        (box.root / "off").unlink()
    assert box.start()
    box.to_the_end()
    finished()


def test_a_firmware_whose_db_was_deleted_and_that_keeps_its_platform_key(box):
    """The images start with Secure Boot off only, and there is no way back to the old keys."""
    box.refused_first_run()
    box.firmware(box.sets / "old", sb=0, names=["PK", "KEK"])
    rc, why = box.main()
    assert rc == 1 and "--firmware-setup" in why and "neither the old certificate nor the new one" in why and "--undo" not in why, why
    assert box.main("--undo")[0] == 1


@pytest.mark.parametrize("written", [0, 1, 2])
@pytest.mark.parametrize("then", ["again", "reboot", "undo"])
def test_the_platform_key_is_gone_and_the_new_keys_do_not_go_in(box, finished, capsys, written, then):
    (box.root / "keys-stop").write_text(str(written))
    for _ in range(2):
        rc, why = box.main()
        assert rc == 1 and f"could not write {['db', 'KEK', 'PK'][written]}" in why and "phylactery-sb-rekey, which tries it again" in why, why
        # The way into the firmware setup is a start that puts in the maker's keys: there they are deleted, too.
        assert "Factory Key Provision" in why.split("a reboot does too, unless")[1] and "delete the keys" in why.split("in place\nof a plain reboot")[1], why
        assert box.starts() and not (box.root / "tpm-enroll.calls").exists()
        # SecureBoot reads 1 still; the next start is one in setup mode
        assert box.main("--check-switch", str(box.built("g5")), "boot") == (0, "")
    if then == "undo":
        rc, why = box.main("--undo")
        if written:     # db has the new certificate already
            assert rc == 1 and "Go on instead" in why, why
        else:
            assert rc == 0 and not (box.pki / "rekey").exists()
            (box.root / "keys-stop").unlink()
            undone, said = box.everything(), capsys.readouterr().out
            rc, why = box.main()
            assert rc == 1 and "Secure Boot is not enforcing" in why and box.everything() == undone, why
            assert "Factory Key Provision" in said.split("When the restart fails")[1], said
            box.sh(re.search(r"systemctl restart secureboot-enroll", said)[0])
            assert box.holds() == {"old": ALL} and not box.start()
            return
    if then == "reboot":
        assert box.start()      # and it fails again
    (box.root / "keys-stop").unlink()
    if then == "reboot":
        assert box.start() and box.holds() == {"new": ALL}
    box.to_the_end()
    finished()


def test_a_firmware_whose_setup_mode_changes_at_the_next_start_only(box, finished, capsys):
    """0 after the platform key was deleted, and 1 after a new one went in."""
    (box.root / "setup-late").touch()
    for _ in range(2):
        rc, why = box.main()
        assert rc == 1 and "already enabled, skipping" in why and "Next: systemctl reboot; that start puts them in" in why and "tries it again" not in why, why
    assert box.start() and box.holds() == {"new": ALL}
    before = box.everything()
    rc, why = box.main()
    assert rc == 1 and "the new keys are in the firmware" in why and "are not in" not in why and box.everything() == before, why
    box.to_the_end()
    finished()


@pytest.mark.parametrize("off", [False, True])
def test_the_way_back_on_a_firmware_whose_setup_mode_changes_at_the_next_start_only(box, capsys, off):
    """secureboot-enroll skips until then: a restart does nothing, and the start that enrolls asks. off: its owner has
    switched Secure Boot off, and until it is on again every start asks."""
    (box.root / "setup-late").touch()
    if off:
        box.refused_first_run()
        (box.root / "reset-refused").unlink()
        box.firmware(box.sets / "old", sb=0)
        (box.root / "off").touch()
    assert "takes keys from the next start on" in box.main()[1]
    capsys.readouterr()
    assert box.main("--undo") == (0, "")
    said = capsys.readouterr().out
    assert "THIS START WAITS AT THE CONSOLE" in said and "restart secureboot-enroll" not in said and "Factory Key Provision" in said, said
    assert re.findall(r"(?m)^  systemctl reboot( --firmware-setup, and switch Secure Boot on)?", said) == ["", " --firmware-setup, and switch Secure Boot on" * off], said
    assert box.start() and box.holds() == {"old": ALL}
    (box.root / "off").unlink(missing_ok=True)
    assert not box.start()


@pytest.mark.parametrize("both", [["PK", "KEK", "db"], ["KEK", "db"], ["db"]])
def test_the_old_key_left_in_the_firmware_is_not_the_end(box, both):
    """Appended instead of replaced: what enrolling with --append does."""
    assert box.main() == (0, "")
    for sb in (0, 1):   # before the reboot after the enrollment, and after it
        box.firmware(box.sets / "new", sb=sb)
        for name in both:
            variable(box.efi / f"{name}-{GUID[name]}", name, box.sets / "old", box.sets / "new")
        rc, why = box.main()
        assert rc == 1 and "THE OLD KEYS ARE NOT GONE" in why and "db" in why
    assert not (box.root / "tpm-enroll.calls").exists() and (box.pki / "rekey/keys/db/db.key").exists()
    box.firmware(box.sets / "new", sb=1)
    assert box.main() == (0, "")


def test_the_new_keys_in_a_part_of_the_variables_are_not_the_end(box):
    assert box.main() == (0, "")
    box.firmware(box.sets / "new", sb=1, names=["PK", "db"])
    rc, why = box.main()
    assert rc == 1 and "holds the new keys in PK, db, and they belong into all three" in why
    assert not (box.root / "tpm-enroll.calls").exists() and (box.pki / "rekey/keys/db/db.key").exists()
    box.firmware(box.sets / "new", sb=1)
    assert box.main() == (0, "")


def test_a_volume_that_is_not_in_the_configuration(box, capsys):
    """Opened from the TPM by /etc/crypttab, say. New keys shut its slot, and the tool does not bind it again."""
    now = (box.root / "list").read_text()
    box.volume("journal", now, passphrase=False)
    box.volume("usb")
    box.volume("old-usb")
    (box.root / "luks/old-usb/version-1").touch()       # LUKS1 has no tokens, and the slot reader refuses it
    before = box.everything()
    rc, why = box.main()
    assert rc == 1 and "systemd-cryptenroll --unlock-tpm2-device=auto --password /dev/journal" in why and box.everything() == before, why
    assert "Type yes" not in capsys.readouterr().out
    (box.root / "luks/journal/0").write_text("passphrase")
    assert box.main() == (0, "")
    asked = capsys.readouterr().out.split("Type yes")[0]
    assert "/dev/journal" in asked and "usb" not in asked and "/dev/sys" not in asked
    box.firmware(box.sets / "new", sb=1)
    assert box.main() == (0, "")
    said = capsys.readouterr().out
    assert re.search("systemd-cryptenroll .*--wipe-slot=tpm2 .*/dev/journal", said) and "usb" not in said, said


def test_an_old_tpm_slot_that_stays(box):
    """systemd-cryptenroll writes the new slot first. When the old one cannot be removed the volume opens at the next
    start, and with the old certificates back in the firmware a saved image opens it too."""
    assert box.main() == (0, "")
    box.firmware(box.sets / "new", sb=1)
    (box.root / "no-wipe").touch()
    for _ in range(2):      # the second time every volume `fits`
        rc, why = box.main()
        assert rc == 1 and "old keys are kept" in why and (box.pki / "rekey/keys/db/db.key").exists()
    assert box.tpm_slots()["sys"] != ["2"] and "sys" in why and "cryptsetup luksKillSlot" in why, why
    (box.root / "no-wipe").unlink()
    assert box.main() == (0, "")
    assert {len(slots) for slots in box.tpm_slots().values()} == {1}


def test_the_enrollment_ends_at_any_step(tmp_path, key_sets, built, monkeypatch):
    for n in range(20):
        (tmp_path / str(n)).mkdir()
        box = Box(tmp_path / str(n), key_sets, built, monkeypatch)
        assert box.main() == (0, "")
        box.firmware(key_sets / "new", sb=1)
        (box.root / "enroll-stops").write_text(str(n))
        if box.main() == (0, ""):
            break
        assert (box.pki / "rekey/keys/db/db.key").exists() and box.starts(), f"after {n} steps"
        (box.root / "enroll-stops").unlink()
        assert box.main() == (0, ""), f"after {n} steps"
        assert {len(slots) for slots in box.tpm_slots().values()} == {1}, f"after {n} steps: {box.tpm_slots()}"
    assert n == 5, f"{n} steps"


def cut_at(box, monkeypatch, n, call):
    """Runs `call`; the power goes before the n-th change. True when it came that far."""
    count = 0

    def counted(f):
        def g(*a, **kw):
            nonlocal count
            count += 1
            if count == n:
                raise Cut
            return f(*a, **kw)
        return g
    with monkeypatch.context() as mp:
        for name in ("run", "put", "remove", "rename"):
            mp.setattr(tool, name, counted(getattr(tool, name)))
        try:
            assert call() == (0, "")
        except Cut:
            return True
    return False


def points(what, monkeypatch, make):
    """Every place of `what` ("first", "second", "undo", or "undo in setup mode") where the power can go."""
    n = 0
    while True:
        n += 1
        box = make(n)
        if what == "second":
            assert box.main() == (0, "") and box.start()
        if what == "undo":
            box.refused_first_run()
            assert box.nixos_rebuild(box.built("g5")) and box.current() == 5
        if what == "undo in setup mode":
            (box.root / "keys-stop").write_text("0")
            assert "the platform key is deleted, and the new keys are not in" in box.main()[1]
            (box.root / "keys-stop").unlink()
            (box.root / "newer-loader").touch()
            assert box.nixos_rebuild(box.built("g5")) is None and box.default() == 5
        (box.root / "lab").touch()
        if not cut_at(box, monkeypatch, n, lambda: box.main(*(["--undo"] if what.startswith("undo") else []))):
            break
        yield n, box
    assert n > 5, f"only {n} places"


@pytest.mark.parametrize("what,killed", [("first", False), ("first", True), ("second", False), ("undo", False)])
def test_interrupted_at_every_step(tmp_path, key_sets, built, monkeypatch, what, killed):
    """By the power, or killed and run again in the same boot."""
    def make(n):
        (tmp_path / str(n)).mkdir()
        return Box(tmp_path / str(n), key_sets, built, monkeypatch)
    for n, box in points(what, monkeypatch, make):
        assert (box.pki / "keys/db/db.key").exists(), f"cut {n}: no key set"
        assert box.starts(), f"cut {n}: the firmware refuses what is on the ESP"
        # A switch in this state signs with <pki>/keys: refused, or an image that starts now.
        marked = (box.root / "lab").exists()
        (box.root / "lab").unlink(missing_ok=True)
        refused = box.main("--check-switch", str(built("g5")), "boot")[0] == 1
        on_disk = next(s for s in ("old", "new") if tool.fingerprint(box.pki / "keys") == tool.fingerprint(key_sets / s))
        assert refused or "db" in box.holds().get(on_disk, ()) or not (box.efi / f"PK-{GUID['PK']}").exists(), f"cut {n}: a switch would sign with a key that is not enrolled"
        if marked:
            (box.root / "lab").touch()
        assert marked or box.holds() == {"new": ALL}, f"cut {n}: the marker went too early"
        if what == "undo":
            if (box.pki / "rekey").exists():
                assert box.main("--undo") == (0, ""), f"cut {n}"
            assert box.starts() and box.current() == NUMBER, f"cut {n}"
            assert tool.fingerprint(box.pki / "keys") == tool.fingerprint(key_sets / "old")
            (box.root / "lab").unlink()
            assert box.nixos_rebuild(built("g5")) is None and box.starts(5), f"cut {n}"
            continue
        if not killed:
            box.start()
        if (box.pki / "rekey").exists() or what == "first":
            box.to_the_end()
        else:   # only the leftover rekey.done: the next run, here one that is refused, deletes it
            box.main(answer="no")
        assert not list(box.pki.glob("rekey*")) and not (box.root / "lab").exists(), f"cut {n}"
        assert not signed_by(box.saved, box.pki / "keys") and box.starts() and len(box.images()) == 2


@pytest.mark.parametrize("then", ["again", "reboot"])
def test_the_way_back_interrupted_after_a_switch_in_setup_mode(tmp_path, key_sets, built, monkeypatch, then):
    """The platform key is deleted, the new keys are not in, and a switch passed: its image and its boot loader have the new
    signature alone. What goes into the firmware next is <pki>/keys, by a restart of the unit or by a start."""
    def make(n):
        (tmp_path / str(n)).mkdir()
        return Box(tmp_path / str(n), key_sets, built, monkeypatch)
    for n, box in points("undo in setup mode", monkeypatch, make):
        (box.root / "lab").unlink()
        if then == "reboot":
            box.start()
        else:
            if (box.pki / "rekey").exists():
                assert box.main("--undo") == (0, ""), f"cut {n}"
            box.sh("systemctl restart secureboot-enroll")
            assert box.holds() == {"old": ALL}, f"cut {n}"
        assert list(box.holds().values()) == [ALL], f"cut {n}: {box.holds()}"
        box.start()     # the first one that the firmware checks
        if (box.pki / "rekey").exists():
            if "old" in box.holds():
                assert box.main("--undo") == (0, ""), f"cut {n}"
            else:
                box.to_the_end()
        assert not box.start() and not list(box.pki.glob("rekey")), f"cut {n}"


def test_the_way_back_from_a_first_run_that_did_not_reach_the_firmware(tmp_path, key_sets, built, monkeypatch):
    """A firmware that looks at the first signature only refuses what the first run has written. After --undo nothing on the ESP has the
    new signature; where nothing had it before, the ESP is not touched, and the entries of the other generations stay."""
    def make(n):
        (tmp_path / str(n)).mkdir()
        return Box(tmp_path / str(n), key_sets, built, monkeypatch)

    def new(box):
        return [f.name for f in box.esp.rglob("*.efi") if f.parent.name != "nixos" and signed_by(f, key_sets / "new")]
    seen = set()
    for n, box in points("first", monkeypatch, make):
        if not (box.pki / "rekey").exists() or box.holds() != {"old": ALL}:
            continue
        written, before = bool(new(box)), sorted(box.images())
        assert box.main("--undo") == (0, "") and not new(box) and not box.start(), f"cut {n}"
        assert written or sorted(box.images()) == before, f"cut {n}"
        seen.add((written, len(before) > 2))
    assert seen >= {(False, True), (True, True), (True, False)}, seen


@pytest.mark.parametrize("stop", [False, True])
def test_new_keys_in_two_runs_while_secure_boot_is_switched_off(box, finished, capsys, stop):
    """stop: the enrollment fails once. The second run finds no platform key, and cannot tell a switch from a start in setup mode."""
    box.refused_first_run()
    box.firmware(box.sets / "old", sb=0)
    (box.root / "reset-refused").unlink()
    (box.root / "off").touch()
    if stop:
        (box.root / "keys-stop").write_text("0")
        assert box.main()[0] == 1
        (box.root / "keys-stop").unlink()
    capsys.readouterr()
    assert box.main() == (0, "")
    said = capsys.readouterr().out
    assert "systemctl reboot --firmware-setup" in said and ("switch it on there if it is off" in said) == stop, said
    (box.root / "off").unlink()
    assert box.start()
    box.to_the_end()
    finished()


def test_refusals_change_nothing(box):
    def refused(word, *argv):
        before = box.everything()
        rc, why = box.main(*argv)
        assert rc == 1 and word in why, why
        assert box.everything() == before, word
    refused("nothing to undo", "--undo")
    (box.root / "passphrase").write_text("mistyped")
    refused("does not open every volume: sys (/dev/sys): No key available with this passphrase.; data")
    (box.root / "passphrase").write_text("recovery")
    (box.root / "no-esp").touch()
    refused("the ESP is not mounted")
    (box.root / "no-esp").unlink()
    box.boot(box.built("g3"))
    refused(f"Reboot into generation {NUMBER}")
    box.boot(os.path.realpath(box.built(f"g{NUMBER}") / "specialisation/firstboot"))
    refused(f"Reboot into generation {NUMBER}, its entry without -firstboot")
    for n, build in ((5, "volume-check=0\nlab=0\n"), (6, None)):   # None: built before the file existed
        old = box.built("unchecked", build)
        assert box.nixos_rebuild(old) is None
        box.boot(old)
        refused(f"generation {n} does not check its volumes (#12)")
    box.sh(f"nix-env --profile {box.profiles}/system --switch-generation {NUMBER}")
    box.boot(box.built(f"g{NUMBER}"))
    signed = (box.root / "list").read_bytes()
    (box.root / "list").write_bytes(b"other")
    refused("the TPM does not open sys, data at the next start: the list was refused")
    (box.root / "list").write_bytes(signed)
    box.firmware(box.sets / "old", sb=0)
    refused("Secure Boot is not enforcing")
    box.firmware(box.sets / "new", sb=1)
    refused("rolled back, or restored, to before a re-key")
    box.firmware(box.sets / "old", sb=1)
    assert box.main() == (0, "")
    box.firmware(box.sets / "new", sb=1)
    refused("does not hold the old keys any more", "--undo")


COLLECTED = "nix-env --profile {0}/system --delete-generations old"   # what nix-collect-garbage -d does to the profile


@pytest.mark.parametrize("collected", [False, True])
def test_the_way_back_after_a_refused_switch(box, collected):
    """nixos-rebuild leaves the refused system in the profile, and the generation that runs is not the current one."""
    box.refused_first_run()
    why = box.nixos_rebuild(box.built("g5"))
    assert "Go on: phylactery-sb-rekey" in why and "waits at the console" in why and "no way back" in why and "phylactery-sb-rekey --undo" in why, why
    assert box.current() == 5
    if collected:
        box.sh(COLLECTED.format(box.profiles))
        assert [p.name for p in box.profiles.glob("*-link")] == ["system-5-link"]
    assert "phylactery-sb-rekey --undo" in box.main()[1]
    assert box.main("--undo") == (0, "")
    n = box.current()
    assert n == (6 if collected else NUMBER) and os.path.realpath(box.profiles / "system") == str(box.built(f"g{NUMBER}"))
    assert len(box.images()) == 2 and all(i.startswith(f"nixos-generation-{n}-") for i in box.images()) and box.starts(n)
    assert not any(signed_by(f, box.sets / "new") for f in box.esp.rglob("*.efi") if f.parent.name != "nixos")
    assert box.nixos_rebuild(box.built("g6")) is None and box.starts(box.current())


@pytest.mark.parametrize("collected", [False, True])
def test_a_first_run_after_a_refused_switch(box, finished, collected):
    """The refusal of a lab configuration names the tool. The refused generation is not on the ESP."""
    assert "phylactery-sb-rekey" in box.nixos_rebuild(box.built("lab", LAB)) and box.current() == 5
    if collected:
        box.sh(COLLECTED.format(box.profiles))
    before = box.everything()
    rc, why = box.main()
    assert rc == 1 and "Reboot" not in why and box.everything() == before, why
    box.sh(re.search(r"nix-env .*", why)[0])
    assert box.main() == (0, "")
    n = box.current()
    assert [p.name for p in box.profiles.glob("*-link")] == [f"system-{n}-link"] and box.starts(n)
    box.firmware(box.sets / "new", sb=1)
    assert box.main() == (0, "") and box.starts(n) and not signed_by(box.saved, box.pki / "keys")


def test_the_way_back_from_the_firstboot_entry(box):
    box.refused_first_run()
    assert box.nixos_rebuild(box.built("g5"))
    box.boot(os.path.realpath(box.built(f"g{NUMBER}") / "specialisation/firstboot"))
    assert box.main("--undo") == (0, "") and box.current() == NUMBER and box.starts()


def test_the_way_back_with_secure_boot_off(box, capsys):
    """A firmware that reads one signature refuses the images, and it has no entry that deletes the keys: its
    owner switched Secure Boot off. It holds the old keys all the same."""
    box.refused_first_run()
    box.firmware(box.sets / "old", sb=0)
    rc, why = box.main()
    assert rc == 1 and "--firmware-setup" in why and "phylactery-sb-rekey --undo" in why and "switch Secure Boot on" in why
    capsys.readouterr()
    assert box.main("--undo") == (0, "")
    assert "switch it on there if it is off" in capsys.readouterr().out
    box.firmware(box.sets / "old", sb=1)
    assert box.starts()


def test_a_switch_waits_for_the_firmware(box, capsys):
    """Refused while its image would not start, and no longer: a dead disk is taken out of the configuration by
    a switch, and the second run needs every disk of the configuration."""
    assert box.nixos_rebuild(box.built("g5")) is None
    assert box.main()[1].startswith("generation 5 is the current one") and box.main("--undo")[0] == 1
    box.boot(box.built("g5"))
    box.refused_first_run()
    for sb in (1, 0):   # 0: switched off, and the old keys are still in the firmware
        box.firmware(box.sets / "old", sb=sb)
        for action in ("switch", "boot"):
            assert "Go on: phylactery-sb-rekey" in box.nixos_rebuild(box.built("g6"), action)
    assert box.main("--check-switch", str(box.built("g6")), "test") == (0, "")   # signs nothing
    capsys.readouterr()
    box.firmware(sb=0, setup=1)
    assert box.nixos_rebuild(box.built("g6")) is None and "phylactery-sb-rekey has to run" in capsys.readouterr().err
    box.firmware(box.sets / "new", sb=1)
    assert box.starts(6) and box.nixos_rebuild(box.built("g7")) is None and box.starts(7)
    assert box.main() == (0, "")
    capsys.readouterr()
    assert box.nixos_rebuild(box.built("g8")) is None and box.starts(8) and capsys.readouterr().err == ""


def test_a_root_from_before_the_re_key(box, capsys):
    """Rolled back, or restored: the old set is on the disk again, and the firmware holds the new one."""
    def disk_has(name):
        shutil.rmtree(box.pki / "keys")
        shutil.copytree(box.sets / name, box.pki / "keys")
    assert box.main() == (0, "")
    box.firmware(box.sets / "new", sb=1)
    assert box.main() == (0, "")
    disk_has("old")
    for action in ("switch", "boot"):
        why = box.nixos_rebuild(box.built("g5"), action)
        assert why and "does not hold" in why and "rolled back" in why and "NIXOS_NO_CHECK" not in why and box.starts()
    assert box.main("--check-switch", str(box.built("g5")), "test") == (0, "")
    rc, again = box.main()
    assert rc == 1 and "rolled back" in again and "docs/sb-rekey.md" in again
    # one way on: the newer set from a copy
    disk_has("new")
    assert box.nixos_rebuild(box.built("g5")) is None and box.starts(5)
    # the other one: through the firmware screen with the old set, which starts the old images again
    disk_has("old")
    box.firmware(sb=0, setup=1)
    box.firmware(box.pki / "keys", sb=0)        # secureboot-enroll
    assert box.nixos_rebuild(box.built("g6")) is None
    box.firmware(box.pki / "keys", sb=1)
    assert box.starts(box.current()) and signed_by(box.saved, box.pki / "keys")


def test_an_install_has_no_firmware_to_ask(box):
    """nixos-install runs the check in a chroot; a BIOS machine has no such variables."""
    box.firmware(box.sets / "new", sb=0)
    assert box.nixos_rebuild(box.built("g5")) is None
    for path in box.efi.iterdir():
        path.unlink()
    assert box.nixos_rebuild(box.built("g6")) is None


def test_a_re_key_under_way_and_no_variable_can_be_read(box):
    """efivarfs is not mounted. A platform key that is not there would mean setup mode, where every switch passes."""
    box.refused_first_run()
    for path in box.efi.iterdir():
        path.unlink()
    rc, why = box.main("--check-switch", str(box.built("g5")), "boot")
    assert rc == 1 and "SetupMode" in why and "efivarfs is not mounted" in why, why


def test_lab_and_production_do_not_share_keys(box):
    """Lab or production, marker or none, as docs/sb-rekey.md has the table."""
    lab, production = box.built("lab", LAB), box.built(f"g{NUMBER}")

    def switch(system, action="switch"):
        before = box.everything()
        rc, why = box.main("--check-switch", str(system), action)
        assert box.everything() == before
        return why if rc else "passed"
    assert switch(production) == "passed"              # no marker: every install so far
    for action in ("switch", "boot", "test"):
        assert "not marked as a lab machine" in switch(lab, action) and "phylactery-sb-rekey" in switch(lab, action)
    # A specialisation is an entry of its own.
    assert "not marked as a lab machine" in switch(box.built("debug", firstboot=LAB))
    assert box.nixos_rebuild(lab) and box.current() == 5
    why = box.nixos_rebuild(production, "boot")        # this one would sign what stayed in the profile
    box.sh(re.search(r"nix-env .*", why)[0])
    assert box.nixos_rebuild(production) is None and box.starts(box.current())
    (box.root / "lab").touch()
    assert switch(lab) == "passed"
    assert "NIXOS_NO_CHECK=1 nixos-rebuild boot" in switch(production) and "phylactery-sb-rekey" in switch(production)
    # The way out, with the production generation the running one; a lab machine keeps its marker.
    assert box.main() == (0, "")
    box.firmware(box.sets / "new", sb=1)
    assert box.main() == (0, "") and not (box.root / "lab").exists()
    assert switch(production) == "passed"


@pytest.mark.parametrize("left", ["in the profile", "on the ESP", "on the ESP, its system collected"])
def test_from_lab_to_production_in_mid_re_key(box, capsys, left):
    """The other order than the documented one: the production configuration comes when the lab one has been
    signed with the new keys."""
    lab, production = box.built("lab", LAB), box.built("g6")
    (box.root / "lab").touch()
    assert box.nixos_rebuild(lab) is None
    box.boot(lab)
    box.refused_first_run()
    (box.root / "reset-refused").unlink()
    for names, action in ((["old"], "switch"), (["old"], "test"), (["new"], "switch")):
        box.firmware(*(box.sets / n for n in names), sb=1)
        why = box.nixos_rebuild(production, action)
        assert why and "phylactery-sb-rekey" in why and "NIXOS_NO_CHECK" not in why, why
    box.nixos_rebuild(production, check=False)      # done all the same
    box.boot(production)
    if left != "in the profile":
        box.sh(f"nix-env --profile {box.profiles}/system --delete-generations 5")
    if "collected" in left:
        for image in (box.esp / "EFI/Linux").glob("nixos-generation-5-*"):
            image.write_bytes(image.read_bytes().replace(b"nixos-system-lab", b"nixos-system-gon"))
    capsys.readouterr()
    assert box.main() == (0, "")
    said = capsys.readouterr().out
    assert (box.root / "lab").exists() and ("generation 5" if left == "in the profile" else "nixos-generation-5-") in said and "once more" in said, said
    # Once more, and the lab images are shut out.
    lab_image = box.root / "lab.efi"
    shutil.copy(next((box.esp / "EFI/Linux").glob("nixos-generation-5-*")), lab_image)
    assert box.main() == (0, "") and not [i for i in box.images() if "generation-5" in i]
    box.firmware(box.sets / "third", sb=1)
    assert box.main() == (0, "") and not (box.root / "lab").exists() and not signed_by(lab_image, box.pki / "keys")
    assert box.nixos_rebuild(box.built("g7")) is None and box.starts(box.current())


def test_a_lab_machine_stays_one(box):
    (box.root / "lab").touch()
    assert box.nixos_rebuild(box.built("lab", LAB)) is None
    box.boot(box.built("lab", LAB))
    assert box.main() == (0, "")
    box.firmware(box.sets / "new", sb=1)
    assert box.main() == (0, "") and (box.root / "lab").exists()


def test_a_switch_at_work_is_not_disturbed(box):
    (box.root / "run/nixos").mkdir()
    with subprocess.Popen(["flock", box.root / "run/nixos/switch-to-configuration.lock", "sh", "-c", "echo held; exec sleep 20"], stdout=subprocess.PIPE) as p:
        p.stdout.readline()
        before = box.everything()
        rc, why = box.main()
        p.kill()
    assert rc == 1 and "a switch of the system is at work" in why and box.everything() == before
