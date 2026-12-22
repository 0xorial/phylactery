"""phylactery-volume-list: the values phylactery-volume-check expects (modules/volume-check.nix).

Everything here is computed, nothing is read from PCR 15: the running system's PCR 15
already has every volume in it, and with the key a boot can be predicted before it happens.
What the boot did measure (systemd's event log) is compared with the prediction.
"""
import base64
import hashlib
import hmac
import json
import os
import re
import subprocess
import sys
import tempfile
from pathlib import Path

LIST = "EFI/phylactery/volumes"
HEAD = "phylactery volume list 1"
STATE = Path("/run/phylactery/volume-check")
EVENT_LOG = Path("/run/log/systemd/tpm2-measure.log")
PCRS = Path("/sys/class/tpm/tpm0/pcr-sha256")
ZERO = bytes(32)
# Zero in a boot with nothing loaded beside the signed image. The boot stub loads
# credentials (PCR 12; systemd takes units from them) and system extensions (PCR 13) from
# the ESP unsigned: a slot bound to PCR 7 alone opens for a boot that runs such a unit.
# PCR 13 is a precaution: nothing in the present initrd reads the extensions.
STUB_PCRS = (12, 13)


class Failure(Exception):
    """A message for the operator; ends the run with exit 1."""


def run(args, **kw):
    r = subprocess.run(args, capture_output=True, timeout=300, **kw)
    if r.returncode:
        raise Failure(f"{' '.join(map(str, args))}: exit {r.returncode}: {(r.stderr or r.stdout).decode(errors='replace').strip()}")
    return r.stdout


def pcr(n):
    try:
        return bytes.fromhex((PCRS / str(n)).read_text().strip())
    except OSError as e:
        raise Failure(f"PCR {n} (SHA-256) not read: {e}") from e


def header(device):
    try:
        return json.loads(run(["cryptsetup", "luksDump", "--dump-json-metadata", device]))
    except ValueError as e:
        raise Failure(f"the LUKS2 metadata of {device} is not JSON: {e}") from e


def mapping_of_header(meta, device):
    """The text `mapping` in volume-check.nix makes of the kernel's table, from the header."""
    segments = list(meta["segments"].values())
    if len(segments) != 1 or segments[0]["type"] != "crypt" or "integrity" in segments[0]:
        raise Failure(f"{device}: its data is not one plain dm-crypt segment; not supported here")
    s = segments[0]
    if s["encryption"] != "aes-xts-plain64":
        raise Failure(f"{device}: its data cipher is {s['encryption']}, expected aes-xts-plain64")
    sizes = {k["key_size"] for k in meta["keyslots"].values()}
    if len(sizes) != 1:
        raise Failure(f"{device}: its key slots hold keys of different sizes: {sorted(sizes)}")
    sector = int(s["sector_size"])
    return (f"0 crypt {s['encryption']} {sizes.pop()} {int(s['iv_tweak'])} {int(s['offset']) // 512}"
            + (f" sector_size:{sector}" if sector != 512 else ""))


FLAGS = {"allow_discards", "same_cpu_crypt", "submit_from_crypt_cpus", "no_read_workqueue", "no_write_workqueue", "high_priority"}


def mapping_of_kernel(name):
    out = []
    for line in run(["dmsetup", "table", name]).decode().splitlines():
        f = line.split()
        if f[2] != "crypt":
            out.append(line)
            continue
        key = f[4]
        size = int(key.split(":")[1]) if key.startswith(":") else 0 if key in ("-", "0") else len(key) // 2
        out.append(" ".join([f[0], "crypt", f[3], str(size), f[5], f[7]] + [o for o in f[9:] if o not in FLAGS]))
    return ";".join(out)


def measured_this_boot():
    """{"cryptsetup:NAME:UUID": digest} from systemd's log of what it extended, last one wins."""
    found = {}
    try:
        text = EVENT_LOG.read_text()
    except FileNotFoundError:
        return found
    for record in re.split("[\x1e\n]", text):
        if not record.strip():
            continue
        e = json.loads(record)
        word = (e.get("content") or {}).get("string", "")
        if e.get("pcr") == 15 and word.startswith("cryptsetup:"):
            found[word] = next((bytes.fromhex(d["digest"]) for d in e["digests"] if d["hashAlg"] == "sha256"), None)
    return found


def need_a_measured_boot(measured):
    """New slots replace the ones that work now, and open only if systemd measures on this
    machine. So one boot of this system has to have shown that it does. Any volume will do:
    one that was opened by hand since (a new disk) is measured from the next boot on."""
    if not STATE.exists():
        raise Failure("the initrd of this boot did not have the volume check: it is one from before the update. "
                      "Reboot into the present system first; with the TPM slots as they are it starts as before. Then run this again")
    if not measured:
        raise Failure("this boot opened its volumes without measuring one into PCR 15, and with new TPM slots the next one would be stopped. "
                      "systemd measures only when the boot stub says that it does (EFI variable StubPcrKernelImage), and is silent about it")


def extend(value, digest):
    return hashlib.sha256(value + digest).digest()


def volume_key(device, key_file, tmp):
    out = Path(tmp) / "vk"
    run(["cryptsetup", "luksDump", "--batch-mode", "--dump-volume-key", "--volume-key-file", out, "--key-file", key_file, device])
    try:
        return out.read_bytes()
    finally:
        out.unlink()


def predict(volumes, key_file):
    """PCR 15 after each volume: [(name, device, before, after)]."""
    measured = measured_this_boot()
    need_a_measured_boot(measured)
    value, rows = ZERO, []
    with tempfile.TemporaryDirectory(dir="/run", prefix="phylactery-") as tmp:   # /run: memory, mode 0700
        for n, (name, device) in enumerate(volumes, 1):
            meta = header(device)
            uuid = run(["cryptsetup", "luksUUID", device]).decode().strip()
            word = f"cryptsetup:{name}:{uuid}"
            digest = hmac.new(volume_key(device, key_file, tmp), word.encode(), hashlib.sha256).digest()
            if word in measured and measured[word] != digest:
                raise Failure(f"{name}: this boot measured {device} as {(measured[word] or b'').hex() or 'nothing'}, computed {digest.hex()}. "
                              f"If it was encrypted again since: start with the boot entry ending in -firstboot, then run this again")
            mapping = mapping_of_header(meta, device)
            if Path("/dev/mapper", name).exists() and (kernel := mapping_of_kernel(name)) != mapping:
                raise Failure(f"{name}: the kernel maps '{kernel}', the header of {device} says '{mapping}'")
            before = value
            value = extend(value, digest)
            value = extend(value, hashlib.sha256(f"phylactery:volume:{n}:{name}:{mapping}".encode()).digest())
            rows.append((name, device, before, value))
    return rows


def need_the_esp(esp):
    """A list written into the empty directory under an ESP that is not mounted would look
    right here and be missing in the next boot."""
    path = os.path.realpath(esp)
    os.listdir(path)   # an automount mounts here
    kind = None
    for line in Path("/proc/self/mountinfo").read_text().splitlines():
        mount, fs = line.split(" - ", 1)
        if mount.split()[4] == path:
            kind = fs.split()[0]
    if kind != "vfat":
        raise Failure(f"the ESP is not mounted at {path} ({'nothing is' if kind is None else kind + ' is'}): mount it, then run this again")


def refusal(path, names):
    """Why the initrd would not accept the list at `path` for these volumes, or None."""
    r = subprocess.run(["phylactery-volume-check", "verify", path, *names], capture_output=True, text=True, timeout=60)
    return (r.stdout + r.stderr).strip() or f"exit {r.returncode}" if r.returncode else None


def write_list(esp, rows, sign_key):
    """The signed list, checked as the initrd will check it, then put in place by a rename."""
    body = "\n".join([HEAD] + [f"{name} {after.hex()}" for name, _, _, after in rows]) + "\n"
    signature = run(["openssl", "dgst", "-sha256", "-sign", sign_key], input=body.encode())
    path = esp / LIST
    path.parent.mkdir(parents=True, exist_ok=True)
    new = path.with_name("volumes.new")
    with open(new, "w") as f:
        f.write(body + "signature " + base64.b64encode(signature).decode() + "\n")
        f.flush()
        os.fsync(f.fileno())
    if why := refusal(new, [name for name, *_ in rows]):
        new.unlink()
        raise Failure(f"the initrd would not accept the list signed with {sign_key}: {why}")
    os.rename(new, path)
    run(["sync", "-f", path])


def read_list(esp):
    try:
        lines = (esp / LIST).read_text().splitlines()
    except FileNotFoundError:
        raise Failure(f"there is no volume list at {esp / LIST}") from None
    except (OSError, ValueError) as e:
        raise Failure(f"{esp / LIST} not read: {e}") from e
    return [tuple(line.split()) for line in lines[1:] if not line.startswith("signature ")]


def policy_hash(values):
    """The TPM's PolicyPCR digest over {pcr: value}, SHA-256 bank."""
    bitmap = bytearray(3)
    for n in values:
        bitmap[n // 8] |= 1 << (n % 8)
    selection = (1).to_bytes(4, "big") + (0x000B).to_bytes(2, "big") + bytes([3]) + bitmap
    digest = hashlib.sha256(b"".join(values[n] for n in sorted(values))).digest()
    return hashlib.sha256(ZERO + (0x0000017F).to_bytes(4, "big") + selection + digest).hexdigest()


SRK_HANDLE = "0x81000001"   # where systemd and the TCG keep the storage root key


def storage_key():
    """The public part of this TPM's storage root key, or None when it has none: a TPM
    that systemd has not used yet. A slot's key is sealed under the one of its TPM."""
    handles = run(["tpm2_getcap", "handles-persistent"]).decode().split()
    if SRK_HANDLE not in (h.lower() for h in handles):
        return None
    with tempfile.TemporaryDirectory(dir="/run", prefix="phylactery-") as tmp:
        out = Path(tmp) / "srk"
        run(["tpm2_readpublic", "-Q", "-c", SRK_HANDLE, "-f", "tss", "-o", out])
        return out.read_bytes()


def slots(esp, volumes):
    need_the_esp(esp)
    listed = read_list(esp)
    if why := refusal(esp / LIST, [name for name, _ in volumes]):
        raise Failure(f"the initrd would not accept {esp / LIST}: {why}")
    before, rows, srk = ZERO, [], storage_key()
    for (name, device), row in zip(volumes, listed):
        want = policy_hash({7: pcr(7), 15: before, **{n: ZERO for n in STUB_PCRS}})
        states = set()
        for token in (header(device).get("tokens") or {}).values():
            if token["type"] == "systemd-tpm2" and token["keyslots"]:
                h = token["tpm2-policy-hash"]
                if want not in (h if isinstance(h, list) else [h]):
                    states.add("other")
                elif srk is None or srk not in base64.b64decode(token.get("tpm2_srk", "")):
                    states.add("other_tpm")
                else:
                    states.add("fits")
        rows.append((name, next((s for s in ("fits", "other_tpm", "other") if s in states), "none")))
        before = bytes.fromhex(row[1])
    return rows


def main(argv):
    esp = Path(os.environ.get("ESP", "/boot"))
    if len(argv) >= 4 and argv[0] == "write" and argv[1] == "--key-file":
        volumes = [tuple(a.split("=", 1)) for a in argv[3:]]
        need_the_esp(esp)
        for n in STUB_PCRS:
            if pcr(n) != ZERO:
                there = [str(f) for g in ("loader/credentials/*.cred", "EFI/Linux/*.efi.extra/*.cred", "EFI/Linux/*.efi.extra/*.raw") for f in esp.glob(g)]
                raise Failure(f"PCR {n} is {pcr(n).hex()}, not zero: this boot loaded something beside the signed image. "
                              + (f"Remove {' '.join(there)}, reboot, run this again" if there else
                                 "No *.cred or *.raw is in loader/credentials or EFI/Linux/<image>.efi.extra now; a loader entry or the boot menu may have changed the command line. Reboot, run this again"))
        rows = predict(volumes, argv[2])
        write_list(esp, rows, os.environ["SIGN_KEY"])
        for name, device, before, _ in rows:
            fixed = "".join(f"+{n}:sha256={ZERO.hex()}" for n in STUB_PCRS)
            print(name, device, f"7{fixed}+15:sha256={before.hex()}")
        return 0
    if len(argv) >= 2 and argv[0] == "slots":
        for name, state in slots(esp, [tuple(a.split("=", 1)) for a in argv[1:]]):
            print(name, state)
        return 0
    print("usage: phylactery-volume-list write --key-file FILE NAME=DEVICE... | slots NAME=DEVICE...", file=sys.stderr)
    return 2


if __name__ == "__main__":
    try:
        sys.exit(main(sys.argv[1:]))
    except (Failure, OSError, subprocess.TimeoutExpired) as e:
        print(f"phylactery-volume-list: {e}", file=sys.stderr)
        sys.exit(1)
