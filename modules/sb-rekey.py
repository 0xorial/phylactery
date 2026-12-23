"""phylactery-sb-rekey: new Secure Boot keys, so that the images signed with the old ones do not
start any more (modules/sb-rekey.nix; docs/sb-rekey.md is the operator's side; #17).

Two runs with a reboot between them. Where a run stands is read from the disk and the firmware,
never from memory:

  <pki>/keys        what lanzaboote signs with and secureboot-enroll enrolls
  <pki>/rekey/keys  the other set: the new keys before the exchange, the old ones after it
  <pki>/rekey/new   SHA-256 of the new db certificate; it tells which set is which
  <pki>/rekey/boot  the id of the boot in which this tool last wrote to the firmware

First run, each step finished and synced before the next one starts:
  1. ask       refuses, or shows the plan, asks, tries the recovery passphrase on every volume
  2. keys      makes the new set in rekey/
  3. delete    the other generations from the system profile: lanzaboote signs whatever is there
  4. images    the current generation's, signed with the new key AND the old one, onto the ESP;
               then every other image off it
  5. swap      exchanges the two sets, in one rename: `keys` is never missing (the activation
               script would make a third set)
  6. firmware  deletes the platform key, by a write signed with it. Without one the firmware is in setup
               mode, and secureboot-enroll writes db, KEK and PK whole, with the new keys.
Refused in 6: the owner deletes the keys at the firmware screen, and secureboot-enroll enrolls `keys` at the
start after it; a reboot.
Second run, when the firmware holds the new keys and none of the old ones, and a boot has started with them:
  7. bind      tpm-enroll --force: the volume list and the TPM slots under the new PCR 7, until every
               volume has one TPM slot, the one that opens at the next start
  8. forget    deletes the old set

Interrupted, or power lost:
  in 2 or 3  the machine starts as before, less the generations that are gone. Run it again.
  in 4       an image on the ESP carries the old signature, alone or beside the new one: as before.
             Files are replaced by a rename, and nothing is removed before all are there.
  after 5    the same: the firmware holds the old keys and the images their signature, PCR 7 has not
             changed, so the TPM still opens the volumes. No image may be signed in this state,
             it would carry the new signature alone: `--check-switch` refuses until the firmware
             has the new keys or is in setup mode, where they go in. Run again, it goes on with 6.
  in 6       with the platform key gone the next start is one in setup mode: Secure Boot is off, and
             secureboot-enroll finishes it. Run again, so does this tool.
  after 6    every start asks for the recovery passphrase until 7 is done. PCR 7 is measured when the machine
             starts: bound in the boot of 6, the volumes would be shut at the next one. So 7 waits for another boot.
  in 7       as tpm-enroll says: the passphrase opens everything. Run it again.
  in 8       the leftover rekey.done is deleted by the next run.
  in --undo  before its exchange of the sets: as after 5, or as in 6 when the platform key is gone. A switch in
             setup mode signs with the new key alone, so every image gets both signatures again first. After the
             exchange `keys` is the old set and every image has the old signature. Run again, it signs with the old keys alone
             whatever has the new signature still, and deletes the new set.
A switch that was refused stays in the system profile, as its current generation, without an image on
the ESP: nixos-rebuild changes the profile before it asks here. So what is signed is the generation
that runs (/run/booted-system), and the profile is taken back to it.
Usage: phylactery-sb-rekey [--undo]
         --undo: back to the old keys, while the firmware's db still holds them
       phylactery-sb-rekey --check-switch SYSTEM ACTION   (NixOS's pre-switch check)
  env: RECOVERY_KEY_FILE (instead of the prompts)
Exit 0: this run did its part and says what comes next. 1: it did not, and says why.
"""
import base64
import fcntl
import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

HIERARCHY = {"PK": "8be4df61-93ca-11d2-aa0d-00e098032b8c",
             "KEK": "8be4df61-93ca-11d2-aa0d-00e098032b8c",
             "db": "d719b2cb-3d3a-4596-a3bc-dad00e67656f"}
X509 = bytes.fromhex("a159c0a5e494a74a87b5ab155c2bf072")   # EFI_CERT_X509_GUID
IMAGES = ("EFI/Linux", "EFI/nixos")    # what lanzaboote puts there it also removes

AGAIN = "The machine still starts. When the cause is gone, run the same command again (docs/sb-rekey.md, \"Interrupted\")."
FIRMWARE_STEP = """\
     systemctl reboot --firmware-setup
     In the firmware setup, under Secure Boot: delete the keys. The entry is called "Reset to
     Setup Mode", "Clear Secure Boot keys", "Delete all Secure Boot variables" or "Delete PK".
     Not "Restore factory keys". If there is a "Factory Key Provision" or "Provision Factory
     Default Keys", disable it first: at the next start it would put in the maker's keys, and the
     machine would not start. Secure Boot itself has to be on. Save and exit."""
# After "a reboot ...", when the platform key is gone: the way into the firmware setup is a start too.
UNLESS_PROVISIONED = f"""\
unless "Factory Key Provision" is switched on in the firmware setup: at any start from
now on, the one into the setup included, it puts in the maker's keys, and the machine does not start with them. Then, in place
of a plain reboot:
{FIRMWARE_STEP}"""


class Failure(Exception):
    """A message for the operator; ends the run with exit 1."""


class CommandFailed(Exception):
    """A command, its exit code and what it said."""


# ---- what changes something goes through these ----

def run(args, **kw):
    args = [str(a) for a in args]
    try:
        r = subprocess.run(args, capture_output=True, text=True, timeout=900, **kw)
    except subprocess.TimeoutExpired as e:
        raise CommandFailed(str(e)) from e
    if r.returncode:
        raise CommandFailed(f"{' '.join(args)}: exit {r.returncode}: {(r.stderr or r.stdout).strip()}")
    return r.stdout


def put(source, target):
    """Replaces a file: written beside it, synced, renamed."""
    target.parent.mkdir(parents=True, exist_ok=True)
    new = target.with_name(target.name + ".new")
    with open(new, "wb") as f:
        f.write(source.read_bytes())
        f.flush()
        os.fsync(f.fileno())
    os.rename(new, target)


def remove(path):
    if path.is_dir() and not path.is_symlink():
        shutil.rmtree(path)
    else:
        path.unlink()


def rename(source, target):
    os.rename(source, target)


# ---- what is read ----

def der(pem):
    m = re.search(r"-----BEGIN CERTIFICATE-----(.*?)-----END CERTIFICATE-----", pem.read_text(), re.S)
    if not m:
        raise Failure(f"{pem} holds no certificate")
    return base64.b64decode(m[1])


def fingerprint(keys):
    return hashlib.sha256(der(keys / "db/db.pem")).hexdigest()


def certificates(data):
    """The X.509 certificates of a chain of EFI_SIGNATURE_LISTs."""
    found, off = set(), 0
    while off < len(data):
        size, header, entry = (int.from_bytes(data[off + n:off + n + 4], "little") for n in (16, 20, 24))
        if size < 28 or entry < 17 or off + size > len(data):
            raise Failure(f"a Secure Boot variable was not understood at byte {off}. {AGAIN}")
        if data[off:off + 16] == X509:
            for pos in range(off + 28 + header, off + size - entry + 1, entry):
                found.add(data[pos + 16:pos + entry])
        off += size
    return found


class Machine:
    def __init__(self, cfg):
        self.pki, self.profile = Path(cfg["pki"]), Path(cfg["profile"])
        self.esps = [Path(e) for e in cfg["esps"]]
        self.install, self.volumes, self.db_key = cfg["install"], cfg["volumes"], cfg["db_key"]
        self.db_cert = Path(cfg["db_cert"])
        self.marker = Path(cfg["marker"])   # on a machine whose keys signed a lab image
        self.efivars, self.run_dir = Path(cfg.get("efivars", "/sys/firmware/efi/efivars")), Path(cfg.get("run", "/run"))
        self.boot_id = Path(cfg.get("boot_id", "/proc/sys/kernel/random/boot_id"))
        self.keys, self.rekey = self.pki / "keys", self.pki / "rekey"
        self.other = self.rekey / "keys"

    def swapped(self):
        """None: no re-key is under way. False: `keys` is still the old set. True: the new one."""
        if not self.rekey.exists():
            return None
        return fingerprint(self.keys) == (self.rekey / "new").read_text().strip()

    def written_in_this_boot(self):
        """Did this tool write to the firmware since the machine started? Then PCR 7 is not the one of the next start."""
        note = self.rekey / "boot"
        return note.exists() and note.read_bytes() == self.boot_id.read_bytes()

    def variable_path(self, name):
        return self.efivars / f"{name}-{HIERARCHY.get(name, HIERARCHY['PK'])}"

    def variable(self, name):
        """The value of a firmware variable; None: there is none of this name."""
        path = self.variable_path(name)
        try:
            return path.read_bytes()[4:]   # after the attributes
        except FileNotFoundError:
            return None
        except OSError as e:
            raise Failure(f"the firmware variable {path} was not read: {e}. {AGAIN}") from e

    def boolean(self, name, absent=None):
        value = self.variable(name)
        if value is None and absent is not None:
            return absent
        if value is None or len(value) != 1:
            raise Failure(f"the firmware variable {name} in {self.efivars} holds {value!r}, not one byte (None: it is not there; efivarfs is not "
                          f"mounted, or this is a BIOS boot). {AGAIN}")
        return value == b"\1"

    def setup_mode(self):
        """Does the firmware take keys, now or from the next start on? It does without a platform key, and that alone decides:
        until that start SecureBoot goes on reading 1 (EDK2, UpdatePlatformMode), and SetupMode may go on reading what it did,
        0 after the key was deleted and 1 after a new one went in."""
        self.boolean("SetupMode")   # raises when the variables cannot be read, which would look like a missing key
        return not certificates(self.variable("PK") or b"")

    def db_holds(self, pem):
        return der(pem) in certificates(self.variable("db") or b"")

    def enrolled(self, keys):
        """Which of PK, KEK and db hold the certificate of this set."""
        return [name for name in HIERARCHY if der(keys / name / f"{name}.pem") in certificates(self.variable(name) or b"")]

    def links(self):
        """{number: link} of the system profile."""
        links = {}
        for link in self.profile.parent.glob(f"{self.profile.name}-*-link"):
            if m := re.fullmatch(re.escape(self.profile.name) + r"-(\d+)-link", link.name):
                links[int(m[1])] = link
        return links

    def booted(self):
        """The system of this boot; the entry ending in -firstboot is a system of its own."""
        return Path(os.path.realpath(self.run_dir / "booted-system"))

    def nix_env(self, *args):
        return ["nix-env", "--profile", str(self.profile), *map(str, args)]

    def way_back(self):
        """The nix-env command that takes the profile to the system of this boot."""
        booted = self.booted()
        for number, link in sorted(self.links().items(), reverse=True):
            if str(booted) in (os.path.realpath(link), os.path.realpath(link / "specialisation/firstboot")):
                return self.nix_env("--switch-generation", number)
        # Its link was collected while the profile pointed to another one.
        if not (booted / "specialisation/firstboot").exists():
            raise Failure(f"this boot runs {booted}, an entry that ends in -firstboot. Reboot into the one without it, then run this again. "
                          "Nothing was changed.")
        return self.nix_env("--set", booted)

    def slots(self):
        """Volumes whose TPM slot does not open at the next start, and why it is not known."""
        r = subprocess.run(["phylactery-volume-list", "slots", *(f"{n}={d}" for n, d in self.volumes)],
                           capture_output=True, text=True, timeout=300)
        if r.returncode:
            return [n for n, _ in self.volumes], r.stderr.strip()
        fits = {line.split()[0] for line in r.stdout.splitlines() if line.split()[1:] == ["fits"]}
        return [n for n, _ in self.volumes if n not in fits], ""

    def unbound(self):
        """Volumes whose one TPM slot is not the one of the next start, and why. A slot that fits can have an old one
        beside it: systemd-cryptenroll writes the new one first and then removes the others."""
        shut, why = self.slots()
        if shut:
            return shut, why
        tpm = {n: run(["phylactery-luks-slots", d]).split()[1] for n, d in self.volumes}
        shut = [n for n, slots in tpm.items() if "," in slots]
        return shut, "; ".join(f"{n} has the TPM slots {tpm[n]}, one of them from before" for n in shut)

    def others(self):
        """[device, has it a slot besides the TPM's] of the LUKS volumes that the TPM opens and that are not in
        tpm-unlock.devices: whatever binds them, tpm-enroll does not."""
        ours, found = {os.path.realpath(d) for _, d in self.volumes}, []
        for device in run(["blkid", "-c", "/dev/null", "-t", "TYPE=crypto_LUKS", "-o", "device"]).split():
            if os.path.realpath(device) in ours:
                continue
            # 1: LUKS1, which has no tokens. Any other failure is the slot reader's to report.
            if subprocess.run(["cryptsetup", "isLuks", "--type", "luks2", device], capture_output=True, timeout=60).returncode == 1:
                continue
            kind, tpm, _ = run(["phylactery-luks-slots", device]).split()
            if tpm != "-":
                found.append((device, kind != "no_recovery"))
        return found


def facts(system):
    """What modules/sb-rekey.nix wrote into a system about itself; {} for one from before."""
    try:
        text = (Path(system) / "phylactery-build").read_text()
    except FileNotFoundError:
        return {}
    return dict(line.split("=", 1) for line in text.splitlines())


def is_lab(system):
    """Does it, or a specialisation of it, open a shell in the initrd?"""
    return any(facts(s).get("lab") == "1" for s in (Path(system), *Path(system).glob("specialisation/*")))


def system_of(image):
    """The system that an image starts, from the command line in it; None for a file that is no image."""
    found = re.search(rb"init=(/[^\s\0]+)/init", image.read_bytes())
    return Path(os.fsdecode(found[1])) if found else None


# ---- the checks before anything is changed ----

def require_esps(m):
    for esp in m.esps:
        try:
            os.listdir(esp)   # an automount mounts here
            why = subprocess.run(["findmnt", "-n", "-t", "vfat", "--mountpoint", esp], capture_output=True, timeout=60).returncode and "no vfat there"
        except OSError as e:
            why = e
        if why:
            raise Failure(f"the ESP is not mounted at {esp} ({why}). Mount it, then run this again. Its disk is dead: docs/add-mirror-disk.md. Nothing was changed.")


def current_generation(m):
    """(number, link, the numbers of the others) of the generation that is signed again: the profile's current
    one, when it is the one that runs."""
    links, booted, at = m.links(), m.booted(), os.path.basename(os.readlink(m.profile))
    number = next((n for n, link in links.items() if link.name == at), None)
    current = Path(os.path.realpath(m.profile))
    if number is None or current != booted:
        if current in map(system_of, images(m)):
            raise Failure(f"generation {number} is the current one, and this boot runs {booted}. Reboot into generation "
                          f"{number}, its entry without -firstboot, then run this again: only a system that has started here is "
                          "kept. Nothing was changed.")
        raise Failure(f"the current generation of {m.profile} is {at}, and it is not on the ESP: a switch to it was refused or broke off, so it "
                      f"cannot be started. This boot runs {booted}. Take the profile back to that:\n     {' '.join(m.way_back())}\n"
                      "Then run this again. Nothing was changed.")
    if facts(booted).get("volume-check") != "1":
        raise Failure(f"generation {number} does not check its volumes (#12): signed again it would open the disks for "
                      "whoever swaps one. Update the system first: nixos-rebuild switch, reboot. Nothing was changed.")
    return number, links[number], sorted(set(links) - {number})


def other_keys(m):
    return (f"the firmware's db does not hold {m.db_cert}: an image signed with the keys on this disk does not start here. They are older than the "
            "firmware's when the root was rolled back, or restored, to before a re-key. Two ways on, in docs/sb-rekey.md, \"The keys on the disk are "
            f"not the firmware's\": {m.pki} from a copy made after the re-key; or this set into the firmware again, and then the re-key once "
            "more, because what the first one had shut out starts again.")


def require_start(m):
    if m.db_key != str(m.keys / "db/db.key"):
        raise Failure(f"lanzaboote signs with {m.db_key}, not with {m.keys}/db/db.key: this tool does not replace such a key")
    if not m.boolean("SecureBoot") or m.setup_mode():
        raise Failure("Secure Boot is not enforcing. Finish the enrollment first (docs/install-enrollment-flow.md). Nothing was changed.")
    old = m.keys
    if "db" not in m.enrolled(old):
        raise Failure(f"{other_keys(m)} Nothing was changed.")
    shut, why = m.slots()
    if shut:
        raise Failure(f"the TPM does not open {', '.join(shut)} at the next start{': ' + why if why else ''}. Bring that in order "
                      "first: tpm-enroll, reboot (docs/key-slots.md). Nothing was changed.")


def passphrase_opens_all(m):
    """The recovery passphrase is needed twice before this is over: tried now, on every volume."""
    with tempfile.TemporaryDirectory(dir=m.run_dir, prefix="sb-rekey.") as tmp:   # memory, mode 0700
        key = Path(tmp) / "key"
        given = os.environ.get("RECOVERY_KEY_FILE")
        with open(os.open(key, os.O_WRONLY | os.O_CREAT, 0o600), "wb") as f:
            if given:
                f.write(Path(given).read_bytes())
            else:
                asked = subprocess.run(["systemd-ask-password", "--timeout=0", "-n", "Recovery passphrase:"], stdout=f)
                if asked.returncode:
                    raise Failure(f"systemd-ask-password: exit {asked.returncode}. Nothing was changed.")
        bad = []
        for name, device in m.volumes:
            r = subprocess.run(["cryptsetup", "open", "--test-passphrase", "--key-file", key, device], capture_output=True, text=True, timeout=300)
            if r.returncode:
                bad.append(f"{name} ({device}): {r.stderr.strip() or f'exit {r.returncode}'}")
        if bad:
            raise Failure("the passphrase does not open every volume: " + "; ".join(bad) + ". Nothing was changed.")


# ---- the images ----

def signed(tree):
    """The files of a staged ESP that the firmware checks: all but the kernels and initrds,
    whose hashes are in the image that loads them."""
    return [f for f in sorted(tree.rglob("*")) if f.is_file() and f.suffix.lower() == ".efi" and f.parent.name != "nixos"]


def stage(m, link, keys, also=None):
    """The ESP of this one generation, made apart from the real one: every entry of it,
    signed with `keys` first, then with `also`."""
    tree = m.rekey / "esp"
    if tree.exists():
        remove(tree)
    tree.mkdir()
    run([m.install, "--public-key", keys / "db/db.pem", "--private-key", keys / "db/db.key", tree, link])
    images = signed(tree)
    if not any(f.parent.name == "Linux" for f in images):
        raise Failure(f"lanzaboote made no image of {link}")
    for image in images:
        if also:
            both = image.with_name(image.name + ".both")
            run(["sbsign", "--key", also / "db/db.key", "--cert", also / "db/db.pem", "--output", both, image])
            rename(both, image)
        for one in filter(None, (keys, also)):
            run(["sbverify", "--cert", one / "db/db.pem", image])
    return tree


def leftovers(esp, keep):
    return [f for d in IMAGES if (esp / d).is_dir() for f in sorted((esp / d).iterdir()) if f"{d}/{f.name}" not in keep]


def images(m):
    return [f for esp in m.esps for f in leftovers(esp, set()) if f.parent.name == "Linux"]


def write_esps(m, tree):
    """Onto every ESP: first all that the images load, then the images, then the boot loader; when
    everything is there, the rest of the images goes."""
    first = ["EFI/nixos", "EFI/Linux"]
    files = sorted((f.relative_to(tree) for f in tree.rglob("*") if f.is_file()),
                   key=lambda f: (first.index(str(f.parent)) if str(f.parent) in first else len(first), str(f)))
    for esp in m.esps:
        new = [f for f in files if not ((esp / f).is_file() and (esp / f).read_bytes() == (tree / f).read_bytes())]
        need = sum((tree / f).stat().st_size for f in new)
        free = os.statvfs(esp).f_bavail * os.statvfs(esp).f_frsize
        if need > free:
            raise Failure(f"{esp} has {free >> 20} MiB free, the images need {(need >> 20) + 1}. No image was changed. "
                          "Make room (sbctl and other systems' files are not touched by this tool), then run it again.")
    for esp in m.esps:
        for f in files:
            if not ((esp / f).is_file() and (esp / f).read_bytes() == (tree / f).read_bytes()):
                put(tree / f, esp / f)
        run(["sync", "-f", esp])
        for f in leftovers(esp, {str(f) for f in files}):
            remove(f)
        run(["sync", "-f", esp])


# ---- the runs ----

def plan(m, number, others, by_hand):
    gone = [str(f) for f in images(m) if not f.name.startswith(f"nixos-generation-{number}-")]
    apart = f"""
Not in tpm-unlock.devices, and the TPM opens it too: {', '.join(by_hand)}. From the next start on
only its passphrase opens it, until it is bound again by hand; step 2 names the command.
""" if by_hand else ""
    return f"""\
New Secure Boot keys for this machine: what was signed until now does not start here any more.

This run, without a reboot:
  - makes new keys and signs generation {number}, the running one, with them;
  - deletes the other generations, there is no way back to them: {', '.join(map(str, others)) or 'none'};
  - deletes every other image from the ESP: {', '.join(gone) or 'none'};
  - puts the new keys into the firmware, in the place of the old ones. No way back to those then.

THE NEXT START WAITS AT THE CONSOLE FOR THE RECOVERY PASSPHRASE, also one after a power cut:
somebody has to be at this machine, with the passphrase.

After this run:
  1. systemctl reboot. This start asks for the recovery passphrase.
  2. phylactery-sb-rekey. It binds the volumes to the TPM again and deletes the old keys.
  3. systemctl reboot. From here on the machine starts unattended.
{apart}
A firmware can refuse the new keys from the running system. Then this run ends with the step for the
firmware setup; until somebody takes it the machine starts unattended as before. One that reads only the
first signature of an image does not start until then ("Security Violation").
Docs: docs/sb-rekey.md."""


def start(m):
    require_start(m)
    number, link, others = current_generation(m)
    by_hand = m.others()
    if alone := [device for device, more in by_hand if not more]:
        raise Failure(f"only the TPM opens {', '.join(alone)}, which is not in tpm-unlock.devices: with new keys nothing would open it any more. "
                      "Give it a passphrase first:\n" + "\n".join(f"     systemd-cryptenroll --unlock-tpm2-device=auto --password {d}" for d in alone) +
                      "\nThen run this again. Nothing was changed.")
    print(plan(m, number, others, [device for device, _ in by_hand]))
    print("\nType yes to go on: ", end="", flush=True)
    if sys.stdin.readline().strip() != "yes":
        raise Failure("no yes: nothing was changed.")
    passphrase_opens_all(m)

    if not m.rekey.exists():
        fresh = m.pki / "rekey.fresh"
        if fresh.exists():   # a run that ended before the rename below
            remove(fresh)
        fresh.mkdir(mode=0o700)
        run(["sbctl", "create-keys", "--export", fresh / "keys", "--database-path", m.pki / "GUID"])
        (fresh / "new").write_text(fingerprint(fresh / "keys") + "\n")
        run(["sync", "-f", m.pki])
        rename(fresh, m.rekey)
        run(["sync", "-f", m.pki])
    if others:
        run(m.nix_env("--delete-generations", *others))
        left = [n for n in m.links() if n != number]
        if left:
            raise Failure(f"nix-env left the generations {left} in {m.profile}: the next switch would sign them again. Run this again.")
        run(["sync", "-f", m.profile.parent])
    tree = stage(m, link, m.other, also=m.keys)
    names = [f.name for f in sorted((tree / "EFI/Linux").iterdir())]
    write_esps(m, tree)
    remove(tree)
    exchange(m)
    print(f"\nOn the ESP now: {', '.join(names)}, signed with the new key and the old one.", flush=True)
    into_firmware(m)


def exchange(m):
    """The two key sets, in one step for the file system (renameat2, RENAME_EXCHANGE)."""
    run(["mv", "--exchange", "--no-target-directory", m.other, m.keys])
    run(["sync", "-f", m.pki])


def into_firmware(m):
    """The new set in the place of the old one, from the running system."""
    # Before the firmware is touched: nothing is bound to the TPM in this boot any more (go_on).
    put(m.boot_id, m.rekey / "boot")
    run(["sync", "-f", m.pki])
    enforcing, had_key = m.boolean("SecureBoot"), not m.setup_mode()
    if had_key:
        delete_platform_key(m)
    try:
        run(["systemctl", "restart", "secureboot-enroll"])
    except CommandFailed as e:
        print(e, file=sys.stderr)   # what it left in the firmware decides
    require_new_keys(m)
    reboot = "systemctl reboot                          THIS START"
    if not enforcing:   # with a platform key its owner switched it off, and new keys do not switch it on; without one it reads 0 in any case
        reboot = f"""systemctl reboot --firmware-setup         Secure Boot is {"switched off: switch it on there" if had_key else "not on in this boot: switch it on there if it is off"}.
                                            THE START AFTER IT"""
    print(f"""
The firmware holds the new keys and none of the old ones. Next:
  {reboot} WAITS AT THE CONSOLE FOR THE RECOVERY PASSPHRASE
  phylactery-sb-rekey                       after it: binds the volumes to the TPM, deletes the old keys""")


def delete_platform_key(m):
    """The firmware takes this write when it is signed with the platform key itself, which is in the old set."""
    config, answer = m.run_dir / "phylactery-sb-rekey.conf", "sbctl reset: exit 0"
    config.write_text(f"keydir: {m.other}\nguid: {m.pki / 'GUID'}\n")
    try:
        run(["chattr", "-i", m.variable_path("PK")])    # the kernel's protection of these files
        run(["sbctl", "--config", config, "reset"])
    except CommandFailed as e:
        answer = str(e)
    if m.setup_mode():
        print(f"The platform key is deleted ({answer}). Writing the new keys.", flush=True)
        return
    db_old = "db" in m.enrolled(m.other)
    raise Failure(f"the firmware keeps its platform key ({answer}), so the new keys do not go in from here. The images are ready, and start with " +
                  ("the keys it has" if db_old else "Secure Boot off only: its db holds neither the old certificate nor the new one") +
                  f". Next:\n{FIRMWARE_STEP}\n"
                  "     The start after it asks for the recovery passphrase; then phylactery-sb-rekey says what is next.\n"
                  "     The same step when a start ends in \"Security Violation\": that firmware looks at the first signature of an image only.\n"
                  "Or phylactery-sb-rekey, which tries it from here again." +
                  (" Or back to the old keys: phylactery-sb-rekey --undo" +
                   ("" if m.boolean("SecureBoot") else ", then switch Secure Boot on in the firmware setup") + "." if db_old else ""))


def require_new_keys(m):
    """Raises unless PK, KEK and db hold the new certificate, and none of them the old one."""
    old, new = m.enrolled(m.other), m.enrolled(m.keys)
    if m.setup_mode():
        log = subprocess.run("journalctl --sync; journalctl -b -n 6 -o cat --no-pager _SYSTEMD_UNIT=secureboot-enroll.service", shell=True,
                             stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, timeout=60).stdout.strip()
        raise Failure(f"the platform key is deleted, and the new keys are not in (in {', '.join(new) or 'none of PK, KEK and db'}). The last lines of "
                      f"secureboot-enroll, which writes them:\n{log}\n"
                      "The machine starts, with Secure Boot off, and asks for the recovery passphrase at every start until this is finished. "
                      + ("When the cause is gone: phylactery-sb-rekey, which tries it again; a reboot does too, " if m.boolean("SetupMode") else
                         # secureboot-enroll goes by SetupMode
                         "This firmware takes keys from the next start on. Next: systemctl reboot; that start puts them in. It is the way ") + UNLESS_PROVISIONED)
    if old and new:
        raise Failure(f"THE OLD KEYS ARE NOT GONE: the firmware holds them in {', '.join(old)}, beside the new ones in {', '.join(new)}. "
                      "While db has the old key, every image signed with it still starts here. "
                      f"Nothing was bound to the TPM, the old keys are kept. Next:\n{FIRMWARE_STEP}")
    if new != list(HIERARCHY):
        raise Failure(f"the firmware holds the new keys in {', '.join(new) or 'none of PK, KEK and db'}, and they belong into all three. "
                      f"Nothing was bound to the TPM, the old keys are kept. Next:\n{FIRMWARE_STEP}")


def go_on(m):
    """After the exchange: what the firmware holds decides."""
    if m.setup_mode() or (m.enrolled(m.other) and not m.enrolled(m.keys)):
        return into_firmware(m)
    require_new_keys(m)
    if not m.boolean("SecureBoot"):
        raise Failure("the new keys are in the firmware, and Secure Boot is not on in this boot: they went in after it started, or it is switched off. "
                      "Next: systemctl reboot --firmware-setup, and switch it on there if it is off. That start asks for the recovery passphrase. "
                      "Then run this again.")
    if m.written_in_this_boot():
        raise Failure("the new keys are in the firmware, and this boot started before that. Reboot: that start asks for the recovery "
                      "passphrase. Then run this again. If Secure Boot stays off, switch it on in the firmware setup.")
    require_esps(m)
    by_hand = m.others()
    shut, why = m.unbound()
    if shut:
        print(f"Binding to the TPM: {', '.join(shut)}{' (' + why + ')' if why else ''}", flush=True)
        rc = subprocess.run(["tpm-enroll", "--force"]).returncode
        if rc:
            raise Failure(f"tpm-enroll --force: exit {rc}, its error is above. The recovery passphrase opens every volume; the old keys are "
                          "kept. Run phylactery-sb-rekey again. A disk is dead: replace it or take it out of the configuration first "
                          "(docs/add-mirror-disk.md), a switch goes through again. A TPM slot cannot be removed: cryptsetup luksKillSlot <device> <slot>; "
                          f"the slots: {', '.join(f'phylactery-luks-slots {d}' for n, d in m.volumes if n in shut)}")
        shut, why = m.unbound()
        if shut:
            raise Failure(f"tpm-enroll went through, and {', '.join(shut)} is not bound as it has to be: {why or 'its TPM slot does not open at the next start'}. "
                          "The old keys are kept. Run phylactery-sb-rekey again. If that ends here too: cryptsetup luksKillSlot <device> <slot> "
                          "for each TPM slot of it, which asks for the recovery passphrase, then once more.")
    # Before the old keys go: an interruption in between runs through here again.
    if m.marker.exists():
        if left := lab_left(m):
            print(f"{m.marker} stays. Signed with the new keys, and of a lab configuration or of a system that is gone: {', '.join(left)}. "
                  "For a production machine: with a production generation running, replace the keys once more, phylactery-sb-rekey: that shuts them "
                  "out (docs/sb-rekey.md, \"Lab and production\").")
        else:
            remove(m.marker)
            run(["sync", "-f", m.marker.parent])
            print(f"No image of the lab configuration starts here any more: {m.marker} removed.")
    forget(m)
    if by_hand:
        print("Not in tpm-unlock.devices, so not bound again; its passphrase opens it. By hand (PCR 7: the Secure Boot keys):\n" +
              "\n".join(f"     systemd-cryptenroll --wipe-slot=tpm2 --tpm2-device=auto --tpm2-pcrs=7 {device}" for device, _ in by_hand))
    print("""
The firmware holds the new keys and none of the old ones, every volume of tpm-unlock.devices has one TPM slot,
bound under them, and the old private keys are deleted. Next:
  systemctl reboot                          unattended; that boot checks the volumes
  systemctl status tpm-unlock-status        after it
  new LUKS header backups; destroy the old ones (docs/sb-rekey.md, "After it")""")


def lab_left(m):
    """The lab generations of the profile, and the images of others that are, or may be, a lab system's."""
    numbers = [n for n, link in sorted(m.links().items()) if is_lab(link)]
    return [f"generation {n}" for n in numbers] + [
        str(f) for f in images(m) if not any(f.name.startswith(f"nixos-generation-{n}-") for n in numbers)
        and facts(system_of(f) or "/").get("lab") != "0"]


def forget(m):
    """The rename first: a rekey/ that lost some of its files would be read as a state."""
    rename(m.rekey, m.pki / "rekey.done")
    run(["sync", "-f", m.pki])
    remove(m.pki / "rekey.done")
    run(["sync", "-f", m.pki])


def undo(m):
    swapped = m.swapped()
    if swapped is None:
        raise Failure("no re-key is under way; nothing to undo.")
    enforcing, setup = m.boolean("SecureBoot"), m.setup_mode()
    # Secure Boot on or off: with the old certificate in db the old keys are what starts here once it is on.
    if swapped and "db" not in m.enrolled(m.other):
        raise Failure("the firmware does not hold the old keys any more, so an image signed with them alone would not start. "
                      "Go on instead: phylactery-sb-rekey. Nothing was changed.")
    require_esps(m)
    # Not exchanged: `other` is the new set. Its signature is the first one of what the first run has written, and a firmware can look at that alone.
    if swapped or any(der(m.other / "db/db.pem") in f.read_bytes() for esp in m.esps for f in signed(esp)):
        run(m.way_back())
        run(["sync", "-f", m.profile.parent])
        link = m.profile.parent / os.readlink(m.profile)
        if swapped:
            # Before the exchange, as in the first run: a switch in setup mode left an image, and maybe a boot loader, with the new signature alone.
            write_esps(m, stage(m, link, m.other, also=m.keys))
            exchange(m)
        write_esps(m, stage(m, link, m.keys))
    forget(m)
    print("Back to the old keys; the new ones are deleted. The generation that runs starts with the old keys. "
          "The generations that were deleted do not come back.")
    last = "systemctl reboot" if enforcing else "systemctl reboot --firmware-setup, and switch Secure Boot on there if it is off"
    if setup and m.boolean("SetupMode"):
        print(f"""The firmware is in setup mode. Next:
  systemctl restart secureboot-enroll       puts the old keys in again
  {last}
From here on the machine starts unattended. When the restart fails: journalctl -b -u secureboot-enroll has the cause. A reboot tries it too,
and that start waits at the console for the recovery passphrase, {UNLESS_PROVISIONED}""")
    elif setup:     # secureboot-enroll goes by SetupMode
        print(f"""The platform key is deleted, and this firmware takes keys from the next start on. Next:
  systemctl reboot                          THIS START WAITS AT THE CONSOLE FOR THE RECOVERY PASSPHRASE; secureboot-enroll puts the old keys in
  {last}
From here on the machine starts unattended. That is the way {UNLESS_PROVISIONED}""")
    elif not enforcing:
        print("Secure Boot is not on in this boot: systemctl reboot --firmware-setup, and switch it on there if it is off.")


def check_switch(m, system, action):
    """NixOS runs this before a switch signs or activates anything; exit 1 stops it. What it refuses:
      an image that the firmware would not start: signed with keys it does not hold;
      a lab image. It opens the initrd shell: signed with the keys of a production machine it would open
      that machine's disks, for as long as the keys are in its firmware."""
    lab, swapped, signs = is_lab(system), m.swapped(), action in ("switch", "boot")
    # First: every text below ends in a switch. In setup mode the new keys go in at the next start.
    if signs and swapped and not m.setup_mode() and not m.db_holds(m.db_cert):
        raise Failure(f"new Secure Boot keys are on their way into this machine ({m.rekey}). An image signed now would carry the new "
                      "signature alone, and not start while the firmware does not hold the new keys. Nothing was signed or activated. "
                      "Go on: phylactery-sb-rekey, which puts the new keys into the firmware if it takes them; the next start then waits at the console for "
                      "the recovery passphrase, and there is no way back. Or back to the old keys, while the firmware's db holds them: phylactery-sb-rekey --undo. "
                      "Then switch again.")
    # Not there: nixos-install in a chroot, or a BIOS machine.
    if signs and m.boolean("SecureBoot", absent=False) and not m.setup_mode() and not m.db_holds(m.db_cert):
        raise Failure(f"{other_keys(m)} Nothing was signed or activated.")
    if lab and not m.marker.exists():
        raise Failure("this is a lab configuration, a root shell in the initrd (phylactery.lab, or boot.initrd.systemd.emergencyAccess = true, in it or "
                      f"in a specialisation), and this machine is not marked as a lab machine ({m.marker} is missing). Signed with this machine's "
                      "keys it would open its disks to anybody at the console. Nothing was signed or activated. Use a configuration without "
                      "either. An installer run with PHYLACTERY_LAB=1 makes a lab machine. If a lab image was signed here before, replace "
                      "the keys: phylactery-sb-rekey.")
    if m.marker.exists() and not lab:
        raise Failure(f"this machine is marked as a lab machine ({m.marker}): its keys have signed lab images, which open the initrd "
                      "shell, and those would go on starting beside a production system. Nothing was signed or activated. The way out " +
                      ("begins with the end of the re-key that is under way: phylactery-sb-rekey goes on with it. Then switch again." if swapped else
                       "is new Secure Boot keys: NIXOS_NO_CHECK=1 nixos-rebuild boot with this configuration, reboot, then "
                       "phylactery-sb-rekey, which removes the marker at its end (docs/sb-rekey.md). Run it on the machine itself: "
                       "nixos-rebuild --target-host and scripts/deploy.sh do not pass NIXOS_NO_CHECK on."))
    if signs and not lab:
        # nixos-rebuild puts a system into the profile before it asks here, and leaves it there.
        refused = {n: link for n, link in sorted(m.links().items()) if is_lab(link)}
        if refused:
            raise Failure(f"generation {', '.join(map(str, refused))} of the system profile is a lab configuration; this switch would sign it. "
                          "Nothing was signed or activated. Delete it, then switch again:\n     "
                          # nix-env does not delete the current one.
                          + (f"{' '.join(m.nix_env('--set', system))} && " if os.path.realpath(m.profile) in map(os.path.realpath, refused.values()) else "")
                          + " ".join(m.nix_env("--delete-generations", *refused)))
    if signs and swapped:
        print("phylactery-sb-rekey: this switch signs with the new Secure Boot keys. The re-key is not finished: phylactery-sb-rekey has to run.", file=sys.stderr)


def lock(path, why):
    """Held until the process ends."""
    path.parent.mkdir(parents=True, exist_ok=True)
    f = open(path, "a")
    try:
        fcntl.flock(f, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        raise Failure(f"{why} ({path} is locked). Run this again when it is done. Nothing was changed.") from None
    return f


def main(cfg, argv):
    m = Machine(cfg)
    if len(argv) == 3 and argv[0] == "--check-switch":
        try:
            check_switch(m, argv[1], argv[2])
        except OSError as e:
            raise Failure(f"the Secure Boot keys were not checked: {e}. Nothing was signed or activated.") from e
        return 0
    if argv not in ([], ["--undo"]):
        print("usage: phylactery-sb-rekey [--undo]", file=sys.stderr)
        return 2
    if os.geteuid():
        raise Failure("run this as root")
    # The second is switch-to-configuration's: it signs with the same keys onto the same ESP.
    held = [lock(m.run_dir / "lock/phylactery-sb-rekey.lock", "another phylactery-sb-rekey is at work"),
            lock(m.run_dir / "nixos/switch-to-configuration.lock", "a switch of the system is at work")]
    try:
        if (m.pki / "rekey.done").exists():
            remove(m.pki / "rekey.done")
        if argv:
            undo(m)
        elif m.swapped():
            go_on(m)
        else:
            require_esps(m)
            start(m)
    except (OSError, subprocess.TimeoutExpired, CommandFailed) as e:
        raise Failure(f"{e}\n{AGAIN}") from e
    del held
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main(json.loads(Path(sys.argv[1]).read_text()), sys.argv[2:]))
    except (Failure, OSError) as e:
        print(f"phylactery-sb-rekey: {e}", file=sys.stderr)
        sys.exit(1)
