# The enrollment state above the console login prompt (phylactery-console-status
# in tpm-unlock.nix). A standalone tool so test/console-banner-test.sh can drive
# it with fake firmware variables and a stub cryptsetup (checks.console-banner).
# Usage: phylactery-console-banner NAME=DEVICE...
#   env: EFIVARS_DIR, ISSUE_FILE, KEY_FILE, CHECK_FILE, RECORD_FILE, REKEY_DIR (defaults: the real paths), ESP
# cryptsetup and phylactery-volume-list come from the caller's PATH (the unit's `path`),
# not runtimeInputs, so the test's stubs are the ones found (phylactery-luks-slots does the same).
{ pkgs, keyFile, recordFile
# There from the first run of phylactery-sb-rekey to the end of its second (sb-rekey.py, <pki>/rekey).
, rekeyDir ? "/var/lib/sbctl/rekey"
, luksSlots ? import ./luks-slots.nix { inherit pkgs; }
, volumeCheck ? import ./volume-check.nix { inherit pkgs; } }:

pkgs.writeShellApplication {
  name = "phylactery-console-banner";
  runtimeInputs = with pkgs; [ coreutils gawk gnugrep iproute2 luksSlots ];
  text = builtins.readFile ./efivar.sh + ''
    issue="''${ISSUE_FILE:-/etc/issue.d/phylactery.issue}"
    keyfile="''${KEY_FILE:-${keyFile}}"
    checkfile="''${CHECK_FILE:-${volumeCheck.stateFile}}"
    recordfile="''${RECORD_FILE:-${recordFile}}"
    rekeydir="''${REKEY_DIR:-${rekeyDir}}"

    # join_and a b c -> "a, b and c"
    join_and() {
      local n=$# out="" i=0 x
      for x in "$@"; do
        i=$((i + 1))
        if [ "$i" = 1 ]; then out="$x"
        elif [ "$i" = "$n" ]; then out="$out and $x"
        else out="$out, $x"; fi
      done
      printf '%s' "$out"
    }

    sb=$(efivar SecureBoot); setup=$(setup_mode)

    # norecovery, extra: bound volumes whose slots are not exactly recovery + TPM.
    # unplaced: the TPM slot opens whatever was opened before it (#12).
    bound=() unbound=() unread=() norecovery=() extra=() unplaced=() extradev=""
    for pair in "$@"; do
      name="''${pair%%=*}" dev="''${pair#*=}"
      if line=$(phylactery-luks-slots "$dev"); then
        read -r class tpm other <<<"$line"
        case "$class" in
          recovery_and_tpm) bound+=("$name") ;;
          no_tpm) unbound+=("$name") ;;
          no_recovery) bound+=("$name"); norecovery+=("$name") ;;
          not_in_order) bound+=("$name"); unplaced+=("$name") ;;
          extra_slot) bound+=("$name"); extra+=("$name (TPM slots $tpm, other slots $other)"); extradev="''${extradev:-$dev}" ;;
          *)
            echo "phylactery-luks-slots $dev ($name) gave an unknown class '$class'" >&2
            unread+=("$name") ;;
        esac
      else
        echo "phylactery-luks-slots $dev ($name) failed with exit $?" >&2
        unread+=("$name")
      fi
    done

    booted=$(readlink -f /run/booted-system 2>/dev/null || true)  # discard-ok: no booted system = empty, profile default
    fb=$(readlink -f /nix/var/nix/profiles/system/specialisation/firstboot 2>/dev/null || true)  # discard-ok: no firstboot specialisation = empty
    profile=default; [ -n "$fb" ] && [ "$booted" = "$fb" ] && profile=firstboot
    ip=$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{print $7; exit}') || ip=""  # discard-ok: no route yet, the banner prints <ip>
    keystate=gone; [ -f "$keyfile" ] && keystate=present

    # What the initrd wrote about its check of the volumes (volume-check.nix).
    check=no_record reason=""
    checknext="NEXT: if nobody else changed a disk: tpm-enroll --force, then reboot; docs/key-slots.md."
    if [ -e "$checkfile" ]; then
      check=""
      while IFS='=' read -r key value; do
        case "$key" in state) check="$value" ;; reason) reason="$value" ;; esac
      done < "$checkfile" || echo "$checkfile: read failed" >&2
    fi
    case "$check" in
      checked|enrolled_since) checktext="" ;;
      not_recorded) checktext="no volume list on the ESP" ;;
      list_not_used) checktext="the volume list was refused: ''${reason:-no reason recorded}" ;;
      esp_not_mounted)
        checktext="the initrd did not mount the ESP"
        checknext="NEXT: journalctl -b -g phylactery-esp has the cause; docs/key-slots.md." ;;
      disk_missing)
        checktext="no disk for ''${reason:-a volume}"
        checknext="NEXT: put the disk back and reboot, or replace it: docs/add-mirror-disk.md." ;;
      first_boot_profile) checktext="" ;;
      no_tpm)
        checktext="this machine shows no TPM"
        checknext="NEXT: look at the TPM in the firmware setup; docs/key-slots.md." ;;
      checking) checktext="the check did not finish" ;;
      no_record)
        checktext="the initrd left no record"
        checknext="NEXT: reboot into the present system: this boot's was built before the volumes were checked." ;;
      *) echo "$checkfile has an unknown state '$check'" >&2; check=not_read; checktext="" ;;
    esac

    # What the stage rests on and was not read. The LUKS headers matter only while
    # Secure Boot is enforcing.
    gaps=()

    # shut: volumes the TPM does not open at the next start, though each has its one slot
    # (a new TPM, other Secure Boot keys). Compared only where no state below comes first. While the
    # keys are being replaced the list can be signed with a key that the firmware does not hold any more.
    shut=()
    if [ "$sb" = 1 ] && [ "$setup" = 0 ] && [ ! -e "$rekeydir" ] && [ "$keystate" = gone ] && [ $((''${#unread[@]} + ''${#unbound[@]} + ''${#norecovery[@]} + ''${#extra[@]} + ''${#unplaced[@]})) = 0 ]; then
      case "$check" in
        checked|enrolled_since|first_boot_profile)
          if fits=$(phylactery-volume-list slots "$@"); then
            while read -r name state; do
              [ "$state" = fits ] || shut+=("$name")
            done <<<"$fits"
          else
            echo "phylactery-volume-list slots failed with exit $?" >&2
            gaps+=("the comparison of the TPM slots with the volume list")
          fi ;;
        *) ;;
      esac
    fi
    if [ "''${#unread[@]}" -gt 0 ] && [ "$sb" = 1 ]; then
      if [ "''${#unread[@]}" = 1 ]; then gaps+=("the LUKS header of ''${unread[0]}")
      else gaps+=("the LUKS headers of $(join_and "''${unread[@]}")"); fi
    fi
    [ "$sb" = 1 ] && [ "$check" = not_read ] && gaps+=("the volume check's record $checkfile")
    case "$sb" in not_read|absent) gaps+=("the firmware variable SecureBoot") ;; esac
    case "$setup" in 0|1) ;; *) gaps+=("the firmware variable $setup") ;; esac

    if [ "''${#gaps[@]}" -gt 0 ]; then
      stage="NOT READ: $(join_and "''${gaps[@]}") could not be read; the enrollment state is not known."
      next="NEXT: journalctl -b -u phylactery-console-status (the read error is there)."
    elif [ -e "$rekeydir" ]; then
      # Before every other state: the tool knows its own next step, tpm-enroll among them.
      stage="SECURE BOOT KEYS ARE BEING REPLACED; this is not finished."
      next="NEXT: phylactery-sb-rekey, which goes on with it; docs/sb-rekey.md."
    elif [ "$sb" != 1 ]; then
      if [ "$setup" = 1 ]; then
        stage="BOOT 1 - PROBLEM: Secure Boot keys did NOT enroll (firmware still in setup mode)."
        next="NEXT: journalctl -u secureboot-enroll, then reboot."
      else
        stage="BOOT 1 done: Secure Boot keys enrolled, Secure Boot not enforcing yet."
        next="NEXT: reboot (Ctrl+Alt+Del). If this line comes back, enable Secure Boot in the firmware."
      fi
    elif [ "$setup" = 1 ]; then
      # After phylactery-sb-rekey --undo, when its first run had deleted the platform key.
      stage="NO PLATFORM KEY in the firmware: the next start has Secure Boot off and waits for the recovery passphrase."
      # The unit goes by SetupMode, which a firmware may change at the next start only.
      if [ "$(efivar SetupMode)" = 1 ]; then next="NEXT: systemctl restart secureboot-enroll, then reboot."; else next="NEXT: reboot; that start puts the keys in; then reboot once more."; fi
    elif [ "''${#unbound[@]}" -gt 0 ] || [ "$keystate" = present ]; then
      if [ "''${#unbound[@]}" -gt 0 ]; then
        stage="BOOT 2 - INCOMPLETE: Secure Boot enforcing, but TPM binding did not finish (unbound: ''${unbound[*]}; key file $keystate)."
      else
        stage="BOOT 2 - INCOMPLETE: every volume is TPM-bound, but the first-boot key is still on the ESP."
      fi
      next="NEXT: journalctl -u tpm-auto-enroll."
      # With every volume bound the next boot may already use the TPM; not said here.
      [ "''${#unbound[@]}" -gt 0 ] && [ "$keystate" = present ] && next="$next Still boots via the ESP key until this is fixed."
    elif [ "''${#norecovery[@]}" -gt 0 ]; then
      stage="NO RECOVERY SLOT: only the TPM opens $(join_and "''${norecovery[@]}"); a TPM or board failure loses the data."
      next="NEXT: copy the data off, then re-create the volume (no slot can be added now); docs/key-slots.md."
    elif [ "''${#extra[@]}" -gt 0 ]; then
      stage="EXTRA KEY SLOT: $(join_and "''${extra[@]}"); a key besides the recovery passphrase and the TPM may open it."
      next="NEXT: cryptsetup open --test-passphrase -v $extradev names the recovery passphrase's slot; docs/key-slots.md."
    elif [ "''${#unplaced[@]}" -gt 0 ]; then
      stage="NOT BOUND TO THE DISKS: whoever swaps a disk gets the key of $(join_and "''${unplaced[@]}") from the TPM."
      next="NEXT: tpm-enroll, with the recovery passphrase, then reboot; docs/key-slots.md."
      [ "$check" != no_record ] || next="NEXT: reboot once; then tpm-enroll, with the recovery passphrase; then reboot; docs/key-slots.md."
    elif [ "''${#shut[@]}" -gt 0 ]; then
      stage="THE NEXT START WAITS FOR THE PASSPHRASE: the TPM does not open $(join_and "''${shut[@]}")."
      next="NEXT: tpm-enroll, with the recovery passphrase, then reboot; docs/key-slots.md."
    elif [ "$check" = first_boot_profile ]; then
      stage="TPM BOUND, no first-boot key left; this boot used the first-boot profile, which does not check the volumes."
      next="NEXT: reboot (Ctrl+Alt+Del) - boots the TPM-only profile, which does. After a disk change: tpm-enroll first."
    elif [ "$check" = enrolled_since ]; then
      stage="TPM BOUND AGAIN: every volume is bound; this boot started before that."
      next="NEXT: reboot once (Ctrl+Alt+Del) - that boot checks the volumes."
    elif [ "$check" != checked ]; then
      stage="VOLUMES NOT CHECKED in this boot: $checktext."
      next="$checknext"
    elif [ ! -e "$recordfile" ]; then
      # An install from before #13 left it there; its slots look like any other's.
      stage="NOT SECURED: no record that the recovery passphrase was never on the ESP, where whoever holds the disk can read it."
      next="NEXT: replace the passphrase: docs/key-slots.md, \"An install made before the two keys were separated\"."
    else
      stage="SECURED: Secure Boot enforcing, only the TPM or the recovery passphrase opens a volume, no first-boot key file on the ESP."
      next="Nothing to do."
    fi

    case "$sb" in
      1) sbtext=enforcing; [ "$setup" != 1 ] || sbtext="off from the next start on" ;;
      not_read|absent) sbtext="not read" ;;
      *) sbtext=OFF ;;
    esac
    if [ "''${#unbound[@]}" = 0 ] && [ "''${#unread[@]}" = 0 ]; then
      tpmtext=all
    else
      tpmtext="''${bound[*]:-none}"
      [ "''${#unbound[@]}" -gt 0 ] && tpmtext="$tpmtext; ''${unbound[*]} unbound"
      [ "''${#unread[@]}" -gt 0 ] && tpmtext="$tpmtext; ''${unread[*]} not read"
    fi

    mkdir -p "$(dirname "$issue")"
    {
      echo "== Phylactery: $(cat /proc/sys/kernel/hostname) =="
      echo "$stage"
      echo "$next"
      echo "Secure Boot: $sbtext   profile: $profile   TPM-bound: $tpmtext"
      echo "Read at $(date -u '+%Y-%m-%d %H:%M UTC'). After a change: systemctl restart tpm-unlock-status phylactery-console-status"
      echo "Console login is disabled. SSH: ssh root@''${ip:-<ip>}   (key-only)"
      echo
    } > "$issue"
  '';
}
