# What tpm-unlock-status runs (tpm-unlock.nix): exit 0 when the disk unlock is in its
# secured state, else exit 1 with one line per thing that is not. A standalone tool so
# that test/console-banner-test.sh drives it and the banner with the same fake firmware
# variables and stub cryptsetup (checks.console-banner).
# Usage: phylactery-unlock-status NAME=DEVICE...
#   env: EFIVARS_DIR, KEY_FILE, CHECK_FILE, RECORD_FILE, REKEY_DIR (defaults: the real paths), ESP
# cryptsetup and phylactery-volume-list come from the caller's PATH (the unit's `path`),
# so the test's stubs are the ones found.
{ pkgs, keyFile, recordFile
, rekeyDir ? "/var/lib/sbctl/rekey"   # as in console-banner.nix
, luksSlots ? import ./luks-slots.nix { inherit pkgs; }
, volumeCheck ? import ./volume-check.nix { inherit pkgs; } }:

pkgs.writeShellApplication {
  name = "phylactery-unlock-status";
  runtimeInputs = with pkgs; [ coreutils gnused luksSlots ];
  text = builtins.readFile ./efivar.sh + ''
    keyfile="''${KEY_FILE:-${keyFile}}"
    checkfile="''${CHECK_FILE:-${volumeCheck.stateFile}}"
    recordfile="''${RECORD_FILE:-${recordFile}}"
    read_at="$(date -u '+%Y-%m-%d %H:%M UTC')"
    missing=() unbound=()
    # While the Secure Boot keys are being replaced every step is that tool's, tpm-enroll too.
    rekeydir="''${REKEY_DIR:-${rekeyDir}}"
    enroll="tpm-enroll, then reboot" enforce="put the firmware in setup mode so keys can enroll, then reboot"
    platform="systemctl restart secureboot-enroll, then reboot"
    # The unit goes by SetupMode, which a firmware may change at the next start only.
    if [ "$(efivar SetupMode)" = 0 ]; then platform="reboot; that start puts the keys in; then reboot once more"; fi
    if [ -e "$rekeydir" ]; then enroll="phylactery-sb-rekey" enforce="phylactery-sb-rekey goes on with it" platform="$enforce"; fi

    case "$(efivar SecureBoot)" in
      1)
        setup=$(setup_mode)
        case "$setup" in
          0) ;;
          1) missing+=("the firmware has no platform key: the next start has Secure Boot off and waits for the recovery passphrase ($platform).") ;;
          *) missing+=("whether the firmware has a platform key was not read: no value from the firmware variable $setup (error above).") ;;
        esac ;;
      0) missing+=("Secure Boot is NOT enforcing ($enforce).") ;;
      absent) missing+=("Secure Boot was not read: the firmware variable SecureBoot is not there (BIOS boot, or efivarfs not mounted).") ;;
      *) missing+=("Secure Boot was not read: reading the firmware variable SecureBoot failed (error above).") ;;
    esac
    [ ! -f "$keyfile" ] || missing+=("the cleartext first-boot key $keyfile is STILL on the ESP.")

    run="Run"
    [ -e "$checkfile" ] || run="Reboot once into this system, then run"
    for pair in "$@"; do
      name="''${pair%%=*}" dev="''${pair#*=}"
      if ! line=$(phylactery-luks-slots "$dev"); then
        missing+=("$name ($dev): the LUKS header was not read (error above).")
        continue
      fi
      read -r class tpm other <<<"$line"
      case "$class" in
        recovery_and_tpm) ;;
        no_tpm) unbound+=("$name"); missing+=("$name ($dev) is NOT bound to the TPM.") ;;
        no_recovery) missing+=("$name ($dev) has NO RECOVERY SLOT: only the TPM opens it (slot $tpm), and only while the machine starts, so none can be added now. Copy its data off, then re-create it: docs/key-slots.md.") ;;
        not_in_order) missing+=("$name ($dev): its TPM slot is bound to the Secure Boot state alone, so a swapped volume gets its key. $run $enroll.") ;;
        extra_slot) missing+=("$name ($dev) has an EXTRA KEY SLOT besides recovery and TPM (TPM slots $tpm, other slots $other): docs/key-slots.md.") ;;
        *) missing+=("$name ($dev): phylactery-luks-slots gave an unknown class '$class'.") ;;
      esac
    done

    # The slots are bound to places: to those of the list on the ESP? And did this
    # boot check the volumes? Not asked while the keys are being replaced: the list can be signed with
    # a key that the firmware does not hold any more.
    if [ "''${#missing[@]}" = 0 ] && [ ! -e "$rekeydir" ]; then
      if ! fits=$(phylactery-volume-list slots "$@"); then
        missing+=("the TPM slots were not compared with the volume list (error above). Run $enroll.")
      else
        while read -r name state; do
          [ "$state" = fits ] || missing+=("$name: its TPM slot does not open in the next boot ($state), which then asks for the passphrase. Run $enroll.")
        done <<<"$fits"
      fi
      state="no record" reason=""
      if [ -e "$checkfile" ]; then
        state=$(sed -n 's/^state=//p' "$checkfile")
        reason=$(sed -n 's/^reason=//p' "$checkfile")
      fi
      case "$state" in
        checked) ;;
        first_boot_profile) echo "This boot used the first-boot profile, which does not check the volumes; the next one does." ;;
        enrolled_since) missing+=("tpm-enroll ran after this boot: reboot once, that boot checks the volumes.") ;;
        *) missing+=("the initrd did not check the volumes of this boot: $state''${reason:+ ($reason)}. docs/key-slots.md.") ;;
      esac
    fi

    # An install from before #13 had its recovery passphrase in the key file. The slots
    # do not show that, so what counts is the record of whoever made the passphrase. After
    # the comparison above, which runs only while nothing else is missing.
    [ -e "$recordfile" ] || missing+=("no record that the recovery passphrase was never on the ESP ($recordfile): an install from before #13 left it there, readable by whoever holds the disk. Replace it: docs/key-slots.md, \"An install made before the two keys were separated\".")

    [ ! -e "$rekeydir" ] || missing+=("the Secure Boot keys are being replaced: phylactery-sb-rekey, which goes on with it (docs/sb-rekey.md).")

    if [ "''${#missing[@]}" = 0 ]; then
      echo "LUKS secured, read at $read_at: Secure Boot enforcing, every volume holds the recovery slot and the TPM slot and no other, the TPM slots fit the signed volume list, no first-boot key file on the ESP."
      exit 0
    fi

    {
      echo "############################################################"
      echo "## INSECURE: the disk unlock is NOT in its secured state  ##"
      echo "############################################################"
      echo "Read at $read_at. After a change: systemctl restart tpm-unlock-status phylactery-console-status"
      printf '  - %s\n' "''${missing[@]}"
      if [ -f "$keyfile" ] && [ "''${#unbound[@]}" -gt 0 ]; then
        echo "The system still boots unattended via the cleartext ESP key. Reach the"
        echo "secure end-state so tpm-auto-enroll can bind the TPM and retire that key."
      elif [ -f "$keyfile" ]; then
        echo "No volume waits for the TPM; what keeps the key file: journalctl -u tpm-auto-enroll"
      fi
      echo "See docs/install-enrollment-flow.md and docs/key-slots.md."
    } >&2
    exit 1
  '';
}
