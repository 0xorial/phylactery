# Automated Secure Boot tests for terra/luna.
#
# The default nixosTest firmware does not enforce Secure Boot, which is why the
# integration test disables lanzaboote. These checks fill that gap by reusing
# lanzaboote's own (pinned) test harness:
#
#   common/lanzaboote.nix  -> builds a systemd-repart disk image, signs the UKIs
#                             with a fixture PKI, and drops PK/KEK/db .auth files
#                             under /loader/keys/auto so systemd-boot auto-enrolls
#                             them into OVMF on first boot — flipping the firmware
#                             from Setup Mode into enforcing User Mode.
#   image-helper.nix       -> overlays the built image and boots it (allow_reboot,
#                             so the auto-enrollment reboot is permitted).
#
# virtualisation.useSecureBoot + OVMFFull (set by the harness) provide the
# SB-enforcing firmware. We layer an emulated TPM on top to assert the repo's
# real security property: a LUKS key bound to PCR7 is released only when the
# Secure Boot measurement is intact.
{ pkgs, lanzaboote }:

let
  lzDir = "${lanzaboote}/nix/tests/lanzaboote";
  common = "${lzDir}/common/lanzaboote.nix";
  imageHelper = nodes: import "${lzDir}/common/image-helper.nix" { inherit (nodes) machine; };
  baseNode = { imports = [ lanzaboote.nixosModules.lanzaboote common ]; };
in
{
  # Positive: signed boot chain comes up under enforcing Secure Boot, and a LUKS
  # key bound to PCR7 auto-unlocks (no passphrase) while the SB state is intact.
  secureboot = pkgs.testers.runNixOSTest {
    name = "terra-luna-secureboot";
    globalTimeout = 20 * 60;

    nodes.machine = { pkgs, ... }: {
      imports = [ baseNode ];

      # Mirror terra/luna's boot stack: systemd in initrd with TPM2 support.
      boot.initrd.systemd.tpm2.enable = true;
      security.tpm2.enable = true;

      # Emulated TPM 2.0 so PCR7 (Secure Boot state) is actually measured.
      virtualisation.tpm.enable = true;
      # Headroom for the loopback LUKS image (lives on the tmpfs root).
      virtualisation.memorySize = 2048;

      environment.systemPackages = with pkgs; [ cryptsetup tpm2-tools sbctl ];
    };

    testScript = { nodes, ... }: (imageHelper nodes) + ''
      machine.start()

      with subtest("Secure Boot is enforcing (firmware in User Mode)"):
          status = machine.succeed("bootctl status")
          print(status)
          t.assertIn("Secure Boot: enabled (user)", status)

      with subtest("PCR7 is measured and non-empty"):
          # PCR7 reflects SB state/keys; it's what we bind the LUKS key to.
          machine.succeed("tpm2_pcrread sha256:7")

      with subtest("A LUKS key bound to PCR7 is released by the TPM"):
          # The Secure Boot half of modules/tpm-unlock.nix's policy: a TPM2 token bound to PCR7
          # using the existing passphrase, then prove the TPM releases the key
          # with no passphrase because the Secure Boot measurement matches.
          machine.succeed("truncate -s 48M /luks.img")
          dev = machine.succeed("losetup -f --show /luks.img").strip()
          machine.succeed("printf firstboot > /run/luks.key")
          machine.succeed(f"cryptsetup luksFormat --type luks2 --batch-mode --pbkdf pbkdf2 --pbkdf-force-iterations 1000 {dev} /run/luks.key")
          machine.succeed(
              f"systemd-cryptenroll --unlock-key-file=/run/luks.key "
              f"--tpm2-device=auto --tpm2-pcrlock= --tpm2-pcrs=7 {dev}"
          )
          # '-' = no key file: the TPM must hand over the key on its own.
          machine.succeed(f"systemd-cryptsetup attach sbtest {dev} - tpm2-device=auto")
          machine.succeed("test -e /dev/mapper/sbtest")
          machine.succeed("systemd-cryptsetup detach sbtest")
    '';
  };

  # Negative: tampering with the signed kernel on the ESP must be rejected by the
  # firmware. Lifted from lanzaboote's hash-mismatch-kernel-sb test.
  secureboot-tamper = pkgs.testers.runNixOSTest {
    name = "terra-luna-secureboot-tamper";
    globalTimeout = 20 * 60;

    nodes.machine = { imports = [ baseNode ]; };

    testScript = { nodes, ... }: (imageHelper nodes) + ''
      kernelGlob = "/boot/EFI/nixos/kernel-*.efi"

      machine.start()
      # Corrupt the signed kernel image, then force a cold boot.
      machine.succeed(f"echo some_garbage_to_change_the_hash | tee -a {kernelGlob} > /dev/null")
      machine.succeed("sync")
      machine.crash()

      machine.start()
      # lanzaboote's stub refuses to hand off to a kernel whose hash no longer
      # matches the signed UKI — the boot must fail loudly instead of running it.
      machine.wait_for_console_text("hash does not match")
    '';
  };

  # End-to-end of the repo's actual first-boot enrollment state machine
  # (modules/tpm-unlock.nix) under enforcing Secure Boot, on two volumes with the
  # installer's slot layout (slot 0 first-boot key, slot 1 recovery passphrase).
  # Wrong changes it catches (#13): the first-boot key's slot or its bytes left
  # behind; a slot removed from a volume that has no recovery slot; a run that was
  # interrupted between two steps not being finished by the next one; the first-boot slots
  # removed before the boot default is switched; the key file wiped while a slot is left
  # that the tool cannot tell; the passphrase of an install from before #13 removed as if
  # it were a first-boot key, or taken for replaced while one volume still opens with it, or
  # because the one that lies on the ESP was typed as the new one.
  # (#12): a TPM slot
  # that opens out of its place; tpm-enroll changing something with a wrong passphrase,
  # or leaving a slot bound to PCR 7 alone, or binding on a machine that has not shown
  # that it measures; the firstboot entry stopping on a dead TPM. The rest of the
  # initrd's half is in volume-swap.nix.
  secureboot-enroll = pkgs.testers.runNixOSTest {
    name = "terra-luna-secureboot-enroll";
    globalTimeout = 20 * 60;

    nodes.machine = { pkgs, ... }: {
      imports = [ baseNode ../modules/tpm-unlock.nix ];
      virtualisation.tpm.enable = true;
      virtualisation.memorySize = 2048;
      environment.systemPackages = [ pkgs.cryptsetup pkgs.dosfstools pkgs.openssl ];
      environment.etc."db.key".source = "${lanzaboote}/nix/tests/fixtures/uefi-keys/keys/db/db.key";
      tpm-unlock.signKeyFile = "/etc/db.key";
    };

    testScript = { nodes, ... }: (imageHelper nodes) + ''
      import json
      import re

      KDF = "--pbkdf pbkdf2 --pbkdf-force-iterations 1000"
      machine.start()
      t.assertIn("Secure Boot: enabled (user)", machine.succeed("bootctl status"))

      # A FAT volume of its own stands in for the ESP: the raw device is searched below.
      machine.succeed("mkdir -p /esp && truncate -s 8M /esp.img && mkfs.vfat /esp.img")
      esp = machine.succeed("losetup -f --show /esp.img").strip()
      machine.succeed(f"mount {esp} /esp")
      machine.succeed("head -c 32 /dev/urandom > /run/key; printf recovery-pass > /run/recovery; printf other-pass > /run/other")
      machine.succeed("od -An -tx1 -N16 /dev/urandom | tr -d ' \\n' > /run/before-13")   # as installers from before #13 made it
      RECORD = "/etc/phylactery/recovery-passphrase-never-on-esp"
      KEY = "/esp/LUKSKEY.BIN"

      def volume(name, recovery=True, key="/run/key"):
          """A volume as the installer leaves it; returns its loop device."""
          machine.succeed(f"truncate -s 48M /{name}.img")
          dev = machine.succeed(f"losetup -f --show /{name}.img").strip()
          machine.succeed(f"cryptsetup luksFormat --type luks2 --batch-mode {KDF} {dev} {key}")
          if recovery:
              machine.succeed(f"cryptsetup luksAddKey --batch-mode {KDF} --key-file {key} {dev} /run/recovery")
          return dev

      def opens(dev, keyfile):
          """True/False for cryptsetup's "opened" / "no key available"; anything else fails the test."""
          rc, out = machine.execute(f"cryptsetup open --test-passphrase --key-file {keyfile} {dev} 2>&1")
          t.assertIn(rc, (0, 2), out)
          return rc == 0

      def slots(dev):
          return machine.succeed(f"phylactery-luks-slots {dev}").strip()

      def bind(a, b, only):
          """The volume list, and a TPM slot on those of the two that `only` names."""
          for row in machine.succeed(f"ESP=/esp SIGN_KEY=/etc/db.key phylactery-volume-list write --key-file /run/key a={a} b={b}").splitlines():
              name, dev, pcrs = row.split()
              if name in only:
                  machine.succeed(f"systemd-cryptenroll --tpm2-device=auto --tpm2-pcrlock= --tpm2-pcrs={pcrs} --unlock-key-file=/run/key {dev}")

      def bind_before_12(dev, key="/run/key"):
          machine.succeed(f"systemd-cryptenroll --tpm2-device=auto --tpm2-pcrlock= --tpm2-pcrs=7 --unlock-key-file={key} {dev}")

      def tpm_enroll(args, key="/run/recovery"):
          return f"ESP=/esp RECOVERY_KEY_FILE={key} tpm-enroll {args} 2>&1"

      def stage_key(key="/run/key"):
          machine.succeed(f"install -m600 {key} {KEY} && sync -f /esp")

      def slot_of(dev, keyfile):
          out = machine.succeed(f"cryptsetup open --test-passphrase -v --key-file {keyfile} {dev} 2>&1")
          slot = re.search(r"Key slot (\d+) unlocked", out)
          assert slot is not None, f"{keyfile} opened {dev}, and cryptsetup named no slot: {out}"
          return slot[1]

      def change_passphrase(dev, old, new):
          machine.succeed(f"cryptsetup luksChangeKey --batch-mode {KDF} --key-file {old} {dev} {new}")

      def replaced(pair, old, new):
          return f"ESP=/esp OLD_KEY_FILE={old} NEW_KEY_FILE={new} phylactery-passphrase-replaced {pair} 2>&1"

      def enroll(a, b):
          return f"KEY_FILE={KEY} tpm-auto-enroll a={a} b={b} 2>&1"

      def assert_retired(a, b):
          for dev in (a, b):
              t.assertEqual(slots(dev).split()[0], "recovery_and_tpm")
              t.assertFalse(opens(dev, "/run/key"), f"the first-boot key still opens {dev}")
              t.assertTrue(opens(dev, "/run/recovery"), f"the recovery passphrase does not open {dev}")
          machine.fail(f"test -e {KEY}")

      def key_on_raw_esp(key="/run/key"):
          machine.succeed("sync; echo 3 > /proc/sys/vm/drop_caches")
          hexkey = machine.succeed(f"od -An -tx1 -v {key} | tr -d ' \\n'")
          return hexkey in machine.succeed(f"od -An -tx1 -v {esp} | tr -d ' \\n'")

      with subtest("nothing is bound before one boot has checked and measured, or without the ESP"):
          a, b = volume("a"), volume("b")
          untouched = slots(a), slots(b)
          stage_key()
          t.assertIn("Reboot into the present system first", machine.fail(enroll(a, b)))
          # This VM opens no volume at boot. What the initrd and systemd leave behind:
          machine.succeed("mkdir -p /run/phylactery && printf 'state=checked\\nreason=\\n' > /run/phylactery/volume-check")
          t.assertIn("without measuring one into PCR 15", machine.fail(enroll(a, b)))
          record = json.dumps({"pcr": 15, "digests": [{"hashAlg": "sha256", "digest": "0" * 64}],
                               "content_type": "systemd", "content": {"string": "cryptsetup:other:0", "eventType": "volume-key"}})
          machine.succeed(f"mkdir -p /run/log/systemd && printf '\\036%s\\n' '{record}' >> /run/log/systemd/tpm2-measure.log")
          machine.succeed("mkdir -p /run/no-esp")
          t.assertIn("the ESP is not mounted at /run/no-esp", machine.fail(f"ESP=/run/no-esp {enroll(a, b)}"))
          t.assertEqual(untouched, (slots(a), slots(b)))
          machine.succeed("test ! -e /run/no-esp/EFI")

      with subtest("binds both volumes, removes the first-boot key's slots, wipes the file"):
          t.assertEqual(slots(a), "no_tpm - 0,1")
          t.assertTrue(opens(a, "/run/key") and opens(b, "/run/key"))
          t.assertTrue(key_on_raw_esp(), "the search of the raw ESP does not find a key that is there")
          out = machine.succeed(enroll(a, b))
          print(out)
          t.assertIn(f"{KEY} overwritten and deleted, /esp trimmed.", out)
          assert_retired(a, b)
          t.assertFalse(key_on_raw_esp(), "the deleted key can be read back from the raw ESP")
          # '-' = no key file: the TPM must hand over the key on its own. PCR 15 is zero in
          # this VM, which opens no volume at boot: the place of the first one, not of b.
          t.assertEqual(machine.succeed("cat /sys/class/tpm/tpm0/pcr-sha256/15").strip(), "0" * 64)
          machine.succeed(f"systemd-cryptsetup attach enrolled {a} - tpm2-device=auto,headless=1")
          machine.succeed("systemd-cryptsetup detach enrolled")
          machine.fail(f"systemd-cryptsetup attach out-of-place {b} - tpm2-device=auto,headless=1")

      with subtest("a second run finds nothing to do"):
          t.assertEqual(machine.succeed(enroll(a, b)).strip(), "")
          assert_retired(a, b)

      with subtest("no recovery slot: nothing is bound or removed, and the message names the way out"):
          k, c = volume("k"), volume("c", recovery=False)
          stage_key()
          rc, out = machine.execute(enroll(k, c))
          print(out)
          t.assertEqual(rc, 1)
          t.assertIn("there is no recovery slot", out.strip().splitlines()[-1])
          t.assertEqual((slots(k), slots(c)), ("no_tpm - 0,1", "no_tpm - 0"))
          t.assertTrue(opens(c, "/run/key"))
          machine.succeed(f"cmp /run/key {KEY}")
          # As the message says; then the run finishes.
          machine.succeed(f"cryptsetup luksAddKey --batch-mode {KDF} --key-file {KEY} {c} /run/recovery")
          machine.succeed(enroll(k, c))
          assert_retired(k, c)

      with subtest("no recovery slot on a volume that is already bound: no slot is removed anywhere"):
          d, e = volume("d"), volume("e", recovery=False)
          stage_key()
          bind(d, e, only="ab")
          t.assertEqual(slots(e), "recovery_and_tpm 1 0")   # by number alone it looks finished
          rc, out = machine.execute(enroll(d, e))
          print(out)
          t.assertEqual(rc, 1)
          t.assertIn("no recovery slot", out)
          t.assertEqual(slots(d), "extra_slot 2 0,1")
          t.assertTrue(opens(d, "/run/key") and opens(e, "/run/key"))
          machine.succeed(f"cmp /run/key {KEY}")

      with subtest("another run holds the lock, or a header cannot be read: nothing is changed anywhere"):
          o = volume("o")
          machine.succeed("truncate -s 48M /blank.img")
          blank = machine.succeed("losetup -f --show /blank.img").strip()
          stage_key()
          t.assertIn("this run did nothing", machine.fail(f"flock /run/lock/tpm-auto-enroll.lock sh -c '{enroll(o, o)}'"))
          out = machine.fail(enroll(o, blank))
          print(out)
          t.assertIn(f"FAILED, no key slot was changed: b: the LUKS header of {blank} was not read", out)
          t.assertEqual(slots(o), "no_tpm - 0,1")
          machine.succeed(f"cmp /run/key {KEY}")

      with subtest("the boot default is not switched: the first-boot key and its slots stay"):
          p, q = volume("p"), volume("q")
          machine.succeed("bootctl set-default nixos-generation-1-specialisation-firstboot.efi")
          rc, out = machine.execute(f"unshare -m sh -c 'mount -o remount,bind,ro /sys/firmware/efi/efivars && {enroll(p, q)}'")
          print(out)
          t.assertEqual(rc, 1)
          t.assertIn("so the next boot is still unattended", out.strip().splitlines()[-1])
          t.assertEqual((slots(p), slots(q)), ("extra_slot 2 0,1", "extra_slot 2 0,1"))
          t.assertTrue(opens(p, "/run/key") and opens(q, "/run/key"))
          machine.succeed(f"cmp /run/key {KEY}")
          machine.succeed(enroll(p, q))
          assert_retired(p, q)
          machine.fail("ls /sys/firmware/efi/efivars/LoaderEntryDefault-*")

      def cut_list(a, b):
          bind(a, b, only="")

      def cut_bind(a, b):
          bind(a, b, only="a")

      def cut_update(a, b):
          """Updated between boot 2's binding and the removal of the first-boot key."""
          machine.succeed("rm /esp/EFI/phylactery/volumes")
          bind_before_12(a)
          bind_before_12(b)

      def cut_remove(a, b):
          bind(a, b, only="ab")
          machine.succeed(f"cryptsetup luksRemoveKey --batch-mode {a} /run/key")

      def cut_wipe(a, b):
          cut_remove(a, b)
          machine.succeed(f"cryptsetup luksRemoveKey --batch-mode {b} /run/key")

      def cut_overwritten(a, b):
          cut_wipe(a, b)
          machine.succeed(f"dd if=/dev/zero of={KEY} bs=32 count=1 conv=notrunc,fsync status=none")

      def cut_emptied(a, b):
          cut_wipe(a, b)
          machine.succeed(f"truncate -s 0 {KEY}")

      for n, (what, cut) in enumerate([
          ("the volume list written, nothing bound", cut_list),
          ("one volume bound, the other not", cut_bind),
          ("both bound by the version before #12", cut_update),
          ("both bound, the slot removed from one", cut_remove),
          ("both slots removed, the file still there", cut_wipe),
          ("the file overwritten, not deleted", cut_overwritten),
          ("the file emptied, not deleted", cut_emptied),
      ]):
          with subtest(f"interrupted run, {what}: the next run finishes"):
              f, g = volume(f"f{n}"), volume(f"g{n}")
              stage_key()
              cut(f, g)
              t.assertTrue(opens(f, "/run/recovery") and opens(g, "/run/recovery"))
              print(machine.succeed(enroll(f, g)))
              assert_retired(f, g)

      with subtest("the key opens nothing and a slot too many is there: the file is kept, the message names the way out"):
          r, s = volume("r"), volume("s")
          stage_key()
          cut_wipe(r, s)
          # power lost inside cryptsetup luksRemoveKey: the slot is in the header, its key is gone
          machine.succeed(f"cryptsetup luksAddKey --batch-mode {KDF} --key-file /run/recovery {r} /run/other")
          rc, out = machine.execute(enroll(r, s))
          print(out)
          t.assertEqual(rc, 1)
          t.assertIn(f"cryptsetup luksKillSlot {r} SLOT", out.strip().splitlines()[-1])
          machine.succeed(f"cmp /run/key {KEY}")
          machine.succeed(f"cryptsetup luksKillSlot --batch-mode --key-file /run/recovery {r} {slot_of(r, '/run/other')}")
          machine.succeed(enroll(r, s))
          assert_retired(r, s)

      with subtest("docs/key-slots.md, install made before #13, enrolled: luksChangeKey, and the check names the volume left out"):
          h, n = (volume(name, recovery=False, key="/run/before-13") for name in ("h", "n"))   # one secret for both; the old tool bound the TPM and deleted the file
          for dev in (h, n):
              bind_before_12(dev, "/run/before-13")
              t.assertEqual(slots(dev), "not_in_order 1 0")
          stage_key("/run/before-13")
          machine.succeed(f"rm {KEY} && sync -f /esp")
          t.assertTrue(key_on_raw_esp("/run/before-13"))
          # nothing replaced yet, the answers swapped: no volume opens with "the old one", all with "the new one"
          t.assertIn(f"The passphrase given as the new one is on the raw ESP ({esp})", machine.fail(replaced(f"h={h} n={n}", "/run/recovery", "/run/before-13")))
          machine.fail(f"test -e {RECORD}")
          change_passphrase(h, "/run/before-13", "/run/recovery")
          rc, out = machine.execute(replaced(f"h={h} n={n}", "/run/before-13", "/run/recovery"))
          print(out)
          t.assertEqual(rc, 1)
          t.assertIn("STILL OPENS WITH THE OLD PASSPHRASE: n;", out)
          t.assertIn("DOES NOT OPEN WITH THE NEW PASSPHRASE: n ", out)
          t.assertNotIn("PASSPHRASE: h", out)
          # the old one mistyped: n is still named
          t.assertIn("DOES NOT OPEN WITH THE NEW PASSPHRASE: n ", machine.fail(replaced(f"h={h} n={n}", "/run/other", "/run/recovery")))
          t.assertIn(f"NOT CHECKED: n ({blank})", machine.fail(replaced(f"h={h} n={blank}", "/run/before-13", "/run/recovery")))
          machine.fail(f"test -e {RECORD}")
          change_passphrase(n, "/run/before-13", "/run/recovery")
          print(machine.succeed(replaced(f"h={h} n={n}", "/run/before-13", "/run/recovery")))
          t.assertIn("phylactery-passphrase-replaced", machine.succeed(f"cat {RECORD}"))
          t.assertEqual(slots(h).split()[0], "not_in_order")
          t.assertFalse(opens(h, "/run/before-13"))
          t.assertTrue(opens(h, "/run/recovery"))
          machine.succeed(f"systemd-cryptsetup attach migrated {h} - tpm2-device=auto,headless=1")
          machine.succeed("systemd-cryptsetup detach migrated")

      with subtest("docs/key-slots.md, install made before #13, not enrolled: its key file is the passphrase on paper, nothing is removed"):
          u, v = (volume(name, recovery=False, key="/run/before-13") for name in ("u", "v"))
          # a slot nobody has the key of, as an interrupted systemd-cryptenroll leaves it
          machine.succeed("head -c 32 /dev/urandom > /run/nobodys")
          machine.succeed(f"cryptsetup luksAddKey --batch-mode {KDF} --key-file /run/before-13 {u} /run/nobodys")
          stage_key("/run/before-13")
          rc, out = machine.execute(enroll(u, v))
          print(out)
          t.assertEqual(rc, 1)
          t.assertIn("is the recovery passphrase itself, left there by an install from before #13, and opens a b: run tpm-enroll with it, then replace it", out.strip().splitlines()[-1])
          t.assertEqual((slots(u), slots(v)), ("no_tpm - 0,1", "no_tpm - 0"))
          machine.succeed(tpm_enroll(f"a={u} b={v}", "/run/before-13"))
          bound = slots(u), slots(v)
          t.assertIn("and opens a b: replace it on every volume", machine.fail(enroll(u, v)))
          t.assertEqual(bound, (slots(u), slots(v)))
          machine.succeed(f"cmp /run/before-13 {KEY}")
          for dev in (u, v):
              change_passphrase(dev, "/run/before-13", "/run/recovery")
          t.assertIn(f"cryptsetup luksKillSlot {u} SLOT", machine.fail(enroll(u, v)))
          machine.succeed(f"cryptsetup luksKillSlot --batch-mode --key-file /run/recovery {u} {slot_of(u, '/run/nobodys')}")
          machine.succeed(enroll(u, v))
          assert_retired(u, v)
          machine.succeed(replaced(f"a={u} b={v}", "/run/before-13", "/run/recovery"))

      with subtest("the TPM slot killed, its token still in the header: tpm-enroll binds that volume again"):
          tpm = slots(v).split()[1]
          machine.succeed(f"cryptsetup luksKillSlot --batch-mode --key-file /run/recovery {v} {tpm}")
          machine.succeed(f"cryptsetup luksDump {v} | grep -q systemd-tpm2")
          t.assertEqual(slots(v).split()[0], "no_tpm")
          machine.succeed(tpm_enroll(f"a={u} b={v}"))
          t.assertEqual(slots(v).split()[0], "recovery_and_tpm")

      with subtest("docs/key-slots.md, install made before #12: tpm-enroll binds the volumes to their places"):
          i = volume("i")
          machine.succeed(f"cryptsetup luksRemoveKey --batch-mode {i} /run/key")
          bind_before_12(i, "/run/recovery")
          pair = f"h={h} i={i}"
          # tpm-auto-enroll has no key for them: it says so and does not fail
          t.assertIn("run tpm-enroll with the recovery passphrase", machine.succeed(f"KEY_FILE={KEY} tpm-auto-enroll {pair} 2>&1"))
          before = [machine.succeed(f"cryptsetup luksDump --dump-json-metadata {dev}") for dev in (h, i)]
          machine.succeed(f"cryptsetup luksAddKey --batch-mode {KDF} --key-file /run/recovery {h} /run/other")
          machine.succeed(f"cryptsetup luksRemoveKey --batch-mode {h} /run/other")
          rc, out = machine.execute(tpm_enroll(pair, "/run/other"))
          t.assertEqual(rc, 1)
          t.assertIn("nothing was changed", out)
          t.assertEqual(before, [machine.succeed(f"cryptsetup luksDump --dump-json-metadata {dev}") for dev in (h, i)])
          print(machine.succeed(tpm_enroll(pair)))
          for dev in (h, i):
              t.assertEqual(slots(dev).split()[0], "recovery_and_tpm")
              t.assertTrue(opens(dev, "/run/recovery"))
          t.assertIn("fits the volume list already", machine.succeed(tpm_enroll(pair)))
          # the other order: every slot is at the wrong place
          t.assertEqual(machine.succeed(f"ESP=/esp phylactery-volume-list slots {pair}"), "h fits\ni fits\n")
          machine.succeed(tpm_enroll(f"i={i} h={h}"))
          t.assertEqual(machine.succeed(f"ESP=/esp phylactery-volume-list slots i={i} h={h}"), "i fits\nh fits\n")

      with subtest("docs/add-mirror-disk.md: tpm-enroll with one volume more, at the end, changes no slot of the others"):
          m = volume("m")
          machine.succeed(f"cryptsetup luksRemoveKey --batch-mode {m} /run/key")
          before = [machine.succeed(f"cryptsetup luksDump --dump-json-metadata {dev}") for dev in (i, h)]
          print(machine.succeed(tpm_enroll(f"i={i} h={h} m={m}")))
          t.assertEqual(before, [machine.succeed(f"cryptsetup luksDump --dump-json-metadata {dev}") for dev in (i, h)])
          t.assertEqual(machine.succeed(f"ESP=/esp phylactery-volume-list slots i={i} h={h} m={m}"), "i fits\nh fits\nm fits\n")

      with subtest("a volume list that was changed, or signed with another key, is refused"):
          machine.succeed(tpm_enroll(f"i={i} h={h}"))   # a disk less
          names = "/esp/EFI/phylactery/volumes i h"
          machine.succeed(f"phylactery-volume-check verify {names}")
          machine.succeed("cp /esp/EFI/phylactery/volumes /run/list")
          machine.fail("phylactery-volume-check verify /esp/EFI/phylactery/volumes h i")
          machine.succeed("sed '2s/ ./ x/' /run/list > /run/changed")
          t.assertIn("no certificate in the firmware's db signed it", machine.fail("phylactery-volume-check verify /run/changed i h"))
          machine.succeed("openssl genrsa -out /run/theirs 2048 && grep -v '^signature' /run/list > /run/body"
                          " && { cat /run/body; echo signature $(openssl dgst -sha256 -sign /run/theirs /run/body | base64 -w0); } > /run/changed")
          t.assertIn("no certificate in the firmware's db signed it", machine.fail("phylactery-volume-check verify /run/changed i h"))
          machine.succeed("grep -v '^signature' /run/list > /run/changed")
          t.assertIn("no signature line", machine.fail("phylactery-volume-check verify /run/changed i h"))

      with subtest("a third slot is not reported as the finished state"):
          machine.succeed(f"cryptsetup luksAddKey --batch-mode {KDF} --key-file /run/recovery {a} /run/other")
          t.assertEqual(slots(a), "extra_slot 2 0,1")
          # docs/key-slots.md: the recovery slot is named, the other one killed
          t.assertIn("Key slot 1 unlocked.", machine.succeed(f"cryptsetup open --test-passphrase -v --key-file /run/recovery {a} 2>&1"))
          machine.succeed(f"cryptsetup luksKillSlot --batch-mode --key-file /run/recovery {a} 0")
          t.assertEqual(slots(a), "recovery_and_tpm 2 1")
          t.assertFalse(opens(a, "/run/other"))

      with subtest("a second TPM slot is not the finished state; tpm-enroll --force leaves one"):
          # under another PCR policy: for the same one cryptenroll keeps the slot there is
          machine.succeed(f"systemd-cryptenroll --tpm2-device=auto --tpm2-pcrlock= --tpm2-pcrs=0+7 --unlock-key-file=/run/recovery {a}")
          t.assertEqual(slots(a).split()[0], "extra_slot")
          machine.succeed(tpm_enroll(f"--force a={a} b={b}"))
          t.assertEqual(slots(a).split()[0], "recovery_and_tpm")

      with subtest("no recovery slot: the running system adds one only through a TPM slot from before #12"):
          add = "NEWPASSWORD=recovery-pass systemd-cryptenroll --unlock-tpm2-device=auto --password"
          machine.succeed(f"cryptsetup luksRemoveKey --batch-mode {b} /run/recovery")
          t.assertEqual(slots(b).split()[0], "no_recovery")
          machine.fail(f"{add} {b}")
          j = volume("j", recovery=False)
          bind_before_12(j)
          machine.succeed(f"cryptsetup luksRemoveKey --batch-mode {j} /run/key")
          t.assertEqual(slots(j), "no_recovery 1 -")
          machine.succeed(f"{add} {j}")
          t.assertEqual(slots(j).split()[0], "not_in_order")
          t.assertTrue(opens(j, "/run/recovery"))

      # The initrd's tool on a TPM that is listed and does not work: files stand in for it.
      # The last subtest: a tool that reached the VM's own TPM would extend its PCR 15.
      def check_with(pcr15, first_boot, command="start", state=""):
          """phylactery-volume-check COMMAND; (exit code or 124 when it stays, output, state)."""
          machine.succeed(f"rm -rf /run/fake /run/state && mkdir -p /run/fake/tpm0/pcr-sha256 /run/state && echo state={state} > /run/state/volume-check")
          for n in (12, 13):
              machine.succeed(f"echo {'0' * 64} > /run/fake/tpm0/pcr-sha256/{n}")
          machine.succeed(pcr15.format("/run/fake/tpm0/pcr-sha256/15"))
          rc, out = machine.execute(
              "unshare -m sh -c 'mount --bind /run/fake /sys/class/tpm && mount --bind /run/state /run/phylactery"
              f" && VOLUMES=x DEVICES=/dev/null ESP=/esp FIRST_BOOT={first_boot} STOP_SECONDS=600 timeout 5 phylactery-volume-check {command}' 2>&1")
          print(out)
          return rc, out, machine.succeed("cat /run/state/volume-check")

      zero = "echo " + "0" * 64 + " > {}"

      with subtest("a TPM that does not work stops every profile, and the text names the ways in"):
          for pcr15, cause in (("mkdir {}", "PCR 15 could not be read"),
                               (zero, "systemd-pcrextend failed to extend PCR 15"),
                               ("true", "The TPM has no SHA-256 PCRs")):
              for first_boot in (0, 1):
                  rc, out, state = check_with(pcr15, first_boot)
                  t.assertEqual((rc, state), (124, "state=\n"), cause)
                  t.assertIn("THE BOOT STOPS HERE. " + cause, out)
                  t.assertIn("Switch the TPM off in the firmware setup", out)
                  t.assertIn("the installer stick", out)

      with subtest("at each volume of a boot that is not checked: PCR 15 at zero, or a TPM that was not there, stops it"):
          sealed = "echo " + "1" * 64 + " > {}"
          for state in ("first_boot_profile", "not_recorded", "esp_not_mounted", "list_not_used", "disk_missing"):
              rc, out, _ = check_with(sealed, 0, "volume 1", state)
              t.assertEqual(rc, 0, out)
              for pcr15, cause in ((zero, "PCR 15 is zero"), ("mkdir {}", "PCR 15 could not be read")):
                  rc, out, _ = check_with(pcr15, 0, "volume 1", state)
                  t.assertEqual(rc, 124, out)
                  t.assertIn("THE BOOT STOPS HERE. " + cause, out)
          rc, out, _ = check_with(sealed, 0, "volume 1", "no_tpm")
          t.assertEqual(rc, 124, out)
          t.assertIn("THE BOOT STOPS HERE. A TPM appeared", out)
    '';
  };

  # secureboot-enroll (modules/secure-boot.nix) on firmware in setup mode: the
  # first run enrolls; a rerun, with the firmware now in user mode but Secure
  # Boot not yet enforcing (no reboot), makes sbctl refuse. The unit must then
  # FAIL, with sbctl's message as its own last journal line: phylactery-status
  # reads that line to name the cause (status/phylactery_status/unlock.py).
  secureboot-enroll-failure = pkgs.testers.runNixOSTest {
    name = "terra-luna-secureboot-enroll-failure";
    globalTimeout = 15 * 60;

    nodes.machine = { lib, ... }: {
      imports = [ lanzaboote.nixosModules.lanzaboote ../modules/secure-boot.nix ];
      # Plain systemd-boot: this test is about the enrollment unit, not signing.
      boot.lanzaboote.enable = lib.mkVMOverride false;
      boot.loader.systemd-boot.enable = lib.mkVMOverride true;
      virtualisation = {
        useBootLoader = true;
        useEFIBoot = true;
        efi.OVMF = pkgs.OVMFFull;      # no keys enrolled: boots in setup mode
      };
    };

    testScript = ''
      machine.wait_for_unit("multi-user.target")
      unit = "secureboot-enroll.service"
      own_last = f"journalctl -b _SYSTEMD_UNIT={unit} -n 1 -o cat --no-pager"

      with subtest("first run enrolls the keys"):
          machine.succeed(f"systemctl is-active {unit}")
          t.assertIn("Reboot to activate Secure Boot", machine.succeed(own_last))

      with subtest("a refused enrollment fails the unit with sbctl's cause last"):
          machine.fail(f"systemctl restart {unit}")
          t.assertEqual("failed", machine.succeed(f"systemctl is-failed {unit} || true").strip())
          last = machine.succeed(own_last)
          print(last)
          t.assertIn("setup mode", last.lower())
    '';
  };

  # The critical safety gate: with Secure Boot OFF, tpm-auto-enroll must refuse
  # to bind the key to the TPM and must keep the first-boot password, so the disk
  # never auto-unlocks on an untrusted boot chain. Plain (non-SB) VM.
  tpm-enroll-guard = pkgs.testers.runNixOSTest {
    name = "terra-luna-tpm-enroll-guard";
    globalTimeout = 10 * 60;

    nodes.machine = { pkgs, ... }: {
      imports = [ ../modules/tpm-unlock.nix ];
      virtualisation.tpm.enable = true;
      environment.systemPackages = with pkgs; [ cryptsetup sbctl ];
    };

    testScript = ''
      machine.wait_for_unit("multi-user.target")

      with subtest("Secure Boot is not enabled in this VM"):
          machine.succeed("! (sbctl status 2>/dev/null | grep -q 'Secure Boot.*enabled')")

      with subtest("tpm-auto-enroll refuses to enroll and keeps the password"):
          machine.succeed("truncate -s 48M /luks.img")
          dev = machine.succeed("losetup -f --show /luks.img").strip()
          machine.succeed("printf firstboot > /run/firstboot-pass; printf recovery-pass > /run/recovery")
          machine.succeed(f"cryptsetup luksFormat --type luks2 --batch-mode --pbkdf pbkdf2 --pbkdf-force-iterations 1000 {dev} /run/firstboot-pass")
          machine.succeed(f"cryptsetup luksAddKey --batch-mode --pbkdf pbkdf2 --pbkdf-force-iterations 1000 --key-file /run/firstboot-pass {dev} /run/recovery")

          out = machine.succeed(f"PASS_FILE=/run/firstboot-pass tpm-auto-enroll sys={dev}")
          t.assertIn("Secure Boot is disabled", out)

          # Nothing was bound, no slot was removed, and the key file is still there.
          machine.succeed("test -e /run/firstboot-pass")
          t.assertEqual(machine.succeed(f"phylactery-luks-slots {dev}").strip(), "no_tpm - 0,1")
    '';
  };

  # The full documented lifecycle (docs/install-enrollment-flow.md), fully
  # automated and FULLY UNATTENDED across four boots after the install - no human
  # ever types a passphrase. It uses the two boot profiles from
  # modules/tpm-unlock.nix, because a key file in the crypttab breaks the TPM2
  # unseal (read in systemd 258.3; boot 3 below passes whichever key opened the
  # volume). The key-file profile opens a volume through the file, bound or not:
  #   1. Install: encrypted root with two key slots (first-boot key, recovery
  #      passphrase), the first-boot key staged as a plain file on the ESP; the
  #      "firstboot" entry (key file + ESP mount) is made the boot default.
  #   2. First boot (firstboot profile): the initrd mounts the ESP and unlocks
  #      with the key file (no prompt). The TPM is then bound.
  #   3. Power lost right after the binding: the firstboot profile boots again and
  #      still unlocks with the key file. Then the boot default is switched to the
  #      clean "steady" profile.
  #   4. Power lost right after the switch, the first-boot key's slot still there:
  #      the steady profile, a CLEAN crypttab (tpm2-device=auto only), releases the
  #      key from the TPM. Then the slot is removed and the file wiped.
  #   5. The finished state boots on the TPM alone.
  # 3 and 4 are what the order of tpm-auto-enroll's steps rests on (#13): with the
  # slot removed before the switch, boot 4 would stop at a passphrase prompt.
  # The qemu-vm framework forces boot.initrd.luks.devices via mkVMOverride, so
  # both profiles are replicated here at the same priority as the module, without the
  # check of the volumes; the module itself boots in volume-swap.nix. The SB-gating of
  # enrollment is covered by secureboot-enroll / tpm-enroll-guard.
  disk-encryption-lifecycle = pkgs.testers.runNixOSTest {
    name = "terra-luna-disk-encryption-lifecycle";
    globalTimeout = 45 * 60;     # ceiling only; 4 cold boots can be slow under load

    nodes.machine = { lib, pkgs, ... }: {
      virtualisation = {
        emptyDiskImages = [ 512 ];     # -> /dev/vdb, persists across the reboots
        useBootLoader = true;
        mountHostNixStore = true;      # the fresh encrypted root needs the store
        useEFIBoot = true;
        efi.OVMF = pkgs.OVMFFull;      # OVMFFull ships the TCG/TPM stack
        tpm.enable = true;
      };
      boot.loader.systemd-boot.enable = true;
      boot.initrd.availableKernelModules = [ "tpm_tis" "tpm_crb" ];
      environment.systemPackages = [ pkgs.cryptsetup ];

      # firstboot: the only profile with a key file - unlocks unattended from the
      # ESP before any TPM token exists. Abandoned once the TPM is bound.
      specialisation.firstboot.configuration = {
        boot.initrd.luks.devices = lib.mkVMOverride {
          cryptroot = {
            device = "/dev/vdb";
            keyFile = "/firstboot-key/LUKSKEY.BIN";
          };
        };
        boot.initrd.systemd.mounts = [{
          where = "/firstboot-key";
          what = "/dev/disk/by-label/ESP";
          type = "vfat";
          options = "ro";
        }];
        boot.initrd.availableKernelModules = [ "vfat" "nls_cp437" "nls_iso8859-1" ];
        virtualisation.rootDevice = "/dev/mapper/cryptroot";
      };

      # steady: the clean steady-state profile - TPM-only, no key file.
      specialisation.steady.configuration = {
        boot.initrd.luks.devices = lib.mkVMOverride {
          cryptroot = {
            device = "/dev/vdb";
            crypttabExtraOpts = [ "tpm2-device=auto" ];
          };
        };
        virtualisation.rootDevice = "/dev/mapper/cryptroot";
      };
    };

    testScript = ''
      machine.wait_for_unit("multi-user.target")

      with subtest("Install: encrypted root, key staged as a plain file on the ESP"):
          # Slot 0 the first-boot key (binary, as the installer makes it), slot 1
          # the recovery passphrase, which is stored nowhere on the machine.
          machine.succeed("head -c 32 /dev/urandom > /tmp/key")
          machine.succeed("cryptsetup luksFormat -q --type luks2 --pbkdf pbkdf2 --pbkdf-force-iterations 1000 /dev/vdb /tmp/key")
          machine.succeed("printf recovery-pass | cryptsetup luksAddKey -q --pbkdf pbkdf2 --pbkdf-force-iterations 1000 --key-file /tmp/key /dev/vdb -")
          machine.succeed("cryptsetup luksOpen -q -d /tmp/key /dev/vdb cryptroot")
          machine.succeed("mkfs.ext4 /dev/mapper/cryptroot")
          machine.succeed("cryptsetup luksClose cryptroot")
          # Stage the key on the ESP, exactly as bootstrap/installer.sh does.
          machine.succeed("install -Dm600 /tmp/key /boot/LUKSKEY.BIN")
          # No TPM token yet - the disk only opens with the key (file/passphrase).
          machine.fail("cryptsetup luksDump /dev/vdb | grep -qi tpm2")

      def boot_into(spec):
          # Select a specialisation's boot entry as the default (EFI var +
          # loader.conf, since the test varstore may be volatile). Since NixOS
          # 26.11 systemd-boot names entries nixos-<content hash>.conf, so the
          # specialisation is found by the entry's title line, not its filename.
          matches = machine.succeed(
              f"grep -lx 'title NixOS ({spec})' /boot/loader/entries/*.conf || true"
          ).split()
          assert len(matches) == 1, f"boot entries titled 'NixOS ({spec})': {matches}"
          entry = matches[0].rsplit("/", 1)[1]
          machine.succeed(f"bootctl set-default {entry}")
          machine.succeed(
              "sed -i '/^default /d' /boot/loader/loader.conf && "
              f"echo 'default {entry}' >> /boot/loader/loader.conf"
          )

      def booted():
          return machine.succeed("readlink -f /run/booted-system").strip()

      def on_encrypted_root():
          machine.succeed("findmnt -no SOURCE / | grep -qE '^/dev/(mapper/cryptroot|dm-[0-9]+)$'")

      with subtest("Move root onto the encrypted disk; boot the firstboot profile"):
          # Install from the BASE system so entries for BOTH specialisations exist.
          machine.succeed("/run/current-system/bin/switch-to-configuration boot")
          system = {spec: machine.succeed(f"readlink -f /run/current-system/specialisation/{spec}").strip()
                    for spec in ("firstboot", "steady")}
          boot_into("firstboot")
          machine.succeed("sync")
          machine.crash()

      with subtest("First boot (firstboot profile) is UNATTENDED - unlocks via the ESP key"):
          machine.start()
          # No send_console: reaching multi-user proves the initrd mounted the ESP
          # and unlocked with the key file (otherwise it would block on a prompt).
          machine.wait_for_unit("multi-user.target")
          on_encrypted_root()
          # The cleartext key is still on the ESP, and no TPM token exists yet.
          machine.succeed("test -e /boot/LUKSKEY.BIN")
          machine.fail("cryptsetup luksDump /dev/vdb | grep -qi tpm2")

      with subtest("Bind the TPM; power lost right after"):
          # Mirrors tpm-auto-enroll's effect once Secure Boot is enforcing.
          # --tpm2-pcrlock= disables systemd's automatic pcrlock policy (v256+);
          # without it the token is bound to /var/lib/systemd/pcrlock.json, which
          # the initrd cannot read, so the unseal fails with "Invalid argument"
          # even though the PCRs match. The place of the first volume: PCR 15 is zero.
          # (PCR 12, which the module binds too, is not zero without lanzaboote's stub.)
          machine.succeed(
              "systemd-cryptenroll --unlock-key-file=/boot/LUKSKEY.BIN "
              f"--tpm2-device=auto --tpm2-pcrlock= --tpm2-pcrs=7+15:sha256={'0' * 64} /dev/vdb"
          )
          machine.succeed("cryptsetup luksDump /dev/vdb | grep -qi tpm2")
          machine.succeed("sync")
          machine.crash()

      with subtest("The firstboot profile still boots unattended on a bound volume; switch to the steady profile, power lost"):
          machine.start()
          machine.wait_for_unit("multi-user.target")
          on_encrypted_root()
          t.assertEqual(booted(), system["firstboot"])
          boot_into("steady")
          machine.succeed("sync")
          machine.crash()

      with subtest("The steady profile unlocks via the TPM with the first-boot slot still there; remove the slot, wipe the file"):
          machine.start()
          machine.wait_for_unit("multi-user.target")
          on_encrypted_root()
          t.assertEqual(booted(), system["steady"])
          machine.succeed("cryptsetup open --test-passphrase --key-file /boot/LUKSKEY.BIN /dev/vdb")
          machine.succeed("cp /boot/LUKSKEY.BIN /root/saved-key")
          machine.succeed("cryptsetup luksRemoveKey -q /dev/vdb /boot/LUKSKEY.BIN")
          machine.succeed("rm -f /boot/LUKSKEY.BIN")
          machine.succeed("sync")
          machine.crash()

      with subtest("Finished: TPM alone, the saved first-boot key opens nothing, the recovery passphrase does"):
          machine.start()
          machine.wait_for_unit("multi-user.target")
          on_encrypted_root()
          machine.succeed("cryptsetup status cryptroot | grep -qi luks")
          machine.fail("test -e /boot/LUKSKEY.BIN")
          rc, out = machine.execute("cryptsetup open --test-passphrase --key-file /root/saved-key /dev/vdb 2>&1")
          t.assertEqual(rc, 2, out)   # 2 = no key available with this passphrase
          machine.succeed("printf recovery-pass | cryptsetup open --test-passphrase --key-file - /dev/vdb")
    '';
  };
}
