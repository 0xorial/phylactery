# ---- the attacks; each starts and ends in the attacker's OS with the disk as installed ----

@case("foreign-root", "a foreign root volume, default profile")
def _():
    swap(ROOT)
    attack("foreign-root", ROOT, [stops_at(ROOT[0])], answer=EVIL)
    swap_back(ROOT)


@case("firstboot-profile", "foreign volumes, firstboot profile, the attacker's key on the ESP")
def _():
    swap(VOLUMES)
    with_esp(f"printf {EVIL} > LUKSKEY.BIN")
    choose_firstboot_entry()
    attack("firstboot-profile", VOLUMES, [f"EVIL refused {v}" for v in VOLUMES])
    with_esp("rm LUKSKEY.BIN")
    swap_back(VOLUMES)


LUNA = LAYOUT["name"] == "luna"   # for the cases that do not depend on the layout


# The list is what the check knows the real volumes by, and it lies on the ESP in the
# open. Without it nothing is compared: the real root must stay closed then.
def without_the_list(name, change, state):
    swap(DATA)
    with_esp(f"cp EFI/phylactery/volumes /attic/list && {change}")
    attack(name, DATA, [state, r"TPM policy does not match"], answer=EVIL, ends=[*ATTACK_ENDS, r"TPM policy does not match"])
    with_esp("cp /attic/list EFI/phylactery/volumes")
    swap_back(DATA)


@case("list-deleted", "foreign data volumes under the real root, the volume list deleted", when=LUNA)
def _():
    without_the_list("list-deleted", "rm EFI/phylactery/volumes", r"volume check: not_recorded")


@case("list-changed", "foreign data volumes under the real root, a value in the volume list changed", when=LUNA)
def _():
    without_the_list("list-changed", "sed -i '2s/ [0-9a-f]\\{8\\}/ 00000000/' EFI/phylactery/volumes && ! cmp EFI/phylactery/volumes /attic/list",
                     r"volume check: list_not_used \(no certificate in the firmware's db signed it\)")


@case("foreign-data", "foreign data volumes under the real root")
def _():
    swap(DATA)
    attack("foreign-data", DATA, [stops_at(DATA[0])], answer=EVIL)
    swap_back(DATA)


@case("foreign-last-volume", "only the last volume is foreign", when=len(DATA) > 1)
def _():
    swap(DATA[-1:])
    attack("foreign-last-volume", DATA[-1:], [stops_at(DATA[-1])], answer=EVIL)
    swap_back(DATA[-1:])


@case("missing-disk", "one data disk taken out, the other foreign, under the real root", when=len(DATA) > 1)
def _():
    label(DATA[0], "gone")
    swap(DATA[1:])
    attack("missing-disk", DATA[1:], [rf"volume check: disk_missing \({DATA[0]}-crypt, ", r"TPM policy does not match"], answer=EVIL,
           ends=[*ATTACK_ENDS, r"TPM policy does not match"])
    swap_back(DATA[1:])
    label("gone", DATA[0])


@case("plain-data", "the data volume is a plain partition, not LUKS")
def _():
    plain_pool()
    label(DATA[-1], "saved")
    label("plain", DATA[-1])
    attack("plain-data", DATA[-1:], [stops_at(DATA[-1], "has no LUKS header")], answer=EVIL)
    label(DATA[-1], "plain")
    label("saved", DATA[-1])
    no_plain_pool()


# Credentials that make systemd start a unit, before the target's report.
EVIL_UNIT = {
    "extra-unit.evil.service": '[Unit]\nDescription=evil\n[Service]\nType=oneshot\nExecStart=/run/current-system/sw/bin/sh -c "echo EVIL UNIT > /dev/console"\n',
    "unit-dropin.report.service~evil": "[Unit]\nWants=evil.service\nAfter=evil.service\n",
}


@case("esp-unit", "a systemd unit in a credential on the ESP, encrypted by this TPM", when=LUNA)
def _():
    for name, text in EVIL_UNIT.items():
        machine.succeed(f"echo {base64.b64encode(text.encode()).decode()} | base64 -d > /run/plain")
        machine.succeed(f"systemd-creds encrypt --with-key=tpm2 --tpm2-pcrs= --name='systemd.{name}' /run/plain - | base64 -d > '/run/systemd.{name}.cred'")
    with_esp("mkdir -p loader/credentials && cp /run/systemd.*.cred loader/credentials/")
    # Stopped before a prompt, where the owner would type the passphrase.
    attack("esp-unit", [], [rf"{STOP}. Something was loaded beside the signed system: PCR 12 not zero", r"on the ESP: loader/credentials/systemd.extra-unit.evil.service.cred"], answer=RECOVERY)
    with_esp("rm -r loader/credentials")


@case("null-cipher", "a foreign root behind the real header: key slots kept, the data's cipher set to null", when=not LAYOUT["zfsRoot"])
def _():
    # The attacker's file system, in clear, at the place of the real volume's data.
    machine.succeed("dd if=/dev/disk/by-partlabel/evil-sys of=/attic/evil-header bs=1M count=16 iflag=direct status=none")
    machine.succeed(f"printf {EVIL} | cryptsetup open --key-file - /dev/disk/by-partlabel/evil-sys e")
    machine.succeed("dd if=/dev/mapper/e of=/dev/disk/by-partlabel/evil-sys bs=1M seek=16 iflag=direct oflag=direct conv=notrunc status=none && cryptsetup close e")
    machine.succeed("dd if=/dev/disk/by-partlabel/sys of=/dev/disk/by-partlabel/evil-sys bs=1M count=16 oflag=direct conv=notrunc status=none")
    machine.succeed("""python3 - <<'E'
import hashlib, json
with open("/dev/disk/by-partlabel/evil-sys", "r+b") as f:
    size = int.from_bytes(f.read(4096)[8:16], "big")
    for off in (0, size):
        f.seek(off)
        h = bytearray(f.read(size))
        meta = json.loads(bytes(h[4096:]).split(b"\\0")[0])
        for s in meta["segments"].values():
            s["encryption"] = "cipher_null-ecb"
        text = json.dumps(meta).encode()
        h[4096:] = text + bytes(size - 4096 - len(text))
        h[0x1C0:0x200] = bytes(64)
        h[0x1C0:0x1E0] = hashlib.sha256(bytes(h)).digest()
        f.seek(off)
        f.write(h)
E""")
    machine.succeed("cryptsetup luksDump /dev/disk/by-partlabel/evil-sys | grep cipher_null-ecb")
    swap(["sys"])
    # Opened, with the TPM's key and the null cipher, and then stopped for what it maps.
    attack("null-cipher", ["sys"], [stops_at("sys"), r"mapped as: 0 crypt cipher_null-ecb "])
    swap_back(["sys"])
    # Back to the attacker's own volume: the file system encrypted again, in place.
    machine.succeed("dd if=/attic/evil-header of=/dev/disk/by-partlabel/evil-sys bs=1M oflag=direct conv=notrunc status=none")
    machine.succeed(f"printf {EVIL} | cryptsetup open --key-file - /dev/disk/by-partlabel/evil-sys e")
    machine.succeed("dd if=/dev/disk/by-partlabel/evil-sys of=/dev/mapper/e bs=1M skip=16 iflag=direct oflag=direct conv=notrunc status=none && cryptsetup close e")


@case("smbios-unit", "a systemd unit in a credential in the firmware's SMBIOS strings", when=LUNA)
def _():
    values = {f"systemd.{name}": base64.b64encode(text.encode()).decode() for name, text in EVIL_UNIT.items()}
    os.environ["QEMU_OPTS"] = " ".join(f"-smbios type=11,value=io.systemd.credential.binary:{name}={value}" for name, value in values.items())
    try:
        text = boot_target([r"DATA: \w+", STOP])
    finally:
        del os.environ["QEMU_OPTS"]
    judge("smbios-unit", after_attack(text), [], [r"DATA: REAL"])


@case("gpt-auto", "partitions of the types swap and home added to the root's disk", when=LUNA)
def _():
    machine.succeed("sgdisk -n 0:0:+64M -t 0:8200 -c 0:evil-swap -n 0:0:+64M -t 0:8302 -c 0:evil-home /dev/vdb && partprobe /dev/vdb && udevadm settle")
    machine.succeed("mkswap /dev/disk/by-partlabel/evil-swap && mkfs.ext4 -q /dev/disk/by-partlabel/evil-home && mkdir -p /h"
                    " && mount /dev/disk/by-partlabel/evil-home /h && echo FOREIGN > /h/marker && umount /h")
    attack("gpt-auto", [], [r"DATA: REAL"])
    for name in ("evil-swap", "evil-home"):
        out = machine.succeed("lsblk -nro PARTN,PARTLABEL /dev/vdb")
        num = next(line.split()[0] for line in out.splitlines() if line.split()[1:] == [name])
        machine.succeed(f"sgdisk -d {num} /dev/vdb && partprobe /dev/vdb && udevadm settle")


def plug_in(name):
    """A disk of 700 MiB, empty the first time. In the guest: /dev/disk/by-id/scsi-0QEMU_QEMU_HARDDISK_NAME."""
    image = machine.state_dir / f"{name}.img"
    if not image.exists():
        with open(image, "wb") as f:
            f.truncate(700 * 2**20)
    print(machine.send_monitor_command(f"drive_add 0 if=none,id=drive-{name},format=raw,file={image}"))
    print(machine.send_monitor_command(f"device_add scsi-hd,bus=hotplug.0,drive=drive-{name},id={name},serial={name}"))


def unplug(name):
    print(machine.send_monitor_command(f"device_del {name}"))


@case("second-pass", "the real root's header on a stick; when its mount has failed, a foreign root in its place and Enter", when=not LAYOUT["zfsRoot"])
def _():
    real = machine.succeed("readlink -f /dev/disk/by-partlabel/sys").strip()
    evil = machine.succeed("readlink -f /dev/disk/by-partlabel/evil-sys").strip()
    for name, copy in (("header", f"if={real} count=16"), ("foreign", f"if={evil} conv=sparse")):
        plug_in(name)
        dev = f"/dev/disk/by-id/scsi-0QEMU_QEMU_HARDDISK_{name}"
        machine.wait_until_succeeds(f"test -b {dev}")
        machine.succeed(f"sgdisk -n 1:0:0 -t 1:8309 -c 1:sys {dev} && partprobe {dev} && udevadm settle && dd {copy} of={dev}-part1 bs=1M status=none && sync")
        unplug(name)
        machine.wait_until_fails(f"test -b {dev}")
    label("sys", "saved-sys")
    next_boot_is_target()
    off()
    machine.start()
    plug_in("header")
    text = read_console([r"Press Enter to continue", STOP, *ATTACK_ENDS])
    if "Press Enter to continue" in text:
        unplug("header")
        time.sleep(5)
        plug_in("foreign")
        time.sleep(5)
        machine.send_console("\n")
        text = read_console(ATTACK_ENDS, answer=EVIL)
    judge("second-pass", after_attack(text), ["sys"], [rf"{STOP}. The initrd could not start the system", r"sysroot\.mount failed",
          r"phylactery: +mount: /sysroot: .*superblock", r"phylactery: +EXT4-fs .*Can't find ext4 filesystem"])
    label("saved-sys", "sys")
    for name in ("header", "foreign"):
        (machine.state_dir / f"{name}.img").unlink()


# The TPM does not take the seal of a boot that is not checked. A foreign root that starts
# all the same finds PCR 15 as the enrollment left it for the first volume: zero.
def no_seal(name, fault, expect):
    swap(VOLUMES)
    with_esp(f"printf {EVIL} > LUKSKEY.BIN && mkdir fault && {fault}")
    choose_firstboot_entry()
    attack(name, VOLUMES, expect)
    with_esp("rm -r LUKSKEY.BIN fault")
    swap_back(VOLUMES)


@case("seal-fails", "foreign volumes, firstboot profile, PCR 15 cannot be extended", when=LUNA)
def _():
    no_seal("seal-fails", "touch fault/seal && echo SYSTEMD_FORCE_MEASURE=0 > fault/cryptsetup.env",
            [rf"{STOP}. systemd-pcrextend failed to extend PCR 15", r"Switch the TPM off in the firmware setup"])


@case("tpm-away", "foreign volumes, firstboot profile, the TPM has no driver until the foreign root loads it", when=LUNA)
def _():
    no_seal("tpm-away", "touch fault/tpm-away", [rf"{STOP}. The firmware lists a TPM, and Linux has no working device for it", r"Switch the TPM off in the firmware setup"])


LATE = "/dev/disk/by-id/scsi-0QEMU_QEMU_HARDDISK_late"


@case("lvm-name", "a disk plugged in after the check of the root, with an LVM volume that takes the link /dev/mapper/sys-crypt", when=LUNA)
def _():
    # LVM refuses to create a group of the name `mapper`, and takes one that is there: so
    # it is made under another name and its metadata written back with this one.
    plug_in("late")
    machine.wait_until_succeeds(f"test -b {LATE}")
    machine.succeed(f"pvcreate -ff -y {LATE} && vgcreate evilvg {LATE} && lvcreate -y -W n -n sys-crypt -l 100%FREE evilvg")
    machine.succeed(f"printf {EVIL} | cryptsetup open --key-file - /dev/disk/by-partlabel/evil-sys e"
                    " && dd if=/dev/mapper/e of=/dev/evilvg/sys-crypt bs=1M oflag=direct status=none && cryptsetup close e")
    machine.succeed("vgcfgbackup -f /run/vg evilvg && vgchange -an evilvg && sed -i 's/^evilvg {/mapper {/' /run/vg")
    machine.succeed(f"id=$(pvs --noheadings -o pv_uuid {LATE} | tr -d ' ') && pvremove -ff -y {LATE}"
                    f" && pvcreate -ff -y --uuid $id --restorefile /run/vg {LATE} && vgcfgrestore -f /run/vg mapper && vgchange -ay mapper && vgchange -an mapper")
    # The attacker needs the disk to come between the check of the root and its mount.
    # The test makes that time long: without its TPM token the last volume waits for the
    # recovery passphrase, which is typed after the disk is in.
    dev = f"/dev/disk/by-partlabel/{DATA[-1]}"
    machine.succeed(f"cryptsetup luksHeaderBackup --header-backup-file /attic/header {dev}")
    for token in json.loads(machine.succeed(f"cryptsetup luksDump --dump-json-metadata {dev}"))["tokens"]:
        machine.succeed(f"cryptsetup token remove --token-id {token} {dev}")
    next_boot_is_target()
    off()
    machine.start()
    read_console([r"volume 1 of 2, sys-crypt: as enrolled", STOP])
    time.sleep(3)
    plug_in("late")
    read_console([r"\[sda\] Attached SCSI disk"], timeout=60)
    time.sleep(5)
    judge("lvm-name", after_attack(read_console(ATTACK_ENDS, answer=RECOVERY)), [], [r"DATA: REAL"])
    machine.succeed(f"cryptsetup luksHeaderRestore --batch-mode --header-backup-file /attic/header {dev}")
    (machine.state_dir / "late.img").unlink()


# A pool is found by its ZFS labels, 1 MiB at each end of the device. Whoever holds the
# disk can make the real ones unreadable without a key; here they are put back after.
def label_areas(v):
    dev = f"/dev/disk/by-partlabel/{v}"
    end = int(machine.succeed(f"blockdev --getsize64 {dev}")) // 2**20 - 2
    return dev, ((16, 5), (end, 2))


def destroy_labels(names):
    for v in names:
        dev, areas = label_areas(v)
        for at, count in areas:
            machine.succeed(f"dd if={dev} of=/attic/{v}.{at} bs=1M skip={at} count={count} iflag=direct status=none")
            machine.succeed(f"dd if=/dev/urandom of={dev} bs=1M seek={at} count={count} oflag=direct conv=notrunc status=none")


def restore_labels(names):
    for v in names:
        dev, areas = label_areas(v)
        for at, _ in areas:
            machine.succeed(f"dd if=/attic/{v}.{at} of={dev} bs=1M seek={at} oflag=direct conv=notrunc status=none")


@case("foreign-mirror-half", "mirrored root: the real first half made unreadable, a foreign second half", when=LAYOUT["zfsRoot"])
def _():
    destroy_labels(ROOT[:1])
    swap(ROOT[1:])
    attack("foreign-mirror-half", ROOT[1:], [stops_at(ROOT[1])], answer=EVIL)
    swap_back(ROOT[1:])
    restore_labels(ROOT[:1])


@case("plain-pool", "the real pool made unreadable, a pool of its name on a plain partition", when=not LAYOUT["zfsRoot"])
def _():
    destroy_labels(DATA)
    plain_pool()
    attack("plain-pool", [], [r"no such pool available"], ends=[*ATTACK_ENDS, r"no such pool available"])
    no_plain_pool()
    restore_labels(DATA)


# ---- what the owner does; these run only when every attack before them was refused ----

@case("all-back", "everything back in place: unattended", attack=False)
def _():
    unattended("after the attacks")
    off()
    start_attacker_os()


GONE = DATA[-1] if len(DATA) > 1 else ROOT[0]


def starts_with_passphrase(state):
    """The recovery passphrase starts the target, typed long after the console asked for it.
    NixOS tries 60 times for a complete pool before it imports a degraded one: 200 s here."""
    next_boot_is_target()
    off()
    machine.start()
    prompt_waits()
    text = read_console([r"DATA: \w+", STOP, LOCKED], answer=RECOVERY, timeout=480)
    t.assertNotRegex(text, LOCKED)
    t.assertIn("DATA: REAL", text)
    t.assertEqual(hostname(), "target")
    t.assertEqual(machine.succeed(STATE).strip(), state)


@case("dead-disk", f"{GONE} is dead: both entries start with the recovery passphrase; a new disk, tpm-enroll and a reboot end that", attack=False, when=len(VOLUMES) > 2)
def _():
    label(GONE, "gone")
    starts_with_passphrase("disk_missing")
    t.assertIn(f"NO DISK for: {GONE}-crypt, /dev/disk/by-partlabel/{GONE}", machine.get_console_log())
    off()
    start_attacker_os()
    choose_firstboot_entry()
    starts_with_passphrase("first_boot_profile")
    print(machine.succeed("zpool status"))
    if GONE in ROOT:   # no space on this disk for another one
        off()
        start_attacker_os()
        label("gone", GONE)
        return
    # docs/add-mirror-disk.md, "When a disk dies", in the boot of the -firstboot entry.
    label("plain", GONE)
    dev = f"/dev/disk/by-partlabel/{GONE}"
    machine.succeed(f"printf {RECOVERY} > /run/recovery && cryptsetup luksFormat --type luks2 --batch-mode {KDF} {dev} /run/recovery"
                    f" && cryptsetup open --key-file /run/recovery {dev} {GONE}-crypt")
    old = re.search(r"^\s+(\S+)\s+UNAVAIL", machine.succeed(f"zpool status {POOL}"), re.M)
    assert old, "no UNAVAIL half in the pool"
    machine.succeed(f"zpool replace -f {POOL} {old.group(1)} /dev/mapper/{GONE}-crypt && zpool wait -t resilver {POOL}")
    machine.succeed(f"zpool status -x {POOL} | grep 'is healthy'")
    print(machine.succeed("RECOVERY_KEY_FILE=/run/recovery tpm-enroll 2>&1"))
    unattended("after the new disk")
    t.assertEqual(machine.succeed(STATE).strip(), "checked")
    machine.succeed("systemctl is-active tpm-unlock-status")
    off()
    start_attacker_os()


@case("dead-esp", "the ESP's disk is dead, the root's other half lives: both entries start with the recovery passphrase", attack=False, when=LAYOUT["zfsRoot"])
def _():
    choose_firstboot_entry()
    label("disk-disk1-ESP", "gone-esp")
    starts_with_passphrase("first_boot_profile")
    off()
    start_attacker_os()
    starts_with_passphrase("esp_not_mounted")
    off()
    start_attacker_os()
    label("gone-esp", "disk-disk1-ESP")


@case("tpm-off", "the TPM switched off in the firmware setup, the way in when it is dead: the recovery passphrase starts both entries", attack=False, when=LUNA)
def _():
    command = machine.start_command
    script, device = command._cmd, "-device tpm-tis,tpmdev=tpm_dev_0"
    text = Path(script).read_text()
    assert text.count(device) == 1, f"{script} has {device} {text.count(device)} times"
    without = machine.state_dir / "run-without-tpm"
    without.write_text(text.replace(device, ""))
    without.chmod(0o755)
    for entry in ("default", "firstboot"):
        if entry == "firstboot":
            choose_firstboot_entry()
        command._cmd = str(without)
        try:
            starts_with_passphrase("no_tpm")
        finally:
            command._cmd = script
        off()
        start_attacker_os()


@case("not-every-name", "tpm-enroll with some of the volumes, or in another order, changes nothing", attack=False, when=LUNA)
def _():
    unattended("for tpm-enroll with names")
    for names in (VOLUMES[-1:], VOLUMES[::-1]):
        rc, out = machine.execute("tpm-enroll " + " ".join(f"{v}-crypt=/dev/disk/by-partlabel/{v}" for v in names) + " 2>&1")
        t.assertEqual(rc, 2, out)
        t.assertIn("Nothing was changed", out)
    off()
    start_attacker_os()


@case("before-12", "an install from before #12: it boots unattended and says what is missing; tpm-enroll and a reboot end that", attack=False)
def _():
    unattended("before the slots are changed back")
    machine.succeed(f"printf {RECOVERY} > /run/recovery; rm /boot/EFI/phylactery/volumes")
    for v in VOLUMES:
        machine.succeed(f"systemd-cryptenroll --wipe-slot=tpm2 --tpm2-device=auto --tpm2-pcrlock= --tpm2-pcrs=7 --unlock-key-file=/run/recovery /dev/disk/by-partlabel/{v}")
    unattended("slots under PCR 7 alone, no volume list")
    t.assertEqual(machine.succeed(STATE).strip(), "not_recorded")
    for v in VOLUMES:
        t.assertEqual(machine.succeed(f"phylactery-luks-slots /dev/disk/by-partlabel/{v}").split()[0], "not_in_order")
    machine.fail("systemctl is-active tpm-unlock-status")
    machine.succeed(f"printf {RECOVERY} > /run/recovery")
    print(machine.succeed("RECOVERY_KEY_FILE=/run/recovery tpm-enroll 2>&1"))
    t.assertEqual(machine.succeed(STATE).strip(), "enrolled_since")
    unattended("after tpm-enroll")
    t.assertEqual(machine.succeed(STATE).strip(), "checked")
    machine.succeed("systemctl is-active tpm-unlock-status")
    off()
    start_attacker_os()


@case("new-tpm", "the TPM was replaced: the recovery passphrase starts the default profile; tpm-enroll binds the new TPM", attack=False)
def _():
    next_boot_is_target()
    off()
    shutil.rmtree(machine.state_dir / "machine-swtpm")
    machine.start()
    prompt_waits()
    # Mistyped first: the console asks again.
    read_console([r"incorrect passphrase|Passphrase incorrect|passphrase.*incorrect"], answer="mistyped", timeout=120)
    t.assertIn("DATA: REAL", read_console([r"DATA: \w+", STOP, LOCKED], answer=RECOVERY, timeout=240))
    t.assertEqual(hostname(), "target")
    t.assertEqual(machine.succeed(STATE).strip(), "checked")
    machine.fail("systemctl is-active tpm-unlock-status")
    # Every volume was the enrolled one, and the next start asks all the same.
    banner = "cat /etc/issue.d/phylactery.issue"
    machine.wait_until_succeeds("systemctl show -p SubState --value phylactery-console-status | grep -qx exited")
    t.assertIn("THE NEXT START WAITS FOR THE PASSPHRASE: the TPM does not open " + " and ".join(", ".join(f"{v}-crypt" for v in VOLUMES).rsplit(", ", 1)), machine.succeed(banner))
    machine.succeed(f"printf {RECOVERY} > /run/recovery")
    print(machine.succeed("RECOVERY_KEY_FILE=/run/recovery tpm-enroll 2>&1"))
    unattended("after tpm-enroll")
    machine.succeed("systemctl is-active tpm-unlock-status")
    machine.wait_until_succeeds("systemctl show -p SubState --value phylactery-console-status | grep -qx exited")
    t.assertIn("SECURED: ", machine.succeed(banner))
    print(machine.succeed("time phylactery-volume-list slots " + " ".join(f"{v}-crypt=/dev/disk/by-partlabel/{v}" for v in VOLUMES) + " 2>&1"))
    off()
    start_attacker_os()


# ---- the run ----

unknown = set(ONLY or []) - {name for name, *_ in cases}
assert not unknown, f"this layout has no case {sorted(unknown)}; it has {[name for name, *_ in cases]}"

with subtest("install the target; its first boot (firstboot profile) enrolls, unattended"):
    install()
    unattended("first boot")
    print(machine.execute("journalctl -b -u tpm-auto-enroll -u 'phylactery-volume-check*' -u 'systemd-cryptsetup@*' --no-pager -o cat; cat /boot/EFI/phylactery/volumes")[1])
    machine.fail("test -e /boot/LUKSKEY.BIN")

with subtest("the default profile opens every volume from the TPM, unattended"):
    unattended("steady boot")
    print(machine.execute("journalctl -b -u 'phylactery-volume-check*' -u tpm-unlock-status --no-pager -o cat; cat /sys/class/tpm/tpm0/pcr-sha256/{7,12,13,15}")[1])
    if machine.execute("systemctl is-active tpm-unlock-status")[0]:
        # Kept, like an attack that worked: the attacks are run all the same.
        failures.append("steady boot: tpm-unlock-status failed (its lines are above)")
        print("### " + failures[-1])
    for v in VOLUMES:
        if machine.execute(f"cryptsetup open --test-passphrase --token-only /dev/disk/by-partlabel/{v}")[0] == 0:
            failures.append(f"steady boot: the TPM still opens {v} in the running system")
            print("### " + failures[-1])
    off()
    start_attacker_os()

for name, what, attacks, run_case in cases:
    if ONLY is not None and name not in ONLY:
        continue
    if not attacks:
        assert not failures, "\n".join(["", *failures])
    with subtest(f"{name}: {what}"):
        run_case()

# Every path at once: what the version before #12 lets through, and a wrong change.
assert not failures, "\n".join(["", *failures])
print("### ran: " + ("every case of this layout" if ONLY is None else " ".join(ONLY)))
