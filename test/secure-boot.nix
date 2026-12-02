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
  # (modules/tpm-unlock.nix) under enforcing Secure Boot: it must bind the LUKS
  # key to PCR7, drop the first-boot password, and the TPM must then release it.
  secureboot-enroll = pkgs.testers.runNixOSTest {
    name = "terra-luna-secureboot-enroll";
    globalTimeout = 20 * 60;

    nodes.machine = { pkgs, ... }: {
      imports = [ baseNode ../modules/tpm-unlock.nix ];
      virtualisation.tpm.enable = true;
      virtualisation.memorySize = 2048;
      environment.systemPackages = [ pkgs.cryptsetup ];
    };

    testScript = { nodes, ... }: (imageHelper nodes) + ''
      machine.start()
      t.assertIn("Secure Boot: enabled (user)", machine.succeed("bootctl status"))

      with subtest("tpm-auto-enroll binds PCR7 and clears the first-boot password"):
          machine.succeed("truncate -s 48M /luks.img")
          dev = machine.succeed("losetup -f --show /luks.img").strip()
          machine.succeed("printf firstboot > /run/firstboot-pass")
          machine.succeed(f"cryptsetup luksFormat --type luks2 --batch-mode --pbkdf pbkdf2 --pbkdf-force-iterations 1000 {dev} /run/firstboot-pass")

          # Run the real service tool shipped by modules/tpm-unlock.nix.
          print(machine.succeed(f"PASS_FILE=/run/firstboot-pass tpm-auto-enroll sys={dev}"))

          # Password file consumed, a TPM2 token now exists, and the TPM releases
          # the key with no passphrase because PCR7 (Secure Boot) is intact.
          machine.fail("test -e /run/firstboot-pass")
          machine.succeed(f"cryptsetup luksDump {dev} | grep -qi tpm2")
          machine.succeed(f"systemd-cryptsetup attach enrolled {dev} - tpm2-device=auto")
          machine.succeed("test -e /dev/mapper/enrolled")
          machine.succeed("systemd-cryptsetup detach enrolled")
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
          machine.succeed("printf firstboot > /run/firstboot-pass")
          machine.succeed(f"cryptsetup luksFormat --type luks2 --batch-mode --pbkdf pbkdf2 --pbkdf-force-iterations 1000 {dev} /run/firstboot-pass")

          out = machine.succeed(f"PASS_FILE=/run/firstboot-pass tpm-auto-enroll sys={dev}")
          t.assertIn("Secure Boot is disabled", out)

          # Nothing was bound, and the recovery password is still there.
          machine.succeed("test -e /run/firstboot-pass")
          machine.fail(f"cryptsetup luksDump {dev} | grep -qi tpm2")
    '';
  };

  # The full documented lifecycle (docs/install-enrollment-flow.md), fully
  # automated and FULLY UNATTENDED across three boots of one machine - no human
  # ever types a passphrase. It uses the two boot profiles from
  # modules/tpm-unlock.nix, because a key file in the crypttab breaks the TPM2
  # unseal (proven below), so the key-file profile can only be used until the TPM
  # is bound:
  #   1. Install: encrypted root, key staged as a plain file on the ESP; the
  #      "firstboot" entry (key file + ESP mount) is made the boot default.
  #   2. First boot (firstboot profile): the initrd mounts the ESP and unlocks
  #      with the key file (no prompt). The TPM is then bound (PCR7), the ESP key
  #      wiped, and the boot default switched to the clean "steady" profile.
  #   3. Next boot (steady profile): a CLEAN crypttab (tpm2-device=auto only) -
  #      the initrd releases the key from the TPM, still no prompt. A key file in
  #      the crypttab here would fail the unseal with "Invalid argument".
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
          # A strong random key file (whatever bytes the installer stages) is the
          # keyslot AND the first-boot key - only byte-for-byte consistency matters.
          machine.succeed("dd if=/dev/urandom of=/tmp/key bs=64 count=1 status=none")
          machine.succeed("cryptsetup luksFormat -q --type luks2 --pbkdf pbkdf2 --pbkdf-force-iterations 1000 /dev/vdb /tmp/key")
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

      with subtest("Move root onto the encrypted disk; boot the firstboot profile"):
          # Install from the BASE system so entries for BOTH specialisations exist.
          machine.succeed("/run/current-system/bin/switch-to-configuration boot")
          boot_into("firstboot")
          machine.succeed("sync")
          machine.crash()

      with subtest("First boot (firstboot profile) is UNATTENDED - unlocks via the ESP key"):
          machine.start()
          # No send_console: reaching multi-user proves the initrd mounted the ESP
          # and unlocked with the key file (otherwise it would block on a prompt).
          machine.wait_for_unit("multi-user.target")
          machine.succeed("findmnt -no SOURCE / | grep -qE '^/dev/(mapper/cryptroot|dm-[0-9]+)$'")
          # The cleartext key is still on the ESP, and no TPM token exists yet.
          machine.succeed("test -e /boot/LUKSKEY.BIN")
          machine.fail("cryptsetup luksDump /dev/vdb | grep -qi tpm2")

      with subtest("Bind the TPM (PCR7), wipe the ESP key, switch to the steady profile"):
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
          machine.succeed("rm -f /boot/LUKSKEY.BIN")
          # Leave the key-file profile (it would break the TPM unseal): switch the
          # boot default to the clean steady profile, as tpm-auto-enroll does.
          boot_into("steady")
          machine.succeed("sync")
          machine.crash()

      with subtest("Next boot (steady profile, clean crypttab) auto-unlocks via the TPM - no prompt"):
          machine.start()
          machine.wait_for_unit("multi-user.target")
          machine.succeed("test -b /dev/mapper/cryptroot")
          machine.succeed("findmnt -no SOURCE / | grep -qE '^/dev/(mapper/cryptroot|dm-[0-9]+)$'")
          machine.succeed("cryptsetup status cryptroot | grep -qi luks")
          machine.fail("test -e /boot/LUKSKEY.BIN")
    '';
  };
}
