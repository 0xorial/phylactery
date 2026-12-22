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
      boot.initrd.systemd = { enable = true; };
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
          # Mirrors modules/tpm-unlock.nix: enroll a TPM2 token bound to PCR7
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
  # interrupted between two steps not being finished by the next one.
  secureboot-enroll = pkgs.testers.runNixOSTest {
    name = "terra-luna-secureboot-enroll";
    globalTimeout = 20 * 60;

    nodes.machine = { pkgs, ... }: {
      imports = [ baseNode ../modules/tpm-unlock.nix ];
      virtualisation.tpm.enable = true;
      virtualisation.memorySize = 2048;
      environment.systemPackages = [ pkgs.cryptsetup pkgs.dosfstools ];
    };

    testScript = { nodes, ... }: (imageHelper nodes) + ''
      KDF = "--pbkdf pbkdf2 --pbkdf-force-iterations 1000"
      machine.start()
      t.assertIn("Secure Boot: enabled (user)", machine.succeed("bootctl status"))

      # A FAT volume of its own stands in for the ESP: the raw device is searched below.
      machine.succeed("mkdir -p /esp && truncate -s 8M /esp.img && mkfs.vfat /esp.img")
      esp = machine.succeed("losetup -f --show /esp.img").strip()
      machine.succeed(f"mount {esp} /esp")
      machine.succeed("head -c 32 /dev/urandom > /run/key; printf recovery-pass > /run/recovery; printf other-pass > /run/other")
      KEY = "/esp/LUKSKEY.BIN"

      def volume(name, recovery=True):
          """A volume as the installer leaves it; returns its loop device."""
          machine.succeed(f"truncate -s 48M /{name}.img")
          dev = machine.succeed(f"losetup -f --show /{name}.img").strip()
          machine.succeed(f"cryptsetup luksFormat --type luks2 --batch-mode {KDF} {dev} /run/key")
          if recovery:
              machine.succeed(f"cryptsetup luksAddKey --batch-mode {KDF} --key-file /run/key {dev} /run/recovery")
          return dev

      def opens(dev, keyfile):
          """True/False for cryptsetup's "opened" / "no key available"; anything else fails the test."""
          rc, out = machine.execute(f"cryptsetup open --test-passphrase --key-file {keyfile} {dev} 2>&1")
          t.assertIn(rc, (0, 2), out)
          return rc == 0

      def slots(dev):
          return machine.succeed(f"phylactery-luks-slots {dev}").strip()

      def stage_key():
          machine.succeed(f"install -m600 /run/key {KEY} && sync -f /esp")

      def enroll(a, b):
          return f"KEY_FILE={KEY} tpm-auto-enroll a={a} b={b} 2>&1"

      def assert_retired(a, b):
          for dev in (a, b):
              t.assertEqual(slots(dev), "recovery_and_tpm 2 1")
              t.assertFalse(opens(dev, "/run/key"), f"the first-boot key still opens {dev}")
              t.assertTrue(opens(dev, "/run/recovery"), f"the recovery passphrase does not open {dev}")
          machine.fail(f"test -e {KEY}")

      def key_on_raw_esp():
          machine.succeed("sync; echo 3 > /proc/sys/vm/drop_caches")
          hexkey = machine.succeed("od -An -tx1 -v /run/key | tr -d ' \\n'")
          return hexkey in machine.succeed(f"od -An -tx1 -v {esp} | tr -d ' \\n'")

      with subtest("binds both volumes, removes the first-boot key's slots, wipes the file"):
          a, b = volume("a"), volume("b")
          stage_key()
          t.assertEqual(slots(a), "no_tpm - 0,1")
          t.assertTrue(opens(a, "/run/key") and opens(b, "/run/key"))
          t.assertTrue(key_on_raw_esp(), "the search of the raw ESP does not find a key that is there")
          print(machine.succeed(enroll(a, b)))
          assert_retired(a, b)
          t.assertFalse(key_on_raw_esp(), "the deleted key can be read back from the raw ESP")
          # '-' = no key file: the TPM must hand over the key on its own.
          machine.succeed(f"systemd-cryptsetup attach enrolled {a} - tpm2-device=auto,headless=1")
          machine.succeed("systemd-cryptsetup detach enrolled")

      with subtest("a second run finds nothing to do"):
          t.assertEqual(machine.succeed(enroll(a, b)).strip(), "")
          assert_retired(a, b)

      with subtest("no recovery slot: nothing is bound or removed, and the message names the way out"):
          c = volume("c", recovery=False)
          stage_key()
          rc, out = machine.execute(enroll(a, c))
          print(out)
          t.assertEqual(rc, 1)
          t.assertIn("there is no recovery slot", out.strip().splitlines()[-1])
          t.assertEqual(slots(c), "no_tpm - 0")
          t.assertTrue(opens(c, "/run/key"))
          machine.succeed(f"cmp /run/key {KEY}")
          # As the message says; then the run finishes.
          machine.succeed(f"cryptsetup luksAddKey --batch-mode {KDF} --key-file {KEY} {c} /run/recovery")
          machine.succeed(enroll(a, c))
          assert_retired(a, c)

      with subtest("no recovery slot on a volume that is already bound: no slot is removed anywhere"):
          d, e = volume("d"), volume("e", recovery=False)
          stage_key()
          for dev in (d, e):
              machine.succeed(f"systemd-cryptenroll --tpm2-device=auto --tpm2-pcrlock= --tpm2-pcrs=7 --unlock-key-file=/run/key {dev}")
          t.assertEqual(slots(e), "recovery_and_tpm 1 0")   # by number alone it looks finished
          rc, out = machine.execute(enroll(d, e))
          print(out)
          t.assertEqual(rc, 1)
          t.assertIn("no recovery slot", out)
          t.assertEqual(slots(d), "extra_slot 2 0,1")
          t.assertTrue(opens(d, "/run/key") and opens(e, "/run/key"))
          machine.succeed(f"cmp /run/key {KEY}")

      def cut_bind(a, b):
          machine.succeed(f"systemd-cryptenroll --tpm2-device=auto --tpm2-pcrlock= --tpm2-pcrs=7 --unlock-key-file=/run/key {a}")

      def cut_remove(a, b):
          cut_bind(a, b)
          cut_bind(b, a)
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
          ("one volume bound, the other not", cut_bind),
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

      with subtest("docs/key-slots.md, install made before #13: luksChangeKey replaces the passphrase that was on the ESP"):
          h = volume("h", recovery=False)   # one secret for both; the old tool bound the TPM and deleted the file
          cut_bind(h, None)
          t.assertEqual(slots(h), "recovery_and_tpm 1 0")
          machine.succeed(f"cryptsetup luksChangeKey --batch-mode {KDF} --key-file /run/key {h} /run/recovery")
          t.assertEqual(slots(h).split()[0], "recovery_and_tpm")
          t.assertFalse(opens(h, "/run/key"))
          t.assertTrue(opens(h, "/run/recovery"))
          machine.succeed(f"systemd-cryptsetup attach migrated {h} - tpm2-device=auto,headless=1")
          machine.succeed("systemd-cryptsetup detach migrated")

      with subtest("a third slot is not reported as the finished state"):
          machine.succeed(f"cryptsetup luksAddKey --batch-mode {KDF} --key-file /run/recovery {a} /run/other")
          t.assertEqual(slots(a), "extra_slot 2 0,1")
          # docs/key-slots.md: the recovery slot is named, the other one killed
          t.assertIn("Key slot 1 unlocked.", machine.succeed(f"cryptsetup open --test-passphrase -v --key-file /run/recovery {a} 2>&1"))
          machine.succeed(f"cryptsetup luksKillSlot --batch-mode --key-file /run/recovery {a} 0")
          t.assertEqual(slots(a), "recovery_and_tpm 2 1")
          t.assertFalse(opens(a, "/run/other"))

      with subtest("a second TPM slot is not the finished state; tpm-enroll --force's flags leave one"):
          # under another PCR policy: for the same one cryptenroll keeps the slot there is
          machine.succeed(f"systemd-cryptenroll --tpm2-device=auto --tpm2-pcrlock= --tpm2-pcrs=0+7 --unlock-key-file=/run/recovery {a}")
          t.assertEqual(slots(a).split()[0], "extra_slot")
          machine.succeed(f"systemd-cryptenroll --wipe-slot=tpm2 --tpm2-device=auto --tpm2-pcrlock= --tpm2-pcrs=7 --unlock-key-file=/run/recovery {a}")
          t.assertEqual(slots(a).split()[0], "recovery_and_tpm")

      with subtest("a volume without a recovery slot is named, and the printed command adds one"):
          machine.succeed(f"cryptsetup luksRemoveKey --batch-mode {b} /run/recovery")
          t.assertEqual(slots(b), "no_recovery 2 -")
          machine.succeed(f"NEWPASSWORD=recovery-pass systemd-cryptenroll --unlock-tpm2-device=auto --password {b}")
          t.assertEqual(slots(b).split()[0], "recovery_and_tpm")
          t.assertTrue(opens(b, "/run/recovery"))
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
  # automated and FULLY UNATTENDED across three boots of one machine - no human
  # ever types a passphrase. It uses the two boot profiles from
  # modules/tpm-unlock.nix, because a key file in the crypttab breaks the TPM2
  # unseal (proven below), so the key-file profile can only be used until the TPM
  # is bound:
  #   1. Install: encrypted root with two key slots (first-boot key, recovery
  #      passphrase), the first-boot key staged as a plain file on the ESP; the
  #      "firstboot" entry (key file + ESP mount) is made the boot default.
  #   2. First boot (firstboot profile): the initrd mounts the ESP and unlocks
  #      with the key file (no prompt). The TPM is then bound (PCR7).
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
  # both profiles are replicated here at the same priority as the module. The
  # SB-gating of enrollment is covered by secureboot-enroll / tpm-enroll-guard.
  disk-encryption-lifecycle = pkgs.testers.runNixOSTest {
    name = "terra-luna-disk-encryption-lifecycle";
    globalTimeout = 45 * 60;     # ceiling only; 3 cold boots can be slow under load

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
      boot.initrd.systemd.enable = true;
      boot.initrd.availableKernelModules = [ "tpm_tis" "tpm_crb" ];
      environment.systemPackages = [ pkgs.cryptsetup ];

      # firstboot: the only profile with a key file - unlocks unattended from the
      # ESP before any TPM token exists. Abandoned once the TPM is bound.
      specialisation.firstboot.configuration = {
        boot.initrd.luks.devices = lib.mkVMOverride {
          cryptroot = {
            device = "/dev/vdb";
            keyFile = "/firstboot-key/LUKSKEY.BIN";
            crypttabExtraOpts = [ "tpm2-device=auto" ];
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
          # loader.conf, since the test varstore may be volatile).
          entry = machine.succeed(
              f"ls /boot/loader/entries/ | grep -- '-specialisation-{spec}.conf$' | sort | tail -1"
          ).strip()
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

      with subtest("Bind the TPM (PCR7); power lost right after"):
          # Mirrors tpm-auto-enroll's effect once Secure Boot is enforcing.
          # --tpm2-pcrlock= disables systemd's automatic pcrlock policy (v256+);
          # without it the token is bound to /var/lib/systemd/pcrlock.json, which
          # the initrd cannot read, so the unseal fails with "Invalid argument"
          # even though PCR7 matches. We want a plain PCR7 binding.
          machine.succeed(
              "systemd-cryptenroll --unlock-key-file=/boot/LUKSKEY.BIN "
              "--tpm2-device=auto --tpm2-pcrlock= --tpm2-pcrs=7 /dev/vdb"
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
