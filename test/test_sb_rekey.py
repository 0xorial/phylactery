"""phylactery-sb-rekey without a VM: real certificates, signatures, rename-exchange and nix-env (a store
of its own); stubs for the machine around it, which do what the real tools do as far as the tool sees it.
Every command and every file it changes is a place where the power can go: the run is cut before each of
them, once, and run again.

Wrong changes it catches: an order in which some cut leaves an ESP whose images the firmware of
that moment refuses, or no key set in <pki>/keys; a run that does not finish what a cut one
began; anything changed after a refusal, a wrong passphrase or an answer that is not yes; an old
image, generation or private key left at the end; the old key left in the firmware taken for
a finished re-key; the old keys deleted before the firmware has the new ones or before the volumes are
bound; a switch let through while the images need both signatures, or with keys that the firmware does
not hold; one refused that would start; no way back after a switch that was refused; a lab machine taken for
a production one while a lab image with the new signature is there; a volume that only the TPM opens and nobody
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
    # The new sets come ready-made: three RSA keys take seconds.
    "sbctl": 'mkdir -p "$(dirname "$3")"; s=new; [ "$(cat "$ROOT/pki/keys/db/db.pem")" != "$(cat "$SETS/new/db/db.pem")" ] || s=third; cp -r "$SETS/$s" "$3"',
    "findmnt": '[ ! -e "$ROOT/no-esp" ]',
    # lzbt install --public-key P --private-key K TREE LINK...: the entries of these generations, and no
    # other file of lanzaboote's stays. An entry's name depends on the system and the key: one
    # that is there is not signed again. The boot loader is replaced when this key did not sign it.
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
        for f in systemd/systemd-bootx64.efi BOOT/BOOTX64.EFI; do
          [ -e "$tree/EFI/$f" ] && sbverify --cert "$cert" "$tree/EFI/$f" || signed "$f" loader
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
    # The volume list is good when the firmware's db is the one it was signed under.
    "phylactery-volume-list": """
        [ "$1" = slots ]; shift; now="$(cat "$ROOT"/efi/db-* | sha256sum)"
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
        step; cat "$ROOT"/efi/db-* | sha256sum > "$ROOT/list"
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
                    "install": str(root / "bin/lzbt"), "volumes": [["sys", "/dev/sys"], ["data", "/dev/data"]], "efivars": str(self.efi), "run": str(root / "run")}
        self.lanzaboote()
        (self.esp / "EFI/nixos/initrd-of-2.efi").write_text("initrd")
        now = self.sh(f"cat {self.efi}/db-* | sha256sum")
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
        """PK, KEK and db hold the certificates of these sets, one signature list each."""
        for name, guid in GUID.items():
            path = self.efi / f"{name}-{guid}"
            if name not in names or not sets:
                path.unlink(missing_ok=True)
                continue
            data = b"\x27\0\0\0"
            for s in sets:
                cert = tool.der(s / name / f"{name}.pem")
                data += tool.X509 + b"".join(x.to_bytes(4, "little") for x in (28 + 16 + len(cert), 0, 16 + len(cert))) + bytes(16) + cert
            path.write_bytes(data)
        for name, value in (("SecureBoot", sb), ("SetupMode", setup)):
            (self.efi / f"{name}-{GUID['PK']}").write_bytes(b"\x06\0\0\0" + bytes([value]))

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

    def starts(self, number=NUMBER):
        """Would the firmware, as it is, start this box into this generation?"""
        path = self.efi / f"db-{GUID['db']}"
        off = not (self.efi / f"SecureBoot-{GUID['PK']}").read_bytes()[4]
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


def test_the_whole_procedure(box, finished, capsys):
    before = box.everything()
    rc, why = box.main(answer="y")
    assert (rc, why) == (1, "no yes: nothing was changed.")
    out = capsys.readouterr().out
    assert "no way back to them: 2, 3;" in out and "nixos-generation-2-" in out and "Reset to\n     Setup Mode" in out and "Factory Key Provision" in out
    assert box.everything() == before

    assert box.main() == (0, "")
    assert "Secure Boot itself has to be on" in capsys.readouterr().out
    for image in box.images():
        assert signed_by(box.esp / "EFI/Linux" / image, box.sets / "old") and signed_by(box.esp / "EFI/Linux" / image, box.sets / "new")
    assert box.starts(), "the firmware still holds the old keys: the box has to start"
    assert not (box.root / "tpm-enroll.calls").exists()
    # not at the firmware screen yet, in setup mode, enrolled and not rebooted: said, nothing changed
    waiting = box.everything()
    rc, why = box.main()
    assert rc == 1 and "still holds the old keys" in why and "--firmware-setup" in why
    box.firmware(sb=0, setup=1)
    assert box.starts()
    rc, why = box.main()
    assert rc == 1 and "systemctl restart secureboot-enroll" in why
    box.firmware(box.sets / "new", sb=0)
    rc, why = box.main()
    assert rc == 1 and "Reboot: that start asks" in why
    assert {k: v for k, v in box.everything().items() if not k.startswith("efi/")} == {k: v for k, v in waiting.items() if not k.startswith("efi/")}

    box.firmware(box.sets / "new", sb=1)
    assert box.starts()
    (box.root / "no-tpm").touch()
    rc, why = box.main()
    assert rc == 1 and "the old keys are kept" in why and (box.pki / "rekey/keys/db/db.key").exists()
    (box.root / "no-tpm").unlink()
    assert box.main() == (0, "")
    assert (box.root / "tpm-enroll.calls").read_text() == "--force\n"
    finished()


@pytest.mark.parametrize("held,names", [
    (("old", "new"), GUID),            # appended instead of replaced: what enrolling with --append does
    (("old", "new"), ["KEK", "db"]),
])
def test_the_old_key_left_in_the_firmware_is_not_the_end(box, held, names):
    assert box.main() == (0, "")
    for sb in (0, 1):   # before the reboot after the enrollment, and after it
        box.firmware(*(box.sets / s for s in held), sb=sb, names=names)
        rc, why = box.main()
        assert rc == 1 and "THE OLD KEYS ARE NOT GONE" in why and "db" in why
    assert not (box.root / "tpm-enroll.calls").exists() and (box.pki / "rekey/keys/db/db.key").exists()
    box.firmware(box.sets / "new", sb=1)
    assert box.main() == (0, "")


def test_the_new_keys_in_a_part_of_the_variables_are_not_the_end(box):
    assert box.main() == (0, "")
    box.firmware(box.sets / "new", sb=1, names=["db"])
    rc, why = box.main()
    assert rc == 1 and "holds the new keys in db, and they belong into all three" in why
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
    """Every place of `what` ("first", "second" or "undo") where the power can go."""
    n = 0
    while True:
        n += 1
        box = make(n)
        if what != "first":
            assert box.main() == (0, "")
        (box.root / "lab").touch()
        if what == "second":
            box.firmware(box.sets / "new", sb=1)
        if what == "undo":
            assert box.nixos_rebuild(box.built("g5")) and box.current() == 5
        if not cut_at(box, monkeypatch, n, lambda: box.main(*(["--undo"] if what == "undo" else []))):
            break
        yield n, box
    assert n > 5, f"only {n} places"


@pytest.mark.parametrize("what", ["first", "second", "undo"])
def test_power_lost_at_every_step(tmp_path, key_sets, built, monkeypatch, what):
    def make(n):
        (tmp_path / str(n)).mkdir()
        return Box(tmp_path / str(n), key_sets, built, monkeypatch)
    for n, box in points(what, monkeypatch, make):
        assert (box.pki / "keys/db/db.key").exists(), f"cut {n}: no key set"
        assert box.starts(), f"cut {n}: the firmware refuses what is on the ESP"
        # A switch in this state signs with <pki>/keys: refused, or an image that starts now.
        marked = (box.root / "lab").exists()
        (box.root / "lab").unlink(missing_ok=True)
        db = tool.certificates((box.efi / f"db-{GUID['db']}").read_bytes()[4:])
        refused = box.main("--check-switch", str(built("g5")), "boot")[0] == 1
        assert refused or tool.der(box.pki / "keys/db/db.pem") in db, f"cut {n}: a switch would sign with a key that is not enrolled"
        if marked:
            (box.root / "lab").touch()
        assert marked or tool.Machine(box.cfg).enrolled(key_sets / "new") == ["PK", "KEK", "db"], f"cut {n}: the marker went too early"
        if what == "undo":
            if (box.pki / "rekey").exists():
                assert box.main("--undo") == (0, ""), f"cut {n}"
            assert box.starts() and box.current() == NUMBER, f"cut {n}"
            assert tool.fingerprint(box.pki / "keys") == tool.fingerprint(key_sets / "old")
            (box.root / "lab").unlink()
            assert box.nixos_rebuild(built("g5")) is None and box.starts(5), f"cut {n}"
            continue
        if what == "first":
            if not (box.pki / "rekey").exists() or not tool.Machine(box.cfg).swapped():
                assert box.main() == (0, ""), f"cut {n}"
            box.firmware(key_sets / "new", sb=1)
        if (box.pki / "rekey").exists():
            assert box.main() == (0, ""), f"cut {n}"
        else:   # only the leftover rekey.done: the next run, here one that is refused, deletes it
            box.main(answer="no")
        assert not list(box.pki.glob("rekey*")) and not (box.root / "lab").exists(), f"cut {n}"
        assert not signed_by(box.saved, box.pki / "keys") and box.starts() and len(box.images()) == 2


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
    assert box.main() == (0, "")
    assert "Run phylactery-sb-rekey" in box.nixos_rebuild(box.built("g5")) and box.current() == 5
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
    assert box.main() == (0, "")
    assert box.nixos_rebuild(box.built("g5"))
    box.boot(os.path.realpath(box.built(f"g{NUMBER}") / "specialisation/firstboot"))
    assert box.main("--undo") == (0, "") and box.current() == NUMBER and box.starts()


def test_the_way_back_with_secure_boot_off(box, capsys):
    """A firmware that reads one signature refuses the images, and it has no entry that deletes the keys: its
    owner switched Secure Boot off. It holds the old keys all the same."""
    assert box.main() == (0, "")
    box.firmware(box.sets / "old", sb=0)
    rc, why = box.main()
    assert rc == 1 and "--firmware-setup" in why and "phylactery-sb-rekey --undo" in why and "switch Secure Boot on" in why
    capsys.readouterr()
    assert box.main("--undo") == (0, "")
    assert "Secure Boot is off: switch it on" in capsys.readouterr().out
    box.firmware(box.sets / "old", sb=1)
    assert box.starts()


def test_the_way_back_in_setup_mode(box, capsys):
    """Only the platform key was deleted, and the new keys did not go in."""
    assert box.main() == (0, "")
    box.firmware(box.sets / "old", sb=0, setup=1, names=["KEK", "db"])
    capsys.readouterr()
    assert box.main("--undo") == (0, "")
    assert "systemctl restart secureboot-enroll" in capsys.readouterr().out
    box.firmware(box.pki / "keys", sb=1)
    assert box.starts()


def test_a_switch_waits_for_the_firmware(box, capsys):
    """Refused while its image would not start, and no longer: a dead disk is taken out of the configuration by
    a switch, and the second run needs every disk of the configuration."""
    assert box.nixos_rebuild(box.built("g5")) is None
    assert box.main()[1].startswith("generation 5 is the current one") and box.main("--undo")[0] == 1
    box.boot(box.built("g5"))
    assert box.main() == (0, "")
    for sb in (1, 0):   # 0: switched off, and the old keys are still in the firmware
        box.firmware(box.sets / "old", sb=sb)
        for action in ("switch", "boot"):
            assert "Run phylactery-sb-rekey" in box.nixos_rebuild(box.built("g6"), action)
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
    assert box.main() == (0, "")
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
