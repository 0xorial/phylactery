# The enrollment state above the console login prompt (phylactery-console-status
# in tpm-unlock.nix). A standalone tool so test/console-banner-test.sh can drive
# it with fake firmware variables and a stub cryptsetup (checks.console-banner).
# Usage: phylactery-console-banner NAME=DEVICE...
#   env: EFIVARS_DIR, ISSUE_FILE, KEY_FILE (defaults: the real paths)
# cryptsetup comes from the caller's PATH (the unit's `path`), not runtimeInputs,
# so the test's stub is the one found (phylactery-luks-slots does the same).
{ pkgs, keyFile, luksSlots ? import ./luks-slots.nix { inherit pkgs; } }:

pkgs.writeShellApplication {
  name = "phylactery-console-banner";
  runtimeInputs = with pkgs; [ coreutils gawk gnugrep iproute2 luksSlots ];
  text = ''
    efi="''${EFIVARS_DIR:-/sys/firmware/efi/efivars}"
    issue="''${ISSUE_FILE:-/etc/issue.d/phylactery.issue}"
    keyfile="''${KEY_FILE:-${keyFile}}"

    # efivar NAME: the value byte; empty when the variable is absent; "not_read"
    # when it exists and od fails (od's error and ours go to the journal).
    efivar() {
      local f="$efi/$1-8be4df61-93ca-11d2-aa0d-00e098032b8c" v
      [ -e "$f" ] || return 0
      if v=$(od -An -tu1 -j4 "$f"); then
        printf '%s' "''${v//[[:space:]]/}"
      else
        echo "efivar $f: read failed" >&2
        printf not_read
      fi
    }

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

    sb=$(efivar SecureBoot); setup=$(efivar SetupMode)

    # norecovery, extra: bound volumes whose slots are not exactly recovery + TPM.
    bound=() unbound=() unread=() norecovery=() extra=() extradev="" noredev=""
    for pair in "$@"; do
      name="''${pair%%=*}" dev="''${pair#*=}"
      if line=$(phylactery-luks-slots "$dev"); then
        read -r class tpm other <<<"$line"
        case "$class" in
          recovery_and_tpm) bound+=("$name") ;;
          no_tpm) unbound+=("$name") ;;
          no_recovery) bound+=("$name"); norecovery+=("$name"); noredev="''${noredev:-$dev}" ;;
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

    # What the stage rests on and was not read. SetupMode matters only while
    # Secure Boot is not enforcing, the LUKS headers only once it is.
    gaps=()
    if [ "''${#unread[@]}" -gt 0 ] && [ "$sb" = 1 ]; then
      if [ "''${#unread[@]}" = 1 ]; then gaps+=("the LUKS header of ''${unread[0]}")
      else gaps+=("the LUKS headers of $(join_and "''${unread[@]}")"); fi
    fi
    [ "$sb" = not_read ] && gaps+=("the firmware variable SecureBoot")
    [ "$sb" != 1 ] && [ "$setup" = not_read ] && gaps+=("the firmware variable SetupMode")

    if [ "''${#gaps[@]}" -gt 0 ]; then
      stage="NOT READ: $(join_and "''${gaps[@]}") could not be read; the enrollment state is not known."
      next="NEXT: journalctl -b -u phylactery-console-status (the read error is there)."
    elif [ "$sb" != 1 ]; then
      if [ "$setup" = 1 ]; then
        stage="BOOT 1 - PROBLEM: Secure Boot keys did NOT enroll (firmware still in setup mode)."
        next="NEXT: journalctl -u secureboot-enroll, then reboot."
      else
        stage="BOOT 1 done: Secure Boot keys enrolled, Secure Boot not enforcing yet."
        next="NEXT: reboot (Ctrl+Alt+Del). If this line comes back, enable Secure Boot in the firmware."
      fi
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
      next="NEXT: systemd-cryptenroll --unlock-tpm2-device=auto --password $noredev"
    elif [ "''${#extra[@]}" -gt 0 ]; then
      stage="EXTRA KEY SLOT: $(join_and "''${extra[@]}"); a key besides the recovery passphrase and the TPM may open it."
      next="NEXT: cryptsetup open --test-passphrase -v $extradev names the recovery passphrase's slot; docs/key-slots.md."
    elif [ "$profile" = firstboot ]; then
      stage="BOOT 2 done: TPM bound, first-boot key removed from every volume and wiped."
      next="NEXT: reboot once more (Ctrl+Alt+Del) - boots the clean TPM-only profile."
    else
      stage="SECURED: Secure Boot enforcing, TPM-only unlock, no key on disk."
      next="Nothing to do."
    fi

    case "$sb" in
      1) sbtext=enforcing ;;
      not_read) sbtext="not read" ;;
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
      echo "Console login is disabled. SSH: ssh root@''${ip:-<ip>}   (key-only)"
      echo
    } > "$issue"
  '';
}
