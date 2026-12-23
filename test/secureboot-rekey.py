# After volume-swap-target.py. The keys are replaced twice: through the firmware screen, for a firmware that
# refuses them from the running system, then from the running system. An image signed before is saved each time.
# Wrong changes it catches: the old key left in the firmware (the saved image starts); images with the
# new signature alone before the firmware has the new key (the box does not start after an interruption);
# an older generation signed again by a later switch; the volumes not bound again, or bound in the boot that
# wrote the keys, so that the next start asks; an enrollment that keeps what the firmware had, or that does
# not run because SecureBoot reads 1 still; no way back after a switch that was refused.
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


def put_back(generation):
    """Whoever kept the images of this generation writes them to the ESP again and starts one: the
    firmware loads it directly, without a boot loader in between."""
    machine.succeed(f"mkdir -p /boot/EFI/saved && cp $(ls /root/saved/Linux/nixos-generation-{generation}-*.efi | grep -v -e -specialisation-) /boot/EFI/saved/one.efi"
                    " && cp -n /root/saved/nixos/* /boot/EFI/nixos/ && sync -f /boot")
    machine.succeed(f"efibootmgr -q -n {boot_entry('saved', chr(92) + 'EFI' + chr(92) + 'saved' + chr(92) + 'one.efi')}")


def power_on(answer=None, saved=False):
    """Off and on into the target, or directly into the saved image; it has to reach the target's data.
    BootNext each time: OVMF puts the first disk back in front of the boot order."""
    if saved:
        put_back(1)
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


def changed(what):
    """The tool with a change in its Python, as a command. For this boot: /run."""
    machine.succeed(f"""cat > /run/changed.py <<'E'
import importlib.util, os, sys
spec = importlib.util.spec_from_file_location("tool", sys.argv[1])
tool = importlib.util.module_from_spec(spec)
spec.loader.exec_module(tool)
real = tool.run
def run(args, **kw):
{what}
    return real(args, **kw)
tool.run = run
sys.exit(tool.main(tool.json.loads(open(sys.argv[2]).read()), sys.argv[3:]))
E
sed 's|python3 -I |python3 /run/changed.py |' "$(command -v phylactery-sb-rekey)" > /run/changed && grep -q /run/changed.py /run/changed""")
    return "bash /run/changed"


def refused_by_the_firmware():
    """The deletion of the platform key comes signed with another key than the one the firmware holds."""
    return changed("""    if args[0] == "sbctl" and args[-1] == "reset":
        args[2].write_text(args[2].read_text().replace("/rekey/keys", "/keys"))""")


def delete_platform_key():
    """By hand, with what the first run left: as at the firmware screen. The rest of this boot, SecureBoot reads 1."""
    machine.succeed(f"printf 'keydir: {PKI}/rekey/keys\\nguid: {PKI}/GUID\\n' > /run/sbctl.conf && chattr -i /sys/firmware/efi/efivars/PK-*"
                    " && sbctl --config /run/sbctl.conf reset 2>&1")
    t.assertEqual([machine.succeed(f"od -An -tu1 -j4 /sys/firmware/efi/efivars/{name}-*").strip() for name in ("SecureBoot", "SetupMode")], ["1", "1"])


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
    cut = changed("""    if args[0] == "mv":
        os._exit(9)""")
    next_boot_is_target()
    machine.succeed("sync")
    t.assertEqual(rekey(cut)[0], 9)
    machine.crash()   # no sync after the tool: what it did not write itself is lost
    machine.start()
    text = read_console(ENDS)
    t.assertIn("DATA: REAL", text)
    t.assertNotIn(PROMPT, text)
    settled()
    t.assertEqual(booted(), SYSTEMS["second"])

with subtest("run again, the firmware refuses the write: it is as before, and only the current generation is left"):
    machine.succeed(f"printf {RECOVERY} > /run/recovery")
    refused = refused_by_the_firmware()
    rc, out = rekey(refused)
    t.assertEqual((rc, "the firmware keeps its platform key" in out, "systemctl reboot --firmware-setup" in out), (1, True, True))
    t.assertEqual((in_firmware("/root/old.pem"), in_firmware(f"{PKI}/keys/db/db.pem")), (["db"], []))
    names = on_esp()
    t.assertEqual(sorted(re.sub(r"-[^-]*\.efi$", "", n) for n in names), ["nixos-generation-2", "nixos-generation-2-specialisation-firstboot"])
    t.assertEqual({machine.succeed(f"grep -aoE 'init=[^ ]+/init' /boot/EFI/Linux/{n}").strip() for n in names},
                  {f"init={machine.succeed(f'readlink -f {PROFILE}{at}').strip()}/init" for at in ("", "/specialisation/firstboot")})
    loaders = ["EFI/BOOT/BOOTX64.EFI", "EFI/systemd/systemd-bootx64.efi"]
    images = [f"EFI/Linux/{n}" for n in names] + loaders
    for cert in ("/root/old.pem", f"{PKI}/keys/db/db.pem"):
        t.assertEqual(signed_with(cert, images), images)
    t.assertEqual(machine.succeed(f"ls -d {PROFILE}-*-link").split(), [f"{PROFILE}-2-link"])
    # what the texts of the tool name, for root's shell
    machine.succeed("for p in cryptsetup systemd-cryptenroll phylactery-luks-slots nix-env tpm-enroll; do command -v $p || exit 1; done")

with subtest("a switch in between is refused and stays in the profile; the way back; then all from the start"):
    rc, out = nixos_rebuild(SYSTEMS["third"])
    t.assertEqual((rc != 0, "Go on: phylactery-sb-rekey" in out, current(), generations_on_esp()), (True, True, "3", {"2"}), out)
    t.assertIn("phylactery-sb-rekey --undo", rekey(refused)[1])
    t.assertEqual(rekey("phylactery-sb-rekey --undo")[0], 0)
    t.assertEqual((current(), generations_on_esp(), machine.succeed(f"ls {PKI}").split()), ("2", {"2"}, ["GUID", "keys"]))
    images = [f"EFI/Linux/{n}" for n in on_esp()] + loaders
    machine.succeed(f"cmp /root/old.pem {PKI}/keys/db/db.pem")
    t.assertEqual(signed_with("/root/old.pem", images), images)
    t.assertNotIn(PROMPT, power_on())
    t.assertEqual(booted(), SYSTEMS["second"])
    machine.succeed(f"systemctl is-active tpm-unlock-status && printf {RECOVERY} > /run/recovery")
    t.assertIn("the firmware keeps its platform key", rekey(refused_by_the_firmware())[1])
    t.assertEqual(machine.succeed(f"ls -d {PROFILE}-*-link").split(), [f"{PROFILE}-2-link"])

with subtest("the platform key deleted, the new keys not in, and a switch, which passes: the way back, and what the banner says until the old keys are in"):
    delete_platform_key()
    t.assertEqual((nixos_rebuild(SYSTEMS["third"])[0], generations_on_esp()), (0, {"2", "3"}))
    rc, out = rekey("phylactery-sb-rekey --undo")
    t.assertEqual((rc, "systemctl restart secureboot-enroll" in out, current(), generations_on_esp()), (0, True, "2", {"2"}), out)
    machine.execute("systemctl restart tpm-unlock-status phylactery-console-status")   # the first fails: not secured
    t.assertIn("NO PLATFORM KEY", machine.succeed("cat /etc/issue.d/phylactery.issue"))
    machine.succeed("systemctl start phylactery-status")
    t.assertEqual(machine.succeed("jq -r '.unlock | .stage, .secure_boot' /run/phylactery/status.json").split(), ["boot1_enroll_failed", "off_setup_mode"])
    machine.succeed("systemctl restart secureboot-enroll")
    t.assertNotIn(PROMPT, power_on())
    t.assertEqual(booted(), SYSTEMS["second"])
    machine.succeed(f"systemctl is-active tpm-unlock-status && printf {RECOVERY} > /run/recovery")
    t.assertIn("the firmware keeps its platform key", rekey(refused_by_the_firmware())[1])

with subtest("at the firmware screen the platform key is deleted, KEK and db stay; the start after it asks and enrolls"):
    delete_platform_key()
    text = power_on(answer=RECOVERY)
    t.assertIn(PROMPT, text)
    print(machine.succeed("journalctl -b -u secureboot-enroll -o cat --no-pager"))
    machine.succeed("systemctl is-active secureboot-enroll")
    machine.succeed(f"printf {RECOVERY} > /run/recovery")
    t.assertIn("Secure Boot is not on in this boot", rekey()[1])

with subtest("the first start with the new keys asks; the second run binds the volumes and deletes the old keys"):
    text = power_on(answer=RECOVERY)
    t.assertIn(PROMPT, text)
    t.assertIn("Secure Boot: enabled (user)", machine.succeed("bootctl status"))
    machine.succeed(f"printf {RECOVERY} > /run/recovery")
    rc, out = rekey()
    t.assertEqual(rc, 0)
    t.assertEqual(sorted(machine.succeed(f"ls {PKI}").split()), ["GUID", "keys"])
    machine.succeed("systemctl is-active secureboot-enroll")

with subtest("once more, from the running system: the firmware holds the new keys at the end of the first run, and nothing is bound in this boot"):
    machine.succeed(f"rm -r /root/saved && cp -r /boot/EFI /root/saved && cp {PKI}/keys/db/db.pem /root/second.pem")
    rc, out = rekey()
    print(machine.succeed("journalctl -b -u secureboot-enroll -o cat --no-pager; od -An -tu1 -j4 /sys/firmware/efi/efivars/SecureBoot-*; od -An -tu1 -j4 /sys/firmware/efi/efivars/SetupMode-*"))
    t.assertEqual((rc, "WAITS AT THE CONSOLE" in out.split("Type yes")[1]), (0, True))
    for where, held in (("keys", True), ("rekey/keys", False)):
        for name in ("PK", "KEK", "db"):
            t.assertEqual(in_firmware(f"{PKI}/{where}/{name}/{name}.pem"), [name] if held else [])
    rc, out = rekey()
    t.assertEqual((rc, "Reboot: that start asks" in out), (1, True))
    t.assertIn("does not hold the old keys any more", rekey("phylactery-sb-rekey --undo")[1])
    t.assertEqual((nixos_rebuild(SYSTEMS["third"])[0], generations_on_esp()), (0, {"2", "3"}))
    text = power_on(answer=RECOVERY)
    t.assertIn(PROMPT, text)
    t.assertEqual(booted(), SYSTEMS["third"])
    t.assertIn("Secure Boot: enabled (user)", machine.succeed("bootctl status"))
    machine.succeed(f"printf {RECOVERY} > /run/recovery")
    t.assertEqual(rekey()[0], 0)
    t.assertEqual(sorted(machine.succeed(f"ls {PKI}").split()), ["GUID", "keys"])

with subtest("the saved image again: the firmware refuses it, and the same power-on ends secured, unattended"):
    # Behind the saved image: the first disk's system, signed with the old key too, then the target.
    entries = re.findall(r"^Boot([0-9A-F]{4})", machine.succeed("efibootmgr"), re.M)
    put_back(2)
    saved, target = boot_entry("saved", ""), boot_entry("target", "")
    machine.succeed(f"efibootmgr -q -o {','.join([target] + [e for e in entries if e not in (saved, target)])}")
    off()
    machine.start()
    text = read_console(ENDS + [re.escape(PROMPT)])
    print("\n".join(line for line in text.splitlines() if "BdsDxe" in line))
    assert re.search(REFUSED, text), "the firmware did not refuse the saved image:\n" + text[:3000]
    t.assertEqual(("DATA: REAL" in text, PROMPT in text), (True, False))
    settled()
    t.assertEqual(booted(), SYSTEMS["third"])
    machine.succeed("systemctl is-active tpm-unlock-status")
    t.assertEqual(machine.succeed(STATE).strip(), "checked")
    t.assertEqual([in_firmware(cert) for cert in ("/root/old.pem", "/root/second.pem", f"{PKI}/keys/db/db.pem")], [[], [], ["db"]])
    machine.succeed("rm -r /boot/EFI/saved")

with subtest("a later switch signs with the new key, and generation 1 does not come back"):
    t.assertEqual(nixos_rebuild(SYSTEMS["second"])[0], 0)
    names = on_esp()
    t.assertEqual(generations_on_esp(), {"2", "3", "4"})
    last = [f"EFI/Linux/{n}" for n in names if "generation-4-" in n]
    t.assertEqual((signed_with(f"{PKI}/keys/db/db.pem", last), signed_with("/root/second.pem", last)), (last, []))
    machine.succeed("systemctl start phylactery-status")
    said = json.loads(machine.succeed("jq -c '.unlock | [.secure_boot_keys, .signed_images]' /run/phylactery/status.json"))
    created = machine.succeed(f"date -u -d \"$(openssl x509 -noout -startdate -in {PKI}/keys/db/db.pem | cut -d= -f2)\" +%FT%TZ").strip()
    t.assertEqual(said, [{"state": "enrolled", "created": created}, len(names)])
print("### the re-key: done")
