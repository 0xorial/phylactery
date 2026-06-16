# DIAGNOSTIC (temporary) - prove whether PCR7 actually moves across boots.
#
# Every boot this records PCR7 plus the Secure Boot variables (SecureBoot,
# SetupMode, and short fingerprints of PK/KEK/db/dbx) to a persistent log and
# prints, to the journal, whether anything changed since the previous boot.
#
# Why: the TPM only releases the LUKS key when current PCR7 == the value it was
# sealed to. This settles, with evidence, whether unseal failures come from PCR7
# moving (and which Secure Boot input moved) or from something else entirely.
#
# How to read the verdict:
#   journalctl -u pcr-watch -b        # this boot's line + changed/unchanged
#   cat /var/lib/pcr-watch/boots.log  # full history, one line per boot
#
# Experiment to test the "it changed" claim:
#   1. Boot, unlock, note PCR7. Reboot 2-3 times WITHOUT touching Secure Boot.
#      -> expect every line identical (PCR7 is stable across plain reboots).
#   2. Toggle Secure Boot in the firmware, reboot.
#      -> if PCR7 changes here, the cause is the SB state change (deterministic),
#         not random instability. The diff shows which var (SecureBoot/db/...).
#
# The PCR7 seen here (userspace) equals the value the initrd sees at unseal:
# firmware extends PCR7 before the bootloader and nothing extends it afterwards.
#
# Remove this module once the question is answered.
{ config, lib, pkgs, ... }:

let
  watch = pkgs.writeShellApplication {
    name = "pcr-watch";
    runtimeInputs = with pkgs; [ tpm2-tools coreutils gnused ];
    text = ''
      dir=/var/lib/pcr-watch
      log="$dir/boots.log"
      mkdir -p "$dir"

      ev=/sys/firmware/efi/efivars
      g=8be4df61-93ca-11d2-aa0d-00e098032b8c   # EFI_GLOBAL_VARIABLE
      s=d719b2cb-3d3a-4596-a3bc-dad00e67656f   # EFI_IMAGE_SECURITY_DATABASE

      # Current PCR7 (sha256 bank). Empty/NO_TPM if no TPM is present.
      pcr7=$(tpm2_pcrread sha256:7 2>/dev/null | sed -n 's/.*7 *: 0x//p' \
             | tr -d '[:space:]' || true)
      [ -n "$pcr7" ] || pcr7=NO_TPM

      # EFI vars carry a 4-byte attribute header. byte4 reads the value byte
      # (SecureBoot/SetupMode are a single 0/1); fp hashes the big key blobs to a
      # short, comparable fingerprint (header skipped so it's content-only).
      byte4() {
        if [ -e "$1" ]; then od -An -tu1 -j4 "$1" 2>/dev/null | tr -d '[:space:]'; else echo "-"; fi
      }
      fp() {
        if [ -e "$1" ]; then tail -c +5 "$1" | sha256sum | cut -c1-12; else echo MISSING; fi
      }

      sb=$(byte4 "$ev/SecureBoot-$g")
      setup=$(byte4 "$ev/SetupMode-$g")
      pk=$(fp "$ev/PK-$g"); kek=$(fp "$ev/KEK-$g")
      db=$(fp "$ev/db-$s"); dbx=$(fp "$ev/dbx-$s")

      rec="PCR7=$pcr7 SecureBoot=$sb SetupMode=$setup PK=$pk KEK=$kek db=$db dbx=$dbx"
      prev=$(tail -n1 "$log" 2>/dev/null | sed 's/^[^ ]* //' || true)
      printf '%s %s\n' "$(date -Is)" "$rec" >> "$log"

      echo "pcr-watch: $rec"
      if [ -z "$prev" ]; then
        echo "pcr-watch: first record (baseline)."
      elif [ "$prev" = "$rec" ]; then
        echo "pcr-watch: UNCHANGED since last boot."
      else
        echo "pcr-watch: CHANGED since last boot:"
        echo "  was:  $prev"
        echo "  now:  $rec"
      fi
    '';
  };
in {
  environment.systemPackages = [ watch ];

  systemd.services.pcr-watch = {
    description = "Record PCR7 + Secure Boot vars and report changes since last boot";
    wantedBy = [ "multi-user.target" ];
    after = [ "local-fs.target" ];   # need /var mounted to persist the log
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      ExecStart = "${watch}/bin/pcr-watch";
    };
  };
}
