# The volumes a boot may open from the TPM, in their order, and the check of each
# (ticket #12; decisions/2026-12-22-volume-list-signed-on-the-esp.md).
#
# Two tools, built here for modules/tpm-unlock.nix and the tests:
#   check  phylactery-volume-check, in the initrd: decides before the first unlock
#          whether this boot may use the TPM, and checks every volume after its
#          unlock. Bash, with what the initrd has.
#   list   phylactery-volume-list, in the running system: computes the values the
#          check expects, signs them, and says whether the TPM slots fit them.
#
# PCR 15 is zero at power-on. For each volume, in the order of tpm-unlock.order:
#   systemd-cryptsetup extends it with HMAC-SHA256(volume key, "cryptsetup:NAME:UUID")
#     (tpm2-measure-pcr=yes; whatever opened the volume: TPM, key file, passphrase);
#   phylactery-volume-check extends it with "phylactery:volume:N:NAME:MAPPING", where
#     MAPPING is what the kernel maps: cipher, key size, offsets.
# The second one is there because the first is not enough: the LUKS2 header is not
# authenticated, so real key slots with "cipher_null" written over the data's cipher
# open with the real volume key, measure like the real volume, and map plain text of
# whoever wrote it (shown in checks.volume-swap-*). systemd skips its own measurement
# with no more than a debug message when the boot stub did not say that it measures; the
# check then finds PCR 15 where the volume before left it, and says so.
#
# The value after each volume is in the volume list on the ESP:
#   phylactery volume list 1
#   sys-crypt <PCR 15 after it, 64 hex digits>
#   data1-crypt <...>
#   signature <base64, RSA over the lines above with the Secure Boot db key>
# The initrd takes it only with a signature of a certificate in the firmware's db,
# the variable that decides which initrd runs and that PCR 7 records.
#
# A boot is one of two kinds:
#   checked  the list is accepted. Each volume must give its value; the first that
#            does not stops the boot, before the next one is opened and before
#            anything is mounted.
#   sealed   anything else: no list, a refused one, a disk that is not there, the
#            firstboot profile. PCR 15 is extended before the first unlock, so no TPM
#            slot bound to it opens, in the initrd or later; volumes open by key file or
#            passphrase, and nothing compares them. It goes on only with the sealed value
#            read back from the TPM: else a foreign root would find PCR 15 at zero and get
#            the key of every volume (shown in checks.volume-swap-luna, seal-fails and
#            tpm-away). The one boot without the seal is that of a machine whose firmware
#            lists no TPM; one that is listed and does not answer stops every profile.
# Either way a boot has one pass: it reaches the root, or the machine powers off
# (`emergency` below). Whoever could start the initrd's units again would do it with other
# disks, beside the volumes this pass opened (shown in checks.volume-swap-luna, second-pass).
# A missing disk is looked for before the first unlock and not at its turn: sealed only
# then, the volumes before it are open already, and a foreign one after it would be
# mounted beside them unchecked (shown in checks.volume-swap-terra).
# runDir: another folder for test/emergency-text-test.sh.
{ pkgs, runDir ? "/run/phylactery" }:

let
  inherit (pkgs) lib;

  # Extended into PCR 15 before the first unlock of a boot that is not checked.
  sealWord = "phylactery:not-checked";
in
rec {
  listFile = "EFI/phylactery/volumes";       # on the ESP
  stateFile = "${runDir}/volume-check"; # state=... and reason=..., for this boot

  # Usage: phylactery-volume-check start                 before the first unlock
  #        phylactery-volume-check volume N              after the unlock of volume N (from 1)
  #        phylactery-volume-check emergency             the initrd cannot go on: says why, powers off
  #        phylactery-volume-check verify FILE NAME...   is FILE signed and for these volumes?
  #   env (all but verify): VOLUMES "NAME NAME...", DEVICES "PATH PATH..." in the same order,
  #        ESP (mount point), FIRST_BOOT (1 or 0), STOP_SECONDS (from the message to the power-off)
  # The initrd's PATH has no grep, sed or awk; bash and coreutils do the parsing.
  check = pkgs.writeShellApplication {
    name = "phylactery-volume-check";
    text = ''
      pcrs=/sys/class/tpm/tpm0/pcr-sha256
      db=/sys/firmware/efi/efivars/db-d719b2cb-3d3a-4596-a3bc-dad00e67656f
      state_file=${stateFile}
      run="''${state_file%/*}"
      zeros=0000000000000000000000000000000000000000000000000000000000000000

      say() { echo "phylactery: $*" >&2; }

      # What to do, by cause.
      remedy() {
        case "$1" in
          disk)
            say "If you changed or replaced this disk: start the machine with the boot entry whose"
            say "name ends in -firstboot. It asks for the recovery passphrase and compares no volume."
            say "Then run: tpm-enroll --force (docs/key-slots.md)."
            say "If you did not, somebody else did: do not type the passphrase into this machine." ;;
          key)
            say "Start the machine again and type the recovery passphrase, or use the boot entry"
            say "whose name ends in -firstboot. Then run: tpm-enroll --force (docs/key-slots.md)." ;;
          tpm)
            say "Switch the TPM off in the firmware setup: every boot entry then asks for the recovery"
            say "passphrase. Or start the installer stick, which opens the volumes with it."
            say "docs/key-slots.md, \"When the boot stops because of the TPM\"." ;;
          emergency)
            say "An older entry of the boot menu may still start. If none does, start the installer"
            say "stick, which opens the volumes with the recovery passphrase."
            say "docs/key-slots.md, \"When the initrd cannot start the system\"." ;;
          measure)
            say "Start the machine with the boot entry whose name ends in -firstboot and the recovery"
            say "passphrase. The next boot of this entry stops again until this is mended." ;;
          esp)
            say "Remove what is named above from the ESP, from another system or the installer stick."
            say "If you did not put it there, somebody else did: do not type the passphrase into"
            say "this machine before it is gone." ;;
        esac
      }

      # stop_boot REMEDY CAUSE [LINE...]: ends the boot: closes what is open, powers off.
      stop_boot() {
        local v err remedy="$1" waited=0
        # One text on the console, the first: a volume that did not open ends the boot in
        # its check and, through the root's device, in emergency mode. Bounded: if the first
        # was stopped before it powered off, this one does it.
        while [ -e "$run/stopping" ] && [ "$waited" -lt $((STOP_SECONDS + 60)) ]; do sleep 5; waited=$((waited + 5)); done
        : > "$run/stopping"
        say "############################################################"
        say "THE BOOT STOPS HERE. $2"
        shift 2
        for v in "$@"; do say "$v"; done
        remedy "$remedy"
        say "Power off in $STOP_SECONDS seconds."
        say "############################################################"
        for v in $VOLUMES; do
          [ -e "/dev/mapper/$v" ] || [ -e "/dev/disk/by-vdev/$v" ] || continue
          # Bounded: device-mapper waits for udev without a limit of its own.
          err="$(timeout 10 systemd-cryptsetup detach "$v" 2>&1)" || say "closing $v failed (exit $?, 124: not done in 10 s): $err"
        done
        sleep "$STOP_SECONDS"
        systemctl poweroff --force --force || say "systemctl poweroff failed with exit $?"
        echo o > /proc/sysrq-trigger || say "the power-off through sysrq failed"
        # Never return: the units after this one would go on.
        while :; do sleep 60; done
      }

      # hex_sha256 HEX: SHA-256 over the bytes that HEX names.
      hex_sha256() {
        local i out=""
        for ((i = 0; i < ''${#1}; i += 2)); do out+="\\x''${1:i:2}"; done
        out="$(printf '%b' "$out" | sha256sum)"
        printf '%s' "''${out%% *}"
      }

      read_pcr() { local v; v="$(cat "$pcrs/$1")" || return 1; printf '%s' "''${v,,}"; }

      # extend WORD: extends PCR 15 with SHA-256(WORD) and checks that it moved as
      # asked; exit 1 with the cause in $why. SYSTEMD_FORCE_MEASURE: without it
      # systemd-pcrextend does nothing, with exit 0, when the boot stub did not say that
      # it measures. --bank: without it, it extends every active bank, and none when the
      # firmware runs one that systemd does not know (SM3).
      extend() {
        local before after word want
        before="$(read_pcr 15)" || { why="PCR 15 could not be read before it was extended."; return 1; }
        SYSTEMD_FORCE_MEASURE=1 systemd-pcrextend --bank=sha256 --pcr=15 "$1" \
          || { why="systemd-pcrextend failed to extend PCR 15."; return 1; }
        word="$(printf '%s' "$1" | sha256sum)"
        want="$(hex_sha256 "$before''${word%% *}")"
        after="$(read_pcr 15)" || { why="PCR 15 could not be read after it was extended."; return 1; }
        [ "$after" = "$want" ] || { why="PCR 15 did not take the value it was extended to (expected $want, found $after)."; return 1; }
      }

      set_state() {
        printf 'state=%s\nreason=%s\n' "$1" "$2" > "$state_file"
        say "volume check: $1''${2:+ ($2)}"
      }

      # unchecked STATE REASON: set_state for a boot that compares no volume.
      unchecked() {
        set_state "$1" "$2"
        say "THIS BOOT DOES NOT CHECK ITS VOLUMES: $VOLUMES. If one was swapped, a passphrase"
        say "typed now goes to whoever did it. Type it only if you know why this boot asks for it."
      }

      # mapping NAME: what the kernel maps, without the device, the length and the flags
      # that do not change what is read (phylactery-volume-list computes the same from
      # the header). One "START TARGET CIPHER KEYBYTES IVOFFSET OFFSET [OPTION...]" per line.
      mapping() {
        local out line k opt text=""
        local -a f
        out="$(dmsetup table "$1")" || return 1
        while IFS= read -r line; do
          read -ra f <<<"$line"
          if [ "''${f[2]:-}" != crypt ]; then text+="''${text:+;}$line"; continue; fi
          k="''${f[4]}"
          case "$k" in
            :*) k="''${k#:}"; k="''${k%%:*}" ;;
            -|0) k=0 ;;
            *) k=$((''${#k} / 2)) ;;
          esac
          text+="''${text:+;}''${f[0]} crypt ''${f[3]} $k ''${f[5]} ''${f[7]}"
          for opt in "''${f[@]:9}"; do
            case "$opt" in
              allow_discards|same_cpu_crypt|submit_from_crypt_cpus|no_read_workqueue|no_write_workqueue|high_priority) ;;
              *) text+=" $opt" ;;
            esac
          done
        done <<<"$out"
        printf '%s' "$text"
      }

      u32() { od -An -tu4 -j"$2" -N4 "$1" | tr -d '[:space:]'; }

      # signed_by_db BODY SIGNATURE DIR: is SIGNATURE one of a certificate in the
      # firmware's db? db is a chain of EFI_SIGNATURE_LIST: type (16), list size,
      # header size, entry size (4 each), header, entries of owner (16) + certificate.
      signed_by_db() {
        local d="$3/db" size off=4 type list header entry pos end out odd=""
        [ -e "$db" ] || { echo "the firmware has no variable db"; return 1; }
        cat "$db" > "$d" || { echo "the firmware's db was not read"; return 1; }
        size="$(stat -c %s "$d")"
        while [ $((off + 28)) -le "$size" ]; do
          type="$(od -An -tx1 -j"$off" -N16 "$d" | tr -d '[:space:]')"
          list="$(u32 "$d" $((off + 16)))"; header="$(u32 "$d" $((off + 20)))"; entry="$(u32 "$d" $((off + 24)))"
          if [ -z "$list" ] || [ -z "$header" ] || [ -z "$entry" ] || [ "$list" -lt 28 ] || [ "$entry" -lt 17 ] || [ $((off + list)) -gt "$size" ]; then
            echo "the firmware's db was not understood at byte $off"; return 1
          fi
          end=$((off + list)); pos=$((off + 28 + header))
          # EFI_CERT_X509_GUID
          while [ "$type" = a159c0a5e494a74a87b5ab155c2bf072 ] && [ $((pos + entry)) -le "$end" ]; do
            tail -c +$((pos + 17)) "$d" | head -c $((entry - 16)) > "$3/cert"
            if out="$(openssl x509 -inform DER -in "$3/cert" -noout -pubkey 2>&1)"; then
              printf '%s\n' "$out" > "$3/pub"
              if out="$(openssl dgst -sha256 -verify "$3/pub" -signature "$2" "$1" 2>&1)"; then return 0; fi
              case "$out" in
                *"Verification failure"*) ;;   # openssl's answer for a signature of somebody else
                *) odd="$out" ;;
              esac
            else
              say "a certificate in db was not read: $out"
            fi
            pos=$((pos + entry))
          done
          off=$end
        done
        if [ -n "$odd" ]; then echo "its signature was not checked, openssl failed: ''${odd//$'\n'/; }"
        else echo "no certificate in the firmware's db signed it"; fi
        return 1
      }

      # accept_list FILE NAME...: copies the "NAME VALUE" lines to $run/volumes, or
      # prints why not. Works on a copy, so what is checked is what is used.
      accept_list() {
        local file="$1" dir line why names="" name value rest
        local -a body=()
        shift
        dir="$(mktemp -d "$run/list.XXXXXX")" || { echo "no temporary directory under $run"; return 1; }
        head -c 65536 "$file" > "$dir/list" || { echo "$file was not read"; return 1; }
        while IFS= read -r line; do
          case "$line" in
            "signature "*) break ;;
            *) body+=("$line") ;;
          esac
          line=""
        done < "$dir/list"
        [ -n "$line" ] && [ "''${#body[@]}" -gt 1 ] || { echo "it has no signature line"; return 1; }
        printf '%s\n' "''${body[@]}" > "$dir/body" || { echo "$dir/body was not written"; return 1; }
        base64 -d <<<"''${line#signature }" > "$dir/sig" || { echo "its signature is not base64"; return 1; }
        why="$(signed_by_db "$dir/body" "$dir/sig" "$dir")" || { echo "$why"; return 1; }
        [ "''${body[0]}" = "phylactery volume list 1" ] || { echo "its first line is '""''${body[0]}'"; return 1; }
        : > "$dir/volumes" || { echo "$dir/volumes was not written"; return 1; }
        for line in "''${body[@]:1}"; do
          read -r name value rest <<<"$line"
          if [ -n "$rest" ] || [ "''${#value}" != 64 ]; then echo "its line '$line' was not understood"; return 1; fi
          names+="''${names:+ }$name"
          echo "$name $value" >> "$dir/volumes" || { echo "$dir/volumes was not written"; return 1; }
        done
        [ "$names" = "$*" ] || { echo "it is for the volumes $names, this system opens $*"; return 1; }
        mv "$dir/volumes" "$run/volumes" || { echo "$run/volumes was not written"; return 1; }
        rm -r "$dir"
      }

      mkdir -p "$run"
      case "''${1:-}" in
        start)
          list="$ESP/${listFile}"
          if [ ! -e "$pcrs/15" ]; then
            if [ -e /dev/tpmrm0 ]; then
              stop_boot tpm "The TPM has no SHA-256 PCRs, and the key slots are bound to those." "Switch its SHA-256 PCR bank on in the firmware setup."
            elif [ -e /sys/firmware/acpi/tables/TPM2 ]; then
              stop_boot tpm "The firmware lists a TPM, and Linux has no working device for it."
            fi
            unchecked no_tpm ""
            exit 0
          fi

          # Loaded by the boot stub beside the signed image, unsigned. Before any prompt:
          # systemd.import_credentials=no keeps them out of the system (tpm-unlock.nix),
          # and the TPM's slots do not open with them.
          beside=""
          for n in 12 13; do
            now="$(read_pcr "$n")" || stop_boot tpm "PCR $n could not be read."
            [ "$now" = "$zeros" ] || beside+="''${beside:+ and }$n"
          done
          if [ -n "$beside" ]; then
            lines=()
            for f in "$ESP"/loader/credentials/*.cred "$ESP"/EFI/Linux/*.efi.extra/*.cred "$ESP"/EFI/Linux/*.efi.extra/*.raw; do
              [ ! -e "$f" ] || lines+=("on the ESP: ''${f#"$ESP/"}")
            done
            [ "''${#lines[@]}" -gt 0 ] || lines=("No *.cred or *.raw is in loader/credentials or EFI/Linux/<image>.efi.extra on the ESP:" \
              "a loader entry (loader/entries/*.conf) or the boot menu changed the command line.")
            stop_boot esp "Something was loaded beside the signed system: PCR $beside not zero." "''${lines[@]}"
          fi

          now="$(read_pcr 15)" || stop_boot tpm "PCR 15 could not be read."
          missing="" reason=""
          # shellcheck disable=SC2086  # one word per volume
          set -- $DEVICES
          for name in $VOLUMES; do
            [ -e "$1" ] || missing+="''${missing:+, }$name, $1"
            shift
          done
          [ -z "$missing" ] || say "NO DISK for: $missing"
          # shellcheck disable=SC2086
          if [ "$FIRST_BOOT" = 1 ]; then state=first_boot_profile
          elif [ -n "$missing" ]; then state=disk_missing reason="$missing"
          elif [ ! -d "$ESP/EFI" ]; then state=esp_not_mounted
          elif [ ! -e "$list" ]; then state=not_recorded
          elif [ "$now" != "$zeros" ]; then state=list_not_used reason="PCR 15 was not zero before the first volume (kexec?)"
          elif ! reason="$(accept_list "$list" $VOLUMES)"; then state=list_not_used
          else set_state checking ""; exit 0
          fi
          extend ${sealWord} || stop_boot tpm "$why"
          unchecked "$state" "$reason"
          ;;

        volume)
          n="$2"
          # shellcheck disable=SC2086
          set -- $DEVICES
          dev="''${!n}"
          # shellcheck disable=SC2086
          set -- $VOLUMES
          name="''${!n}"
          this="Volume $n of $#, $name,"
          state=""
          while IFS='=' read -r key value; do [ "$key" = state ] && state="$value"; done < "$state_file"
          case "$state" in
            checking) ;;
            first_boot_profile|not_recorded|esp_not_mounted|list_not_used|disk_missing|no_tpm)
              # Behind the seal PCR 15 is never zero again, but by a reset of the TPM.
              if [ "$state" = no_tpm ]; then
                if [ -e "$pcrs/15" ] || [ -e /dev/tpmrm0 ]; then stop_boot tpm "A TPM appeared after this boot was found to have none."; fi
              else
                found="$(read_pcr 15)" || stop_boot tpm "PCR 15 could not be read at volume $n of $#, $name."
                [ "$found" != "$zeros" ] || stop_boot tpm "PCR 15 is zero at volume $n of $#, $name, in a boot that is not checked."
              fi
              if [ -e "/dev/disk/by-vdev/$name" ]; then say "volume $n of $#, $name: open, NOT CHECKED ($state)"
              else say "volume $n of $#, $name: not open"; fi
              exit 0 ;;
            *) stop_boot tpm "$state_file has the state '$state' at volume $n, $name." ;;
          esac

          want="" before="$zeros"   # before: PCR 15 as the volume before this one left it
          while read -r key value; do
            if [ "$key" = "$name" ]; then want="$value"; break; fi
            before="$value"
          done < "$run/volumes"
          # by-vdev: the link only an opened LUKS volume of this name gets (tpm-unlock.nix).
          if [ ! -e "/dev/disk/by-vdev/$name" ]; then
            if [ ! -e "$dev" ]; then stop_boot disk "$this was not opened: $dev is gone."; fi
            magic="$(head -c 4 "$dev" | od -An -tx1 | tr -d '[:space:]')" || stop_boot disk "$this was not opened, and $dev cannot be read."
            [ "$magic" = 4c554b53 ] || stop_boot disk "$this has no LUKS header: it is not the one this machine was enrolled with."
            stop_boot key "$this was not opened: neither the TPM nor a passphrase fitted (journal of systemd-cryptsetup@)."
          fi
          found="$(read_pcr 15)" || stop_boot tpm "PCR 15 could not be read after volume $n of $#, $name."
          [ "$found" != "$before" ] || stop_boot measure "$this was opened, and systemd did not measure it into PCR 15." \
            "It does so only when the boot stub says that it measures (EFI variable StubPcrKernelImage)."
          map="$(mapping "$name")" || stop_boot disk "The mapping of volume $n of $#, $name, was not read."
          extend "phylactery:volume:$n:$name:$map" || stop_boot tpm "$why"
          found="$(read_pcr 15)" || stop_boot tpm "PCR 15 could not be read after volume $n of $#, $name."
          if [ "$found" != "$want" ]; then
            stop_boot disk "$this is not the one this machine was enrolled with." \
              "PCR 15 expected $want" "PCR 15 found    $found" "mapped as: $map"
          fi
          say "volume $n of $#, $name: as enrolled"
          if [ "$n" = "$#" ]; then set_state checked ""; fi
          ;;

        emergency)
          lines=()
          # add_journal ARGUMENT...: these lines of the journal; 1 when there are none.
          add_journal() {
            local out line rc=0
            out="$(journalctl -b -q -o cat --no-pager "$@" 2>&1)" || rc=$?
            [ "$rc" = 0 ] || out+="''${out:+ }(journalctl $*: exit $rc)"
            [ -n "$out" ] || return 1
            while IFS= read -r line; do lines+=("  $line"); done <<<"$out"
          }
          if failed="$(systemctl list-units --state=failed --plain --no-legend 2>&1)"; then
            while read -r unit _; do
              [ -n "$unit" ] || continue
              # What the unit wrote has the cause. -u adds systemd's lines about it, which come
              # last: "exited, code=...", "Failed with result ...", "Failed to start ...".
              lines+=("$unit failed. The last lines it wrote:")
              if ! add_journal _SYSTEMD_UNIT="$unit" -n 8; then
                lines[-1]="$unit failed and wrote nothing. What systemd says about it:"
                add_journal -u "$unit" -n 8 || lines+=("  nothing")
              fi
            done <<<"$failed"
            # A file system or a disk that cannot be read is named by the kernel only.
            if [ "''${#lines[@]}" -gt 0 ]; then
              lines+=("The last errors of the kernel:")
              add_journal -k -p err -n 3 || lines+=("  none")
            fi
          else
            lines+=("systemctl list-units failed: $failed")
          fi
          if [ "''${#lines[@]}" = 0 ]; then   # a device that did not come is no failed unit
            lines+=("The last 5 errors in the journal:")
            add_journal -p err -n 5 || lines+=("  none")
          fi
          stop_boot emergency "The initrd could not start the system." "''${lines[@]}"
          ;;

        verify)
          file="$2"; shift 2
          run="$(mktemp -d)"
          rc=0
          accept_list "$file" "$@" || rc=$?
          rm -r "$run"
          exit "$rc"
          ;;

        *) echo "usage: phylactery-volume-check start | volume N | emergency | verify FILE NAME..." >&2; exit 2 ;;
      esac
    '';
  };

  # Usage: phylactery-volume-list write --key-file FILE NAME=DEVICE...
  #          FILE opens every volume. Writes and signs the list; prints one
  #          "NAME DEVICE PCRS" line per volume, PCRS for systemd-cryptenroll --tpm2-pcrs.
  #        phylactery-volume-list slots NAME=DEVICE...
  #          one line per volume, "NAME STATE": does its TPM slot open at its place in a
  #          boot with this list, this TPM and the present PCR 7? fits; other_tpm: sealed
  #          by another TPM; other: another policy; none: no TPM slot. Exit 1 without a
  #          list that the initrd would accept.
  #   env: ESP (default: the mount point of /boot), SIGN_KEY (the db key, PEM)
  list = pkgs.writeShellApplication {
    name = "phylactery-volume-list";
    runtimeInputs = [ check pkgs.python3 pkgs.cryptsetup pkgs.openssl pkgs.lvm2.bin pkgs.tpm2-tools pkgs.coreutils ];
    text = ''exec python3 -I ${./volume-list.py} "$@"'';
  };

  # What the check needs in the initrd's /bin besides bash and coreutils.
  initrdBin = systemd: {
    dmsetup = "${lib.getBin pkgs.lvm2}/bin/dmsetup";
    openssl = "${lib.getBin pkgs.openssl}/bin/openssl";
    systemd-pcrextend = "${systemd}/lib/systemd/systemd-pcrextend";
    phylactery-volume-check = lib.getExe check;
  };
}
