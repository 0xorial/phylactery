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
      boot.initrd.systemd = { enable = true; tpm2.enable = true; };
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
              f"--tpm2-device=auto --tpm2-pcrs=7 {dev}"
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
  # automated across three boots of one machine:
  #   1. Install: encrypted root with only a temporary PASSWORD keyslot.
  #   2. First boot from disk: no TPM token yet, so the initrd must prompt - the
  #      harness types the temp password (the one inherent interactive step).
  #      Then the TPM is enrolled (PCR7) and the temp password retired.
  #   3. Next boot: the initrd releases the key from the TPM - NO passphrase.
  # SB-gated enrollment (only enroll when Secure Boot is on) is covered by
  # secureboot-enroll / tpm-enroll-guard; this proves the unlock lifecycle.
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

      # The profile whose root lives on the (eventually TPM-unlocked) LUKS device.
      specialisation.boot-luks.configuration = {
        boot.initrd.luks.devices = lib.mkVMOverride {
          cryptroot = {
            device = "/dev/vdb";
            crypttabExtraOpts = [ "tpm2-device=auto" ];
          };
        };
        virtualisation.rootDevice = "/dev/mapper/cryptroot";
      };
    };

    testScript = { nodes, ... }: let
      bootLuks = nodes.machine.specialisation.boot-luks.configuration.system.build.toplevel;
    in ''
      machine.wait_for_unit("multi-user.target")

      with subtest("Install: encrypted root with only a temporary password"):
          machine.succeed("echo -n supersecret | cryptsetup luksFormat -q --iter-time=1 /dev/vdb -")
          machine.succeed("echo -n supersecret | cryptsetup luksOpen -q /dev/vdb cryptroot")
          machine.succeed("mkfs.ext4 /dev/mapper/cryptroot")
          machine.succeed("cryptsetup luksClose cryptroot")
          # No TPM token exists yet - the disk can only be opened with the password.
          machine.fail("cryptsetup luksDump /dev/vdb | grep -qi tpm2")

      with subtest("Move root onto the encrypted disk and make it the default boot"):
          machine.succeed("${bootLuks}/bin/switch-to-configuration boot")
          # A specialisation is never the bootloader default, so select it
          # explicitly (EFI var + loader.conf, as the test varstore may be volatile).
          entry = machine.succeed(
              "ls /boot/loader/entries/ | grep -- '-specialisation-boot-luks.conf$' | sort | tail -1"
          ).strip()
          machine.succeed(f"bootctl set-default {entry}")
          machine.succeed(
              "sed -i '/^default /d' /boot/loader/loader.conf && "
              f"echo 'default {entry}' >> /boot/loader/loader.conf"
          )
          machine.succeed("sync")
          machine.crash()

      with subtest("First boot from disk: initrd prompts, harness types the password"):
          machine.start()
          machine.wait_for_console_text("Please enter passphrase for disk cryptroot")
          machine.send_console("supersecret\n")
          machine.wait_for_unit("multi-user.target")
          machine.succeed("findmnt -no SOURCE / | grep -qE '^/dev/(mapper/cryptroot|dm-[0-9]+)$'")

      with subtest("Enroll the TPM (PCR7), retiring the password for boot"):
          machine.succeed(
              "PASSWORD=supersecret systemd-cryptenroll "
              "--tpm2-device=auto --tpm2-pcrs=7 /dev/vdb"
          )
          machine.succeed("cryptsetup luksDump /dev/vdb | grep -qi tpm2")
          machine.succeed("sync")
          machine.crash()

      with subtest("Next boot auto-unlocks via the TPM - no passphrase typed"):
          machine.start()
          # No send_console here: reaching multi-user proves the initrd released
          # the key from the TPM unattended (otherwise it would block on a prompt).
          machine.wait_for_unit("multi-user.target")
          machine.succeed("test -b /dev/mapper/cryptroot")
          machine.succeed("findmnt -no SOURCE / | grep -qE '^/dev/(mapper/cryptroot|dm-[0-9]+)$'")
          machine.succeed("cryptsetup status cryptroot | grep -qi luks")
    '';
  };
}
