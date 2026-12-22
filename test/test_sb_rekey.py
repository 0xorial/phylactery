"""phylactery-sb-rekey without a VM: real certificates, signatures and rename-exchange; stubs for the
machine around it. Every command and every file it changes is a place where the power can go:
the run is cut before each of them, once, and run again.

Wrong changes it catches: an order in which some cut leaves an ESP whose images the firmware of
that moment refuses, or no key set in <pki>/keys; a run that does not finish what a cut one
began; anything changed after a refusal, a wrong passphrase or an answer that is not yes; an old
image, generation or private key left at the end; the old key left in the firmware taken for
a finished re-key; the old keys deleted before the firmware has the new ones or before the volumes are
bound; a switch let through while the images need both signatures.
With real firmware, a TPM and lanzaboote: test/secureboot-rekey.py.
Usage: pytest test_sb_rekey.py; env SB_REKEY (the tool), EFI_BINARY (any PE image to sign)
"""
import base64
import importlib.util
import json
import os
import shutil
import subprocess
import textwrap
from pathlib import Path

import pytest

spec = importlib.util.spec_from_file_location("sb_rekey", os.environ["SB_REKEY"])
tool = importlib.util.module_from_spec(spec)
spec.loader.exec_module(tool)
GUID = tool.HIERARCHY
NUMBER = 4   # the current generation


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
    for name in ("old", "new"):
        key_set(d / name)
    return d


def signed_by(image, keys):
    return subprocess.run(["sbverify", "--cert", keys / "db/db.pem", image], capture_output=True).returncode == 0


STUBS = {
    # The new set comes ready-made: three RSA keys take seconds.
    "sbctl": 'mkdir -p "$(dirname "$3")"; cp -r "$SETS/new" "$3"',
    "findmnt": '[ ! -e "$ROOT/no-esp" ]',
    # lzbt install --public-key P --private-key K TREE LINK
    "lzbt": """
        tree="$5" n="$(basename "$6")"; n="${n#system-}"; n="${n%-link}"; h="$(sha256sum < "$2" | cut -c1-8)"
        mkdir -p "$tree"/EFI/{Linux,nixos,systemd,BOOT} "$tree/loader"
        echo kernel > "$tree/EFI/nixos/kernel.efi"; echo timeout > "$tree/loader/loader.conf"
        for f in "Linux/nixos-generation-$n-$h.efi" "Linux/nixos-generation-$n-specialisation-firstboot-$h.efi" systemd/systemd-bootx64.efi BOOT/BOOTX64.EFI; do
          sbsign --key "$4" --cert "$2" --output "$tree/EFI/$f" "$EFI_BINARY"
        done""",
    "nix-env": 'shift 3; for n in "$@"; do rm "$ROOT/profiles/system-$n-link"; done',
    "cryptsetup": '[ "$(cat "$4")" = recovery ] || { echo "No key available with this passphrase." >&2; exit 2; }',
    # The TPM: bound to the firmware's db, and to the key that signed the volume list.
    "phylactery-volume-list": 'cmp -s "$ROOT/bound" "$ROOT"/efi/db-* || { echo "the list was refused" >&2; exit 1; }; echo "sys fits"; echo "data fits"',
    "tpm-enroll": '[ ! -e "$ROOT/no-tpm" ] || exit 1; echo "$*" >> "$ROOT/tpm-enroll.calls"; cat "$ROOT"/efi/db-* > "$ROOT/bound"',
}


class Box:
    def __init__(self, root, sets, monkeypatch):
        self.root, self.sets = root, sets
        self.esp, self.pki, self.efi, self.profiles = root / "esp", root / "pki", root / "efi", root / "profiles"
        for d in (self.esp, self.pki, self.efi, self.profiles, root / "bin", root / "run"):
            d.mkdir()
        for name, text in STUBS.items():
            p = root / "bin" / name
            p.write_text(f"#!{shutil.which('bash')}\nset -eu\n" + textwrap.dedent(text) + "\n")
            p.chmod(0o755)
        monkeypatch.setenv("PATH", f"{root}/bin:{os.environ['PATH']}")
        monkeypatch.setenv("ROOT", str(root))
        monkeypatch.setenv("SETS", str(sets))
        monkeypatch.setenv("RECOVERY_KEY_FILE", str(root / "passphrase"))
        monkeypatch.setattr(os, "geteuid", lambda: 0)
        (root / "passphrase").write_text("recovery")
        shutil.copytree(sets / "old", self.pki / "keys")
        for n in (2, 3, NUMBER):
            self.generation(n)
        (self.profiles / "system").symlink_to(f"system-{NUMBER}-link")
        (root / "run/booted-system").symlink_to(root / f"system-{NUMBER}")
        self.firmware(sets / "old", sb=1)
        self.cfg = {"pki": str(self.pki), "db_key": str(self.pki / "keys/db/db.key"), "profile": str(self.profiles / "system"), "marker": str(root / "lab"),
                    "esps": [str(self.esp)],
                    "install": str(root / "bin/lzbt"), "volumes": [["sys", "/dev/sys"], ["data", "/dev/data"]], "efivars": str(self.efi), "run": str(root / "run")}
        for n in (2, 3, NUMBER):
            subprocess.run([root / "bin/lzbt", "--public-key", sets / "old/db/db.pem", "--private-key", sets / "old/db/db.key", self.esp,
                            self.profiles / f"system-{n}-link"], check=True, capture_output=True)
        (self.esp / "EFI/nixos/initrd-of-2.efi").write_text("initrd")
        shutil.copy(next(self.efi.glob("db-*")), root / "bound")
        self.saved = root / "saved.efi"
        shutil.copy(next((self.esp / "EFI/Linux").glob("nixos-generation-2-*")), self.saved)

    def generation(self, n, volume_check="1", lab="0"):
        system = self.root / f"system-{n}"
        system.mkdir(exist_ok=True)
        (system / "phylactery-build").write_text(f"volume-check={volume_check}\nlab={lab}\n")
        if not (self.profiles / f"system-{n}-link").is_symlink():
            (self.profiles / f"system-{n}-link").symlink_to(system)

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
                for top in (self.esp, self.pki, self.profiles, self.efi) for p in sorted(top.rglob("*")) if p.is_file() or p.is_symlink()}

    def images(self):
        return sorted(p.name for p in (self.esp / "EFI/Linux").iterdir())

    def starts(self):
        """Would the firmware, as it is, start this box into the current generation?"""
        path = self.efi / f"db-{GUID['db']}"
        off = not (self.efi / f"SecureBoot-{GUID['PK']}").read_bytes()[4]
        db = tool.certificates(path.read_bytes()[4:]) if path.exists() else set()
        ok = lambda f: off or any(signed_by(f, self.sets / s) for s in ("old", "new") if tool.der(self.sets / s / "db/db.pem") in db)  # noqa: E731
        return all(ok(self.esp / "EFI" / f) for f in ("BOOT/BOOTX64.EFI", "systemd/systemd-bootx64.efi")) \
            and any(ok(p) for p in (self.esp / "EFI/Linux").glob(f"nixos-generation-{NUMBER}-*.efi"))


@pytest.fixture
def box(tmp_path, key_sets, monkeypatch):
    return Box(tmp_path, key_sets, monkeypatch)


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
    assert "no way back to them: 2, 3;" in out and "nixos-generation-2-" in out and "Reset to\n     Setup Mode" in out
    assert box.everything() == before

    assert box.main() == (0, "")
    assert "Leave Secure Boot itself on" in capsys.readouterr().out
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


def test_the_new_keys_in_a_part_of_the_variables_are_not_the_end(box):
    assert box.main() == (0, "")
    box.firmware(box.sets / "new", sb=1, names=["db"])
    rc, why = box.main()
    assert rc == 1 and "holds the new keys in db, and they belong into all three" in why
    assert not (box.root / "tpm-enroll.calls").exists() and (box.pki / "rekey/keys/db/db.key").exists()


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
        if not cut_at(box, monkeypatch, n, lambda: box.main(*(["--undo"] if what == "undo" else []))):
            break
        yield n, box
    assert n > 5, f"only {n} places"


@pytest.mark.parametrize("what", ["first", "second", "undo"])
def test_power_lost_at_every_step(tmp_path, key_sets, monkeypatch, what):
    def make(n):
        (tmp_path / str(n)).mkdir()
        return Box(tmp_path / str(n), key_sets, monkeypatch)
    for n, box in points(what, monkeypatch, make):
        assert (box.pki / "keys/db/db.key").exists(), f"cut {n}: no key set"
        assert box.starts(), f"cut {n}: the firmware refuses what is on the ESP"
        # A switch in this state signs with <pki>/keys: refused, or an image that starts now.
        marked = (box.root / "lab").exists()
        (box.root / "lab").unlink(missing_ok=True)
        db = tool.certificates((box.efi / f"db-{GUID['db']}").read_bytes()[4:])
        refused = box.main("--check-switch", str(box.root / f"system-{NUMBER}"), "boot")[0] == 1
        assert refused or tool.der(box.pki / "keys/db/db.pem") in db, f"cut {n}: a switch would sign with a key that is not enrolled"
        if marked:
            (box.root / "lab").touch()
        assert marked or tool.Machine(box.cfg).enrolled(key_sets / "new") == ["PK", "KEK", "db"], f"cut {n}: the marker went too early"
        if what == "undo":
            if (box.pki / "rekey").exists():
                assert box.main("--undo") == (0, ""), f"cut {n}"
            assert not signed_by(box.esp / "EFI/BOOT/BOOTX64.EFI", key_sets / "new") and box.starts()
            assert tool.fingerprint(box.pki / "keys") == tool.fingerprint(key_sets / "old")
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
    (box.root / "run/booted-system").unlink()
    (box.root / "run/booted-system").symlink_to(box.root / "system-3")
    refused(f"Reboot into generation {NUMBER}")
    (box.root / "run/booted-system").unlink()
    (box.root / "run/booted-system").symlink_to(box.root / f"system-{NUMBER}")
    box.generation(NUMBER, volume_check="0")
    refused("does not check its volumes (#12)")
    (box.root / f"system-{NUMBER}/phylactery-build").unlink()   # built before the file existed
    refused("does not check its volumes (#12)")
    box.generation(NUMBER)
    bound = (box.root / "bound").read_bytes()
    (box.root / "bound").write_bytes(b"other")
    refused("the TPM does not open sys, data at the next start: the list was refused")
    (box.root / "bound").write_bytes(bound)
    box.firmware(box.sets / "old", sb=0)
    refused("Secure Boot is not enforcing")
    box.firmware(box.sets / "new", sb=1)
    refused("does not hold the certificate")
    box.firmware(box.sets / "old", sb=1)
    assert box.main() == (0, "")
    box.firmware(box.sets / "new", sb=1)
    refused("does not hold the old keys any more", "--undo")


def test_a_switch_waits_for_the_end(box):
    assert box.main("--check-switch", str(box.root / f"system-{NUMBER}"), "switch") == (0, "")
    assert box.main() == (0, "")
    for action in ("switch", "boot"):
        rc, why = box.main("--check-switch", str(box.root / f"system-{NUMBER}"), action)
        assert rc == 1 and "Run phylactery-sb-rekey" in why
    assert box.main("--check-switch", str(box.root / f"system-{NUMBER}"), "test") == (0, "")   # signs nothing
    box.firmware(box.sets / "new", sb=1)
    assert box.main("--check-switch", str(box.root / f"system-{NUMBER}"), "boot")[0] == 1
    assert box.main() == (0, "")
    assert box.main("--check-switch", str(box.root / f"system-{NUMBER}"), "boot") == (0, "")


def test_lab_and_production_do_not_share_keys(box):
    """Lab or production, marker or none, as docs/sb-rekey.md has the table."""
    def switch(n, action="switch"):
        before = box.everything()
        rc, why = box.main("--check-switch", str(box.root / f"system-{n}"), action)
        assert box.everything() == before
        return why if rc else "passed"
    box.generation(9, lab="1")
    (box.profiles / "system-9-link").unlink()
    assert switch(NUMBER) == "passed"              # production, no marker: every install so far
    for action in ("switch", "boot", "test"):
        assert "not marked as a lab machine" in switch(9, action) and "phylactery-sb-rekey" in switch(9, action)
    box.generation(9, lab="1")                     # what nixos-rebuild leaves after that refusal
    assert "--delete-generations 9" in switch(NUMBER, "boot")
    (box.profiles / "system-9-link").unlink()
    (box.root / "lab").touch()
    assert switch(9) == "passed"
    assert "NIXOS_NO_CHECK=1 nixos-rebuild boot" in switch(NUMBER) and "phylactery-sb-rekey" in switch(NUMBER)
    # The way out, with the production generation the running one; a lab machine keeps its marker.
    assert box.main() == (0, "")
    box.firmware(box.sets / "new", sb=1)
    assert box.main() == (0, "") and not (box.root / "lab").exists()
    assert switch(NUMBER) == "passed"


def test_a_lab_machine_stays_one(box):
    box.generation(NUMBER, lab="1")
    (box.root / "lab").touch()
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
