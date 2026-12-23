# After volume-swap-target.py. The images of generation 1 are saved and generation 2 is the
# current one when the keys are replaced. Wrong changes it catches: the old key left in the firmware
# (the saved image starts); images with the new signature alone before the firmware has the new
# key (the box does not start after an interruption); an older generation signed again by a later
# switch; the volumes not bound again; an enrollment that keeps what the firmware had; no way back
# after a switch that was refused.
import gzip
_ = shutil   # imported for volume-swap.py
PKI = "/var/lib/sbctl"
ENDS = [r"DATA: \w+", STOP]
PROFILE = "/nix/var/nix/profiles/system"
REFUSED = r'failed to load Boot[0-9A-F]{4} "saved"[^\n]*(Access Denied|Security Violation)'


def nixos_rebuild(system):
    """nixos-rebuild boot, from the point where the system is built, in its order: the profile, then the
    switch, whose refusal leaves the system in the profile. (exit code, output)"""
    machine.succeed(f"nix-env -p {PROFILE} --set {system}")
    rc, out = machine.execute(f"{system}/bin/switch-to-configuration boot 2>&1")
    print(out)
    return rc, out


def current():
    """The number the profile points to."""
    return machine.succeed(f"readlink {PROFILE}").split("-")[1]


def do_as_told(text):
    """The nix-env command in a text of the tool."""
    command = re.search(r"nix-env .*", text)
    assert command, text
    machine.succeed(command[0].strip())


def generations_on_esp():
    return {re.match(r"nixos-generation-(\d+)-", n)[1] for n in on_esp()}


def on_esp():
    return machine.succeed("ls /boot/EFI/Linux").split()


def signed_with(cert, files):
    """Which of the files under /boot carry a signature of this certificate."""
    return [f for f in files if machine.execute(f"sbverify --cert {cert} /boot/{f}")[0] == 0]


def booted():
    return machine.succeed("readlink -f /run/booted-system").strip()


def boot_entry(label, loader):
    out = machine.succeed("efibootmgr")
    if not re.search(rf"^Boot[0-9A-F]{{4}}\*? {label}\b", out, re.M):
        out = machine.succeed(f"efibootmgr -C -d /dev/vdb -p 1 -L {label} -l '{loader}'")
    return re.search(rf"^Boot([0-9A-F]{{4}})\*? {label}\b", out, re.M)[1]


def put_back():
    """Whoever kept the images of generation 1 writes them to the ESP again and starts one: the
    firmware loads it directly, without a boot loader in between."""
    machine.succeed("mkdir -p /boot/EFI/saved && cp /root/saved/Linux/nixos-generation-1-[!s]*.efi /boot/EFI/saved/one.efi"
                    " && cp -n /root/saved/nixos/* /boot/EFI/nixos/ && sync -f /boot")
    machine.succeed(f"efibootmgr -q -n {boot_entry('saved', chr(92) + 'EFI' + chr(92) + 'saved' + chr(92) + 'one.efi')}")


def power_on(answer=None, saved=False):
    """Off and on into the target, or directly into the saved image; it has to reach the target's data.
    BootNext each time: OVMF puts the first disk back in front of the boot order."""
    if saved:
        put_back()
    else:
        next_boot_is_target()
    off()
    machine.start()
    text = read_console(ENDS, answer, 240)
    t.assertIn("DATA: REAL", text)
    settled()
    return text


def settled():
    t.assertEqual(hostname(), "target")
    machine.wait_until_succeeds("systemctl show -p SubState --value tpm-unlock-status | grep -qxE 'exited|failed'")


def rekey(command="phylactery-sb-rekey", answer="yes"):
    rc, out = machine.execute(f"echo {answer} | RECOVERY_KEY_FILE=/run/recovery {command} 2>&1")
    print(out)
    return rc, out


def in_firmware(cert):
    """Which of PK, KEK and db have the bytes of this certificate."""
    machine.succeed(f"openssl x509 -in {cert} -outform DER -out /run/cert.der")
    return machine.succeed("""python3 - <<'E'
import glob
cert = open("/run/cert.der", "rb").read()
print(*[n for n in ("PK", "KEK", "db") for f in glob.glob(f"/sys/firmware/efi/efivars/{n}-*") if cert in open(f, "rb").read()])
E""").split()


with subtest("generation 1 installed and enrolled; generation 2 beside it, both signed"):
    install()
    unattended("first boot")
    # What nix-env --set asks for: the store paths of the disk as the target's nix knows them. In parts, as a
    # command line has an upper limit.
    registration = base64.b64encode(gzip.compress(Path(f"{TARGET_CLOSURE}/registration").read_bytes())).decode()
    for i in range(0, len(registration), 60000):
        machine.succeed(f"printf %s {registration[i:i + 60000]} >> /root/registration")
    machine.succeed("base64 -d /root/registration | gzip -d | nix-store --load-db")
    t.assertEqual((nixos_rebuild(SYSTEMS["second"])[0], current()), (0, "2"))
    t.assertEqual(len(on_esp()), 4)
    machine.succeed("cp -r /boot/EFI /root/saved")

with subtest("a lab configuration on this machine, a production one on a lab machine: refused before an image is signed"):
    before = machine.succeed("cd /boot && find EFI loader -type f | sort | xargs sha256sum")
    rc, out = nixos_rebuild(SYSTEMS["lab"])
    t.assertEqual((rc != 0, "not marked as a lab machine" in out, "replace the keys: phylactery-sb-rekey" in out, current()), (True, True, True, "3"), out)
    machine.succeed(f"printf {RECOVERY} > /run/recovery")
    do_as_told(rekey()[1])          # this boot runs generation 1
    t.assertEqual(current(), "1")
    rc, out = nixos_rebuild(SYSTEMS["second"])   # would sign the lab system, which is still there
    t.assertEqual((rc != 0, "--delete-generations 3" in out), (True, True), out)
    do_as_told(out)
    machine.succeed("touch /etc/phylactery/lab")
    rc, out = machine.execute(f"{SYSTEMS['second']}/bin/switch-to-configuration boot 2>&1")
    t.assertEqual((rc != 0, "marked as a lab machine" in out, "then phylactery-sb-rekey" in out), (True, True, True), out)
    machine.succeed(f"rm /etc/phylactery/lab && nix-env -p {PROFILE} --switch-generation 2")
    t.assertEqual(machine.succeed("cd /boot && find EFI loader -type f | sort | xargs sha256sum"), before)

with subtest("before: the saved image of generation 1 starts and gets the keys from the TPM"):
    text = power_on(saved=True)
    t.assertNotIn(PROMPT, text)
    t.assertEqual(booted(), TOPLEVEL)
    machine.succeed(f"printf {RECOVERY} > /run/recovery")
    t.assertIn("Reboot into generation 2", rekey()[1])
    machine.succeed("rm -r /boot/EFI/saved")

with subtest("interrupted when the images are signed and the keys not exchanged: it starts as before"):
    t.assertNotIn(PROMPT, power_on())
    t.assertEqual(booted(), SYSTEMS["second"])
    machine.succeed("systemctl is-active tpm-unlock-status")
    machine.succeed(f"cp {PKI}/keys/db/db.pem /root/old.pem && printf {RECOVERY} > /run/recovery")
    machine.succeed("""cat > /run/cut.py <<'E'
import importlib.util, os, sys
spec = importlib.util.spec_from_file_location("tool", sys.argv[1])
tool = importlib.util.module_from_spec(spec)
spec.loader.exec_module(tool)
real = tool.run
tool.run = lambda args, **kw: os._exit(9) if args[0] == "mv" else real(args, **kw)
tool.main(tool.json.loads(open(sys.argv[2]).read()), sys.argv[3:])
E
sed 's|python3 -I |python3 /run/cut.py |' "$(command -v phylactery-sb-rekey)" > /run/cut && grep -q /run/cut.py /run/cut""")
    next_boot_is_target()
    machine.succeed("sync")
    t.assertEqual(rekey("bash /run/cut")[0], 9)
    machine.crash()   # no sync after the tool: what it did not write itself is lost
    machine.start()
    text = read_console(ENDS)
    t.assertIn("DATA: REAL", text)
    t.assertNotIn(PROMPT, text)
    settled()
    t.assertEqual(booted(), SYSTEMS["second"])

with subtest("run again: only the current generation is left, on the ESP and in the profile"):
    machine.succeed(f"printf {RECOVERY} > /run/recovery")
    rc, out = rekey()
    t.assertEqual(rc, 0)
    t.assertIn("systemctl reboot --firmware-setup", out)
    names = on_esp()
    t.assertEqual(sorted(re.sub(r"-[^-]*\.efi$", "", n) for n in names), ["nixos-generation-2", "nixos-generation-2-specialisation-firstboot"])
    t.assertEqual({machine.succeed(f"grep -aoE 'init=[^ ]+/init' /boot/EFI/Linux/{n}").strip() for n in names},
                  {f"init={machine.succeed(f'readlink -f {PROFILE}{at}').strip()}/init" for at in ("", "/specialisation/firstboot")})
    loaders = ["EFI/BOOT/BOOTX64.EFI", "EFI/systemd/systemd-bootx64.efi"]
    images = [f"EFI/Linux/{n}" for n in names] + loaders
    for cert in ("/root/old.pem", f"{PKI}/keys/db/db.pem"):
        t.assertEqual(signed_with(cert, images), images)
    t.assertEqual(machine.succeed(f"ls -d {PROFILE}-*-link").split(), [f"{PROFILE}-2-link"])
    t.assertIn("still holds the old keys", rekey()[1])
    # what the texts of the tool name, for root's shell
    machine.succeed("for p in cryptsetup systemd-cryptenroll phylactery-luks-slots nix-env tpm-enroll; do command -v $p || exit 1; done")

with subtest("a switch in between is refused and stays in the profile; the way back; then all from the start"):
    rc, out = nixos_rebuild(SYSTEMS["third"])
    t.assertEqual((rc != 0, "Run phylactery-sb-rekey" in out, current(), generations_on_esp()), (True, True, "3", {"2"}), out)
    t.assertIn("phylactery-sb-rekey --undo", rekey()[1])
    t.assertEqual(rekey("phylactery-sb-rekey --undo")[0], 0)
    t.assertEqual((current(), generations_on_esp(), machine.succeed(f"ls {PKI}").split()), ("2", {"2"}, ["GUID", "keys"]))
    images = [f"EFI/Linux/{n}" for n in on_esp()] + loaders
    machine.succeed(f"cmp /root/old.pem {PKI}/keys/db/db.pem")
    t.assertEqual(signed_with("/root/old.pem", images), images)
    t.assertNotIn(PROMPT, power_on())
    t.assertEqual(booted(), SYSTEMS["second"])
    machine.succeed(f"systemctl is-active tpm-unlock-status && printf {RECOVERY} > /run/recovery")
    t.assertEqual(rekey()[0], 0)
    t.assertEqual(machine.succeed(f"ls -d {PROFILE}-*-link").split(), [f"{PROFILE}-2-link"])

with subtest("at the firmware screen the platform key is deleted, KEK and db stay; the start after it asks and enrolls"):
    machine.succeed(f"printf 'keydir: {PKI}/rekey/keys\\nguid: {PKI}/GUID\\n' > /run/sbctl.conf && chattr -i /sys/firmware/efi/efivars/PK-*"
                    " && sbctl --config /run/sbctl.conf reset 2>&1")
    text = power_on(answer=RECOVERY)
    t.assertIn(PROMPT, text)
    print(machine.succeed("journalctl -b -u secureboot-enroll -o cat --no-pager"))
    machine.succeed("systemctl is-active secureboot-enroll")
    machine.succeed(f"printf {RECOVERY} > /run/recovery")
    t.assertIn("Reboot: that start asks", rekey()[1])

with subtest("the first start with the new keys asks; the second run binds the volumes and deletes the old keys"):
    text = power_on(answer=RECOVERY)
    t.assertIn(PROMPT, text)
    t.assertIn("Secure Boot: enabled (user)", machine.succeed("bootctl status"))
    machine.succeed(f"printf {RECOVERY} > /run/recovery")
    rc, out = rekey()
    t.assertEqual(rc, 0)
    t.assertEqual(sorted(machine.succeed(f"ls {PKI}").split()), ["GUID", "keys"])
    machine.succeed("systemctl is-active secureboot-enroll")

with subtest("the saved image again: the firmware refuses it, and the same power-on ends secured, unattended"):
    # Behind the saved image: the first disk's system, signed with the old key too, then the target.
    entries = re.findall(r"^Boot([0-9A-F]{4})", machine.succeed("efibootmgr"), re.M)
    put_back()
    saved, target = boot_entry("saved", ""), boot_entry("target", "")
    machine.succeed(f"efibootmgr -q -o {','.join([target] + [e for e in entries if e not in (saved, target)])}")
    off()
    machine.start()
    text = read_console(ENDS + [re.escape(PROMPT)])
    print("\n".join(line for line in text.splitlines() if "BdsDxe" in line))
    assert re.search(REFUSED, text), "the firmware did not refuse the saved image:\n" + text[:3000]
    t.assertEqual(("DATA: REAL" in text, PROMPT in text), (True, False))
    settled()
    t.assertEqual(booted(), SYSTEMS["second"])
    machine.succeed("systemctl is-active tpm-unlock-status")
    t.assertEqual(machine.succeed(STATE).strip(), "checked")
    t.assertEqual((in_firmware("/root/old.pem"), in_firmware(f"{PKI}/keys/db/db.pem")), ([], ["db"]))
    machine.succeed("rm -r /boot/EFI/saved")

with subtest("a later switch signs with the new key, and generation 1 does not come back"):
    t.assertEqual(nixos_rebuild(SYSTEMS["third"])[0], 0)
    names = on_esp()
    t.assertEqual(generations_on_esp(), {"2", "3"})
    third = [f"EFI/Linux/{n}" for n in names if "generation-3-" in n]
    t.assertEqual((signed_with(f"{PKI}/keys/db/db.pem", third), signed_with("/root/old.pem", third)), (third, []))
    machine.succeed("systemctl start phylactery-status")
    said = json.loads(machine.succeed("jq -c '.unlock | [.secure_boot_keys, .signed_images]' /run/phylactery/status.json"))
    created = machine.succeed(f"date -u -d \"$(openssl x509 -noout -startdate -in {PKI}/keys/db/db.pem | cut -d= -f2)\" +%FT%TZ").strip()
    t.assertEqual(said, [{"state": "enrolled", "created": created}, len(names)])
print("### the re-key: done")
