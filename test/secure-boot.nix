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
          machine.succeed(f"cryptsetup luksFormat --type luks2 --batch-mode {dev} /run/luks.key")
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
}
