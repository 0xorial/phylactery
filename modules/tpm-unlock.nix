# Declarative TPM-based LUKS unlock with unattended first boot + auto-enrollment.
#
# Two boot profiles, because `keyFile=` in a crypttab entry breaks
# systemd-cryptsetup's TPM2 unseal (it returns "Invalid argument" whenever a key
# file is configured alongside tpm2-device=auto, even after the file is deleted -
# verified by isolation in test/secure-boot.nix). So the key-file profile can
# only ever be used BEFORE the TPM is bound; the steady state must be clean.
#
#   * Default profile (steady state): a CLEAN crypttab - tpm2-device=auto, no key
#     file. The TPM releases each key under PCR 7 (Secure Boot state) and PCR 15 (the
#     volumes opened before it).
#   * `firstboot` specialisation: the default profile PLUS the ESP key file and an
#     initrd ESP mount, so the very first boots unlock unattended before any TPM
#     token exists. The installer selects this entry as the boot default.
#
# Boot story (no human ever types a password on a healthy machine):
#   * Install creates two secrets, each with its own key slot on every volume: the
#     first-boot key, a plain file on the unencrypted ESP, and the recovery
#     passphrase, printed once and stored nowhere. It makes the `firstboot` entry
#     the boot default.
#   * First boots: the firstboot initrd mounts the ESP read-only and unlocks with
#     the key file - fully unattended.
#   * Once Secure Boot is enforcing, tpm-auto-enroll signs the list of volumes, gives
#     every volume a TPM slot, clears the firstboot boot-entry override so the next boot uses the
#     clean default profile, REMOVES the first-boot key's slot from every volume,
#     and overwrites and deletes the key file.
#   * What stays on each volume: the recovery slot and the TPM slot.
#
# The key file lives only on the ESP (never in the Nix store or the signed UKI,
# where boot.initrd.secrets would bake it; also unsupported by lanzaboote). A file
# deleted from FAT can be read back from the raw device, so what retires the key is
# the removal of its slot: a copy of the file opens nothing afterwards (#13).
# docs/key-slots.md: the slots, the order of the steps, what each state means.
#
# Which volumes (#12): PCR 7 says which boot chain runs, not whose disk it reads. So the
# initrd checks each volume after its unlock against a signed list and stops the boot at
# the first that is not the enrolled one; modules/volume-check.nix has the scheme. What
# else the signed system would take from whoever holds the machine is shut below: LVM
# volumes, partitions found by their type, credentials.
{ config, lib, pkgs, utils, ... }:

let
  cfg = config.tpm-unlock;

  # Where the initrd mounts the ESP to read the first-boot key, and the file's
  # basename (the same file is at cfg.firstBootKeyFile once /boot is mounted).
  keyMount = "/firstboot-key";
  keyName = baseNameOf cfg.firstBootKeyFile;
  initrdKeyFile = "${keyMount}/${keyName}";

  luksSlots = import ./luks-slots.nix { inherit pkgs; };
  volumeCheck = import ./volume-check.nix { inherit pkgs; };

  # The volumes in the order the initrd opens them, as NAME=DEVICE arguments.
  deviceArgs = lib.concatMapStringsSep " " (name: "${name}=${cfg.devices.${name}}") cfg.order;

  # Shared by tpm-auto-enroll and tpm-enroll.
  bindLib = ''
      # Read the canonical EFI SecureBoot variable directly (1 = enforcing).
      # Parsing sbctl/bootctl human output is fragile; the efivar is not.
      secure_boot_enabled() {
        local var=/sys/firmware/efi/efivars/SecureBoot-8be4df61-93ca-11d2-aa0d-00e098032b8c
        [ -e "$var" ] || return 1
        # A read error goes to the journal; the variable then counts as not enforcing.
        [ "$(od -An -tu1 -j4 "$var" | tr -d '[:space:]')" = "1" ]
      }

      # A second run (an operator's, next to the unit's) would act on slots that the
      # first one is about to change.
      take_lock() {
        exec 9>/run/lock/tpm-auto-enroll.lock
        flock -n 9 && return 0
        echo "Another tpm-auto-enroll or tpm-enroll holds /run/lock/tpm-auto-enroll.lock; this run did nothing." >&2
        exit 1
      }

      force=0
      problems=()
      problem() { echo "$1" >&2; problems+=("$1"); }
      # Ends the run when a volume had a problem; the summary is the last line.
      stop_on_problems() {
        [ "''${#problems[@]}" -gt 0 ] || return 0
        local all; all="$(printf '%s; ' "''${problems[@]}")"
        echo "FAILED, $1: ''${all%; }" >&2
        exit 1
      }

      # bind_volumes KEYFILE NAME=DEVICE...: KEYFILE opens every volume. Signs the volume
      # list, then gives every volume whose TPM slot does not fit it a new one; with
      # force=1 every volume.
      # Power lost in between: with the list there, a slot under PCR 7 alone still opens
      # (its volume is checked like any other), and a new slot opens at its place; so a
      # box that booted unattended before still does.
      # --tpm2-pcrlock= (empty) disables systemd's automatic pcrlock policy:
      # since v256 cryptenroll auto-binds to /var/lib/systemd/pcrlock.json if it
      # exists, but that file is not in the initrd, so the volume would fail to
      # unseal at boot (Invalid argument) even though the PCRs match.
      # --wipe-slot=tpm2 beside --tpm2-device removes the old TPM slots after the new one
      # is written.
      bind_volumes() {
        local key="$1" rows fits name dev pcrs state wipe
        shift
        rows="$(phylactery-volume-list write --key-file "$key" "$@")" \
          || { problem "the volume list was not written (its error is above)"; return 0; }
        fits="$(phylactery-volume-list slots "$@")" \
          || { problem "the TPM slots were not compared with the volume list (the error is above)"; return 0; }
        while read -r name dev pcrs; do
          state="$(sed -n "s/^$name //p" <<<"$fits")"
          wipe=()
          case "$state" in
            fits|other_tpm)
              if [ "$state" = fits ] && [ "$force" = 0 ]; then continue; fi
              # cryptenroll does nothing where a slot has the same policy, whichever TPM
              # sealed it. So it goes first; KEYFILE opens the volume meanwhile.
              if ! systemd-cryptenroll --wipe-slot=tpm2 "$dev" </dev/null; then
                problem "$name: the TPM slot of $dev was not removed (the error of systemd-cryptenroll is above)"
                continue
              fi ;;
            none) ;;
            *) wipe=(--wipe-slot=tpm2) ;;
          esac
          echo "==> Binding $name ($dev) to the TPM (PCRs $pcrs)"
          systemd-cryptenroll --tpm2-device=auto --tpm2-pcrlock= "''${wipe[@]}" \
            --tpm2-pcrs="$pcrs" --unlock-key-file="$key" "$dev" </dev/null \
            || problem "$name: systemd-cryptenroll on $dev failed (its error is above)"
        done <<<"$rows"
      }

      # slots_fit NAME=DEVICE...: a problem for every volume whose TPM slot would not
      # open at its place in the next boot.
      slots_fit() {
        local fits name state
        fits="$(phylactery-volume-list slots "$@")" \
          || { problem "the TPM slots were not compared with the volume list (the error is above)"; return 0; }
        while read -r name state; do
          [ "$state" = fits ] || problem "$name: its TPM slot does not open at its place in the next boot ($state)"
        done <<<"$fits"
      }
  '';

  # First-boot enrollment state machine, as a standalone (testable) tool.
  # Usage: tpm-auto-enroll NAME=DEVICE [NAME=DEVICE...], in the order of the unlocks
  #   env: KEY_FILE (default cfg.firstBootKeyFile), ESP (default its folder),
  #        SIGN_KEY (default cfg.signKeyFile)
  # Exit 0: nothing left to do, or waiting for Secure Boot to enforce (boot 1).
  # Exit 1: something failed; the last line of output names it (the status
  # document shows the unit's last journal line).
  #
  # ORDER OF THE STEPS (#13). Each step starts only after the one before it is
  # finished on EVERY volume, and a run that finds the work half done resumes it.
  # The recovery passphrase opens every volume at every point below.
  #   1. bind    the signed volume list, and a TPM slot on every volume that fits it.
  #              Only when every volume has a slot besides the first-boot key's: the
  #              recovery slot.
  #   2. check   every volume holds a TPM slot that fits the list and a recovery
  #              slot, or stop here with nothing removed.
  #   3. switch  the boot default from the firstboot profile to the clean one.
  #   4. remove  the first-boot key's slot from every volume.
  #   5. wipe    overwrite the key file, delete it, trim the ESP.
  # Power lost
  #   during 1 or 2: the firstboot profile boots; its key file still opens every
  #     volume, TPM slot or not (systemd-cryptsetup fails on the TPM first, then
  #     uses the key file). The next run binds the rest.
  #   after 3, during 4: the clean profile boots; every volume has its TPM slot.
  #     Before 3 this would be a boot whose key file no longer opens the volumes
  #     already done, i.e. a passphrase prompt: hence 3 before 4. The key file is
  #     still there, so the next run removes the remaining slots.
  #   during 5: the key opens nothing any more. The next run finds the file, whole
  #     or overwritten, no slot for it, and wipes it.
  # An interrupted systemd-cryptenroll can leave a slot without a token, whose key
  # nobody has. It never passes for the recovery slot, because the recovery slot
  # was checked before that enrollment began; it ends as an extra slot, which
  # tpm-unlock-status, the banner and the status document report.
  # Step 2 does not unseal: no TPM slot opens once the initrd has extended PCR 15 (#12).
  # It computes the slot's policy from the list and compares (phylactery-volume-list).
  tpmAutoEnroll = pkgs.writeShellApplication {
    name = "tpm-auto-enroll";
    runtimeInputs = with pkgs; [ cryptsetup systemd coreutils util-linux gnugrep gnused luksSlots volumeCheck.check volumeCheck.list ];
    text = bindLib + ''
      key_file="''${KEY_FILE:-''${PASS_FILE:-${cfg.firstBootKeyFile}}}"
      export ESP="''${ESP:-$(dirname "$key_file")}" SIGN_KEY="''${SIGN_KEY:-${cfg.signKeyFile}}"
      export LC_ALL=C   # cryptsetup's "Key slot N unlocked." is parsed below
      # tpm-enroll wants a boot whose initrd measured the volumes (volume-list.py).
      reboot_first=""
      [ -e ${volumeCheck.stateFile} ] || reboot_first="reboot once into this system, then "

      # read_slots DEVICE: sets class, tpm, other (phylactery-luks-slots).
      read_slots() {
        local line
        line="$(phylactery-luks-slots "$1")" || return 1
        read -r class tpm other <<<"$line"
      }

      # key_slot DEVICE: sets slot to the number of the slot the key file opens,
      # "" when it opens none. cryptsetup exits 2 for "no key available with this
      # passphrase", which is an answer; anything else is an error.
      key_slot() {
        local out rc=0
        slot=""
        [ -s "$key_file" ] || return 0   # emptied by an interrupted wipe: opens nothing
        out="$(cryptsetup open --test-passphrase --verbose --key-file "$key_file" "$1" 2>&1)" || rc=$?
        case "$rc" in
          0)
            slot="$(sed -n 's/^Key slot \([0-9][0-9]*\) unlocked\.$/\1/p' <<<"$out")"
            [ -n "$slot" ] || { echo "cryptsetup opened $1 with $key_file but named no slot: $out" >&2; return 1; } ;;
          2) ;;
          *) echo "cryptsetup open --test-passphrase --key-file $key_file $1: exit $rc: $out" >&2; return 1 ;;
        esac
      }

      # besides LIST SLOT: the comma-separated slots of LIST without SLOT, "" = none.
      besides() {
        local out="" x
        local -a slots
        IFS=, read -ra slots <<<"$1"
        for x in "''${slots[@]}"; do
          if [ "$x" != - ] && [ "$x" != "$2" ]; then out="$out''${out:+,}$x"; fi
        done
        printf '%s' "$out"
      }

      if [ "$#" -eq 0 ]; then
        echo "usage: tpm-auto-enroll NAME=DEVICE [NAME=DEVICE...]" >&2
        exit 2
      fi
      if [ ! -e /dev/tpm0 ] && [ ! -e /dev/tpmrm0 ]; then
        echo "No TPM device found; skipping."
        exit 0
      fi

      take_lock

      # ---- 1. bind ----
      unbound=()
      for pair in "$@"; do
        name="''${pair%%=*}"
        dev="''${pair#*=}"
        if ! read_slots "$dev"; then
          problem "$name: the LUKS header of $dev was not read"
        elif [ "$class" = no_tpm ] || [ "$class" = not_in_order ]; then
          unbound+=("$name $class")
        fi
      done
      stop_on_problems "no key slot was changed"
      # Every volume has a TPM slot and the key is still there: a run was interrupted.
      if [ "''${#unbound[@]}" = 0 ] && [ -f "$key_file" ]; then
        if fits="$(phylactery-volume-list slots "$@")"; then
          while read -r name state; do
            [ "$state" = fits ] || unbound+=("$name does_not_fit_the_volume_list")
          done <<<"$fits"
        else
          unbound+=("volumes without_a_usable_list")   # the error is above
        fi
      fi

      if [ "''${#unbound[@]}" -gt 0 ]; then
        # Gate on Secure Boot: PCR7 only reflects a trusted boot chain once SB is
        # enforcing. Binding with SB off would let the key be released on an
        # untrusted boot, defeating the point - so keep the key file and wait.
        if ! secure_boot_enabled; then
          echo "Secure Boot is disabled - not enrolling yet: ''${unbound[*]} (keeping $key_file)."
          echo "Enable Secure Boot in the firmware, then reboot to finish enrollment."
          exit 0
        fi
        if [ ! -f "$key_file" ]; then
          for x in "''${unbound[@]}"; do
            if [ "''${x#* }" = no_tpm ]; then
              problem "''${x% *}: no TPM slot, and no key file at $key_file to enroll one with; run tpm-enroll with the recovery passphrase"
            else
              echo "''${x% *}: its TPM slot is not bound to the volumes opened before it (an install from before #12): ''${reboot_first}run tpm-enroll with the recovery passphrase, then reboot"
            fi
          done
          stop_on_problems "not every volume is bound to the TPM"
          exit 0
        fi
        for pair in "$@"; do
          name="''${pair%%=*}"
          dev="''${pair#*=}"
          if ! read_slots "$dev" || ! key_slot "$dev"; then
            problem "$name: $key_file could not be tried on $dev"
          elif [ -z "$slot" ]; then
            problem "$name: $key_file opens no slot of $dev; run tpm-enroll with the recovery passphrase"
          elif [ -z "$(besides "$other" "$slot")" ]; then
            problem "$name: the first-boot key's slot $slot is the only slot of $dev, there is no recovery slot; add one, then restart tpm-auto-enroll: cryptsetup luksAddKey --key-file $key_file $dev"
          fi
        done
        stop_on_problems "nothing was bound to the TPM; no key slot was removed"
        bind_volumes "$key_file" "$@"
        stop_on_problems "not every volume is bound to the TPM; no first-boot slot was removed"
      fi
      if [ ! -f "$key_file" ]; then
        exit 0
      fi

      # ---- 2. check ----
      for pair in "$@"; do
        name="''${pair%%=*}"
        dev="''${pair#*=}"
        if ! read_slots "$dev" || ! key_slot "$dev"; then
          problem "$name: the key slots of $dev were not read"
        elif [ "$tpm" = - ]; then
          problem "$name: no TPM slot on $dev after binding"
        elif [ -z "$(besides "$other" "$slot")" ]; then
          problem "$name: no recovery slot on $dev (TPM slot $tpm, first-boot key slot ''${slot:-none}); add one, then restart tpm-auto-enroll: cryptsetup luksAddKey --key-file $key_file $dev"
        fi
      done
      slots_fit "$@"
      stop_on_problems "the first-boot key stays in place; no key slot was removed"

      # ---- 3. switch ----
      # Leave the first-boot profile behind: clear the boot-entry override so the
      # next boot uses the clean default profile (a key file in the crypttab keeps
      # the TPM from being used). Prefer removing the override entirely so later
      # nixos-rebuilds aren't pinned to a stale generation; fall back to pinning
      # the newest clean (non-specialisation) entry if that is rejected.
      if ! err="$(bootctl set-default "" 2>&1)"; then
        echo "bootctl set-default \"\" failed: $err" >&2
        echo "Falling back to pinning the newest clean generation entry." >&2
        # Glob (not ls|grep) the generation entries, drop specialisations, and
        # version-sort to pick the newest clean profile.
        base="$(printf '%s\n' /boot/loader/entries/nixos-generation-*.conf \
          | grep -v -- '-specialisation-' | sort -V | tail -n1)"
        base="''${base##*/}"
        case "$base" in
          nixos-generation-[0-9]*.conf)
            bootctl set-default "$base" \
              || problem "bootctl set-default $base failed (its error is above): the firstboot entry stays the boot default" ;;
          *)
            # lanzaboote installs UKIs under /boot/EFI/Linux, not .conf entries.
            problem "bootctl set-default \"\" failed ($err) and there is no clean entry under /boot/loader/entries to pin (glob gave '$base'): the firstboot entry stays the boot default" ;;
        esac
        stop_on_problems "every volume is bound; the first-boot key and its slots stay, so the next boot is still unattended"
        echo "Boot default pinned to $base."
      fi

      # ---- 4. remove ----
      for pair in "$@"; do
        name="''${pair%%=*}"
        dev="''${pair#*=}"
        if ! key_slot "$dev"; then
          problem "$name: $key_file could not be tried on $dev"
          continue
        fi
        if [ -z "$slot" ]; then
          continue   # removed by a run that was interrupted
        fi
        echo "==> Removing the first-boot key's slot $slot from $name ($dev)"
        if ! cryptsetup luksRemoveKey --batch-mode "$dev" "$key_file"; then
          problem "$name: cryptsetup luksRemoveKey $dev $key_file failed (its error is above)"
        elif ! key_slot "$dev"; then
          problem "$name: $key_file could not be tried on $dev after its slot was removed"
        elif [ -n "$slot" ]; then
          problem "$name: $key_file still opens slot $slot of $dev"
        fi
      done
      stop_on_problems "every volume is bound; $key_file is kept so that a restart of tpm-auto-enroll can finish"

      # ---- 5. wipe ----
      # FAT writes in place, so the zeros land on the key's own cluster; the trim
      # is for what a flash device kept elsewhere. Neither is what protects the
      # volumes: the key opens nothing since step 4. So a failed trim is a warning.
      size="$(stat -c %s "$key_file")"
      if [ "$size" -gt 0 ]; then
        dd if=/dev/zero of="$key_file" bs="$size" count=1 conv=notrunc,fsync status=none
      fi
      esp="$(findmnt -n -o TARGET --target "$key_file")"
      rm "$key_file"
      sync -f "$esp"
      trimmed="$esp trimmed"
      if ! err="$(fstrim "$esp" 2>&1)"; then
        echo "WARNING: fstrim $esp failed: $err" >&2
        trimmed="$esp NOT trimmed ($err)"
      fi
      echo "First-boot key retired: its slot removed from every volume, $key_file overwritten and deleted, $trimmed."
    '';
  };

  # By hand, with the recovery passphrase: binds the volumes again after a disk, a
  # volume, the firmware's keys or the order changed, and on an install from before #12
  # after one boot of this system (volume-list.py, need_a_measured_boot).
  # Usage: tpm-enroll [--force] [NAME=DEVICE...]   (default: the configured volumes; the
  #   arguments are for a system that configures none)
  #   --force: a new TPM slot on every volume, also where the present one fits
  #   env: RECOVERY_KEY_FILE (instead of the prompt), ESP, SIGN_KEY
  # Nothing is changed before the passphrase has opened every volume.
  tpmEnroll = pkgs.writeShellApplication {
    name = "tpm-enroll";
    runtimeInputs = with pkgs; [ cryptsetup systemd coreutils util-linux gnused luksSlots volumeCheck.check volumeCheck.list ];
    text = bindLib + ''
      export ESP="''${ESP:-${dirOf cfg.firstBootKeyFile}}" SIGN_KEY="''${SIGN_KEY:-${cfg.signKeyFile}}"
      case "''${1:-}" in --force|-f) force=1; shift ;; esac
      [ "$#" -gt 0 ] || set -- ${deviceArgs}
      [ "$#" -gt 0 ] || { echo "tpm-unlock.devices names no volume; give NAME=DEVICE arguments" >&2; exit 2; }
      # The list is one for all volumes: with some of them the next boot refuses it.
      configured="${lib.concatStringsSep " " cfg.order}" given=""
      for pair in "$@"; do given+="''${given:+ }''${pair%%=*}"; done
      if [ -n "$configured" ] && [ "$given" != "$configured" ]; then
        echo "This system opens $configured, in this order; given: $given. Run tpm-enroll without names. Nothing was changed." >&2
        exit 2
      fi

      if ! secure_boot_enabled; then
        echo "Secure Boot is not enforcing. PCR 7 then stands for a boot chain anybody can change: not binding." >&2
        exit 1
      fi
      take_lock
      slots_fit "$@"
      if [ "''${#problems[@]}" = 0 ] && [ "$force" = 0 ]; then
        echo "Every TPM slot fits the volume list already (--force binds again)."
        exit 0
      fi
      problems=()

      tmp="$(mktemp -d /run/tpm-enroll.XXXXXX)"   # memory, mode 0700
      trap 'rm -r "$tmp"' EXIT
      install -m600 /dev/null "$tmp/key"
      if [ -n "''${RECOVERY_KEY_FILE:-}" ]; then
        cat "$RECOVERY_KEY_FILE" > "$tmp/key"
      else
        systemd-ask-password --timeout=0 -n "Recovery passphrase:" > "$tmp/key"
      fi
      for pair in "$@"; do
        out="$(cryptsetup open --test-passphrase --key-file "$tmp/key" "''${pair#*=}" 2>&1)" \
          || problem "''${pair%%=*}: the passphrase does not open ''${pair#*=}: ''${out:-exit code 2, no key available with it}"
      done
      stop_on_problems "nothing was changed"
      before_12=0
      for pair in "$@"; do
        line="$(phylactery-luks-slots "''${pair#*=}")" || problem "''${pair%%=*}: the LUKS header of ''${pair#*=} was not read"
        case "$line" in not_in_order*) before_12=1 ;; *) ;; esac
      done
      stop_on_problems "nothing was changed"

      bind_volumes "$tmp/key" "$@"
      slots_fit "$@"
      stop_on_problems "not every volume is bound; the passphrase opens all of them"
      mkdir -p "$(dirname ${volumeCheck.stateFile})"
      printf 'state=enrolled_since\nreason=\n' > ${volumeCheck.stateFile}
      echo "Every volume is bound to the TPM. Reboot once: that boot checks the volumes."
      echo "LUKS header backups taken before this no longer fit: take new ones."
      if [ "$before_12" = 1 ]; then
        echo "Generations built before the volumes were checked (#12) now ask for the recovery passphrase at the second volume."
      fi
    '';
  };

  consoleBanner = import ./console-banner.nix { inherit pkgs luksSlots volumeCheck; keyFile = cfg.firstBootKeyFile; };

  # In the initrd.
  espMount = "/phylactery-esp";
  cryptsetupUnit = name: "systemd-cryptsetup@${utils.escapeSystemdPath name}.service";
  checkUnit = n: "phylactery-volume-check-${toString n}";
  # IgnoreOnIsolate: the end of the initrd stops every other unit, and with a check the
  # volume that requires it.
  checkUnitConfig = { DefaultDependencies = false; IgnoreOnIsolate = true; };
  deviceUnits = map (name: "${utils.escapeSystemdPath cfg.devices.${name}}.device") cfg.order;
  checkEnv = {
    VOLUMES = lib.concatStringsSep " " cfg.order;
    DEVICES = lib.concatMapStringsSep " " (name: cfg.devices.${name}) cfg.order;
    ESP = espMount;
    FIRST_BOOT = lib.mkDefault "0";
    STOP_SECONDS = toString cfg.stopSeconds;
  };
  # The link of an opened volume that nothing else gets: /dev/mapper/NAME also goes to a
  # volume NAME of an LVM group called "mapper", on any disk that is plugged in.
  vdevRules = lib.concatMapStrings (name: ''
    SUBSYSTEM=="block", KERNEL=="dm-*", ENV{DM_NAME}=="${name}", ENV{DM_UUID}=="CRYPT-LUKS*", SYMLINK+="disk/by-vdev/${name}"
  '') cfg.order;
  # Pools the initrd imports itself (a ZFS root).
  initrdPools = lib.unique (map (fs: lib.head (lib.splitString "/" fs.device))
    (lib.filter (fs: fs.fsType == "zfs" && utils.fsNeededForBoot fs) config.system.build.fileSystems));
in
{
  options.tpm-unlock = {
    devices = lib.mkOption {
      type = lib.types.attrsOf lib.types.str;
      default = {};
      description = "Map of LUKS device names to their block device paths for TPM enrollment";
      example = { sys-crypt = "/dev/disk/by-partlabel/sys"; };
    };

    order = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = if lib.length (lib.attrNames cfg.devices) == 1 then lib.attrNames cfg.devices else [];
      defaultText = lib.literalMD "the name in `devices`, when there is one; else it must be set";
      description = ''
        The names in `devices`, in the order the initrd opens them. Each volume's TPM
        slot opens only after the volumes before it, so put the volumes that hold the
        root file system first: with a foreign root volume nothing after it opens.
        Changing the order, or a name, needs `tpm-enroll` before the reboot; without
        it the next boot asks for the recovery passphrase.
      '';
      example = [ "sys-crypt" "data1-crypt" ];
    };

    signKeyFile = lib.mkOption {
      type = lib.types.str;
      default = toString (config.boot.lanzaboote.privateKeyFile or "/var/lib/sbctl/keys/db/db.key");
      defaultText = lib.literalExpression "config.boot.lanzaboote.privateKeyFile";
      description = "The Secure Boot db key (PEM) that signs the volume list; the initrd checks it against the firmware's db.";
    };

    stopSeconds = lib.mkOption {
      type = lib.types.ints.positive;
      default = 60;
      description = "How long the initrd shows why it stopped the boot before it powers off.";
    };

    firstBootKeyFile = lib.mkOption {
      type = lib.types.str;
      default = "/boot/LUKSKEY.BIN";
      description = ''
        Path on the (unencrypted) FAT ESP where the installer leaves the
        first-boot key. The initrd mounts the ESP and uses it to unlock unattended
        from the very first boot; once the TPM is bound, tpm-auto-enroll removes
        this key's slot from every volume and wipes the file. It is not the
        recovery passphrase, and it never enters the Nix store or the signed UKI
        (unlike boot.initrd.secrets).

        Must be an all-UPPERCASE 8.3 name: the initrd's vfat driver reads only the
        short directory entry, and FAT stores anything else (lowercase / long /
        dot-prefixed) solely as a long-filename entry the initrd may not resolve.
      '';
    };
  };

  config = lib.mkMerge [
    # Always expose the enrollment tool so it can be re-run manually (and tested),
    # independent of whether this host actually has TPM-unlocked devices.
    { environment.systemPackages = [ tpmAutoEnroll tpmEnroll luksSlots volumeCheck.check volumeCheck.list ]; }

    (lib.mkIf (cfg.devices != {}) {
      assertions = [{
        assertion = lib.sort lib.lessThan cfg.order == lib.attrNames cfg.devices;
        message = "tpm-unlock.order must name every volume of tpm-unlock.devices once, the root file system's first: devices are ${lib.concatStringsSep ", " (lib.attrNames cfg.devices)}; order is ${if cfg.order == [] then "not set" else lib.concatStringsSep ", " cfg.order}.";
      } {
        assertion = lib.all (fs: !(lib.elem fs.device (map (n: "/dev/mapper/${n}") cfg.order))) (lib.attrValues config.fileSystems);
        message = "A file system on a volume of tpm-unlock.devices must be mounted from /dev/disk/by-vdev/<name>: an LVM volume on a disk somebody plugs in can take the link /dev/mapper/<name> after the check.";
      }];

      # On the signed command line, for the initrd and the real system.
      #   gpt_auto: systemd would swap to, and mount on /home, /srv and /var/tmp, any
      #     partition of the right type that somebody adds to the root's disk.
      #   import_credentials: systemd would take units from credentials on the ESP, in the
      #     firmware's SMBIOS strings and from QEMU.
      boot.kernelParams = [ "systemd.gpt_auto=no" "systemd.import_credentials=no" ];
      systemd.generators.systemd-gpt-auto-generator = "/dev/null";

      # Steady state (the default boot entry): a CLEAN crypttab. NO key file here - a
      # key file in the crypttab breaks systemd-cryptsetup's TPM2 unseal.
      boot.initrd.systemd.enable = true;
      boot.initrd.systemd.tpm2.enable = true;
      boot.initrd = {
        # vfat + nls: the ESP, for the volume list and the first-boot key.
        availableKernelModules = [ "tpm_tis" "tpm_crb" "vfat" "nls_cp437" "nls_iso8859-1" ];
        luks.devices = lib.mapAttrs (name: device: {
          inherit device;
          # tries=0: ask again after a wrong passphrase, without a limit. The default of 3
          # is spent by the TPM, one prompt and that same answer once more.
          crypttabExtraOpts = lib.mkDefault [ "tpm2-device=auto" "tpm2-measure-pcr=yes" "tries=0" ];
          allowDiscards = true;
        }) cfg.devices;
      };

      # The check of the volumes (volume-check.nix), and with it their order:
      #   phylactery-volume-check, volume 1, check 1, volume 2, check 2, ..., mounts.
      # requiredBy: a check that fails without ending the boot keeps the next volume
      # closed and the root unmounted. A volume that does not open (disk missing) does
      # not keep its check from running: After= only.
      boot.initrd.systemd = {
        extraBin = volumeCheck.initrdBin config.boot.initrd.systemd.package;
        storePaths = [ pkgs.runtimeShell volumeCheck.check ];
        # The initrd has LVM for its udev rules; it is to start no volume by itself.
        contents."/etc/lvm/lvm.conf".text = "activation/auto_activation_volume_list = []";
        mounts = [{
          where = espMount;
          what = config.fileSystems."/boot".device;
          type = "vfat";
          options = "ro";
        }];
        services = {
          phylactery-volume-check = {
            description = "May this boot open volumes from the TPM?";
            unitConfig = checkUnitConfig;
            # tpm2.target waits for the TPM's device; systemd's tpm2-generator pulls it in when
            # the firmware lists a TPM. Wanted here, a machine without one waits for 90 s.
            wants = [ "${utils.escapeSystemdPath espMount}.mount" ] ++ deviceUnits;
            after = [ "tpm2.target" "${utils.escapeSystemdPath espMount}.mount" ] ++ deviceUnits;
            requiredBy = map cryptsetupUnit cfg.order;
            before = map cryptsetupUnit cfg.order;
            environment = checkEnv;
            serviceConfig = {
              Type = "oneshot";
              RemainAfterExit = true;
              ExecStart = "/bin/phylactery-volume-check start";
              StandardError = "journal+console";
            };
          };
          # Why a passphrase is asked for, on the console: by default systemd-cryptsetup
          # writes its messages to the journal's socket and not to stderr.
          "systemd-cryptsetup@" = {
            overrideStrategy = "asDropin";
            environment.SYSTEMD_LOG_TARGET = "console";
            serviceConfig.StandardError = "journal+console";
          };
        } // lib.listToAttrs (lib.imap1 (n: name: let
          next = lib.drop n cfg.order;
          # Everything that reads what is on the volumes.
          mounts = [ "sysroot.mount" "initrd-switch-root.service" "systemd-fsck-root.service" ]
            ++ lib.concatMap (v: map (dir: "systemd-fsck@${utils.escapeSystemdPath "${dir}/${v}"}.service") [ "/dev/mapper" "/dev/disk/by-vdev" ]) cfg.order
            ++ map (p: "zfs-import-${p}.service") initrdPools;
        in lib.nameValuePair (checkUnit n) {
          description = "Is ${name} the enrolled volume?";
          # A check that dies without a word: power off, with volumes open there is no
          # waiting in emergency mode.
          unitConfig = checkUnitConfig // { FailureAction = "poweroff-force"; };
          requires = [ "phylactery-volume-check.service" ];
          after = [ "phylactery-volume-check.service" (cryptsetupUnit name) ];
          wantedBy = [ "cryptsetup.target" ];
          requiredBy = if next != [] then [ (cryptsetupUnit (lib.head next)) ] else mounts;
          before = if next != [] then [ (cryptsetupUnit (lib.head next)) ] else mounts;
          environment = checkEnv;
          serviceConfig = {
            Type = "oneshot";
            RemainAfterExit = true;
            ExecStart = "/bin/phylactery-volume-check volume ${toString n}";
            StandardError = "journal+console";
          };
        }) cfg.order);
      };

      # ZFS finds a pool by its name on any device it is pointed at. On all of
      # /dev/disk/by-id (NixOS's default), a pool of the same name on a plain disk
      # comes in when the real one is made unreadable, with every volume real and open.
      # So it looks at the opened volumes only. by-vdev: zpool status then prints the
      # volume's name. A pool that is not on these volumes needs boot.zfs.pools.<name>.devNodes.
      boot.zfs.devNodes = lib.mkDefault "/dev/disk/by-vdev";
      services.udev.extraRules = vdevRules;
      boot.initrd.services.udev.rules = vdevRules;

      # First-boot profile: the steady-state config PLUS the ESP key file and an
      # initrd ESP mount, used for the unattended boots before the TPM is bound, and
      # later by hand to start with the recovery passphrase (a disk is missing).
      # The installer makes this the default boot entry; tpm-auto-enroll clears
      # that override once every volume is bound, before it removes the key.
      specialisation.firstboot.configuration = {
        # PCR 15 is extended before the first unlock: this profile never uses the TPM.
        boot.initrd.systemd.services = lib.genAttrs
          ([ "phylactery-volume-check" ] ++ lib.imap1 (n: _: checkUnit n) cfg.order)
          (_: { environment.FIRST_BOOT = "1"; });
        boot.initrd = {
          # Mount the ESP read-only so the key file is readable in the initrd;
          # systemd-cryptsetup orders itself after it via RequiresMountsFor=.
          systemd.mounts = [{
            where = keyMount;
            what = config.fileSystems."/boot".device;
            type = "vfat";
            options = "ro";
          }];
          # Without the file systemd-cryptsetup asks for the passphrase.
          luks.devices = lib.mapAttrs (name: _device: {
            keyFile = initrdKeyFile;
            # With a timeout the unlock only wants the ESP's mount. Without one it requires
            # it, and with the ESP's disk dead this entry opens nothing and asks nothing.
            keyFileTimeout = 10;
            crypttabExtraOpts = [ "tpm2-measure-pcr=yes" "tries=0" ];
          }) cfg.devices;
        };
      };

      # TPM2 support
      security.tpm2 = {
        enable = true;
        pkcs11.enable = true;
        tctiEnvironment.enable = true;
      };

      environment.systemPackages = [ pkgs.tpm2-tools ];

      # Auto-enroll the TPM once Secure Boot is enforcing; until then the system
      # still boots unattended via the ESP key file (see boot.initrd above).
      systemd.services.tpm-auto-enroll = {
        description = "Bind LUKS keys to the TPM and retire the first-boot key";
        wantedBy = [ "multi-user.target" ];
        after = [ "local-fs.target" ];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
          # Each step tries a key against argon2 slots, up to ~10 s per volume and
          # step (estimate, 6 volumes). Killed midway, the next run resumes.
          TimeoutStartSec = "15min";
        };
        environment.KEY_FILE = cfg.firstBootKeyFile;
        script = "${tpmAutoEnroll}/bin/tpm-auto-enroll ${deviceArgs}";
      };

      # Loudly flag a system that has NOT reached the secure end-state. Key
      # enrollment only succeeds when the firmware is in setup mode; if it isn't
      # (UTM and many machines ship in user mode), secureboot-enroll silently
      # skips, the TPM never binds, and the box keeps booting on the first-boot
      # profile with the CLEARTEXT key still on the ESP - unattended but NOT
      # secured. This service makes that impossible to miss: it FAILS (shows up
      # in `systemctl status`/`--failed` and as a degraded system) and logs a
      # banner until Secure Boot is enforcing, every volume holds the recovery
      # slot and one TPM slot and no other, the TPM slots fit the signed volume list,
      # the initrd checked the volumes of this boot, and the first-boot key is gone.
      # Mask it only if you deliberately accept that risk.
      systemd.services.tpm-unlock-status = {
        description = "Assert LUKS reached the TPM + Secure Boot secured end-state";
        wantedBy = [ "multi-user.target" ];
        after = [ "tpm-auto-enroll.service" ];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
        };
        path = [ pkgs.cryptsetup pkgs.gnused luksSlots volumeCheck.list ];
        environment.ESP = dirOf cfg.firstBootKeyFile;
        script = ''
          sb=/sys/firmware/efi/efivars/SecureBoot-8be4df61-93ca-11d2-aa0d-00e098032b8c
          missing=""
          run="Run"
          [ -e ${volumeCheck.stateFile} ] || run="Reboot once into this system, then run"
          if ! { [ -e "$sb" ] && [ "$(${pkgs.coreutils}/bin/od -An -tu1 -j4 "$sb" | tr -d '[:space:]')" = 1 ]; }; then
            missing="$missing\n  - Secure Boot is NOT enforcing (put the firmware in setup mode so keys can enroll, then reboot)."
          fi
          if [ -f "${cfg.firstBootKeyFile}" ]; then
            missing="$missing\n  - the cleartext first-boot key ${cfg.firstBootKeyFile} is STILL on the ESP."
          fi
          for pair in ${deviceArgs}; do
            name="''${pair%%=*}" dev="''${pair#*=}"
            if ! line=$(phylactery-luks-slots "$dev"); then
              missing="$missing\n  - $name ($dev): the LUKS header was not read (error above)."
              continue
            fi
            read -r class tpm other <<<"$line"
            case "$class" in
              recovery_and_tpm) ;;
              no_tpm) missing="$missing\n  - $name ($dev) is NOT bound to the TPM." ;;
              no_recovery) missing="$missing\n  - $name ($dev) has NO RECOVERY SLOT: only the TPM opens it (slot $tpm), and only while the machine starts, so none can be added now. Copy its data off, then re-create it: docs/key-slots.md." ;;
              not_in_order) missing="$missing\n  - $name ($dev): its TPM slot is bound to the Secure Boot state alone, so a swapped volume gets its key. $run tpm-enroll, then reboot." ;;
              extra_slot) missing="$missing\n  - $name ($dev) has an EXTRA KEY SLOT besides recovery and TPM (TPM slots $tpm, other slots $other): docs/key-slots.md." ;;
              *) missing="$missing\n  - $name ($dev): phylactery-luks-slots gave an unknown class '$class'." ;;
            esac
          done

          # The slots are bound to places: to those of the list on the ESP? And did this
          # boot check the volumes?
          if [ -z "$missing" ]; then
            if ! fits=$(phylactery-volume-list slots ${deviceArgs}); then
              missing="$missing\n  - the TPM slots were not compared with the volume list (error above). Run tpm-enroll, then reboot."
            else
              while read -r name state; do
                [ "$state" = fits ] || missing="$missing\n  - $name: its TPM slot does not open in the next boot ($state), which then asks for the passphrase. Run tpm-enroll, then reboot."
              done <<<"$fits"
            fi
            state="no record" reason=""
            if [ -e ${volumeCheck.stateFile} ]; then
              state=$(sed -n 's/^state=//p' ${volumeCheck.stateFile})
              reason=$(sed -n 's/^reason=//p' ${volumeCheck.stateFile})
            fi
            case "$state" in
              checked) ;;
              first_boot_profile) echo "This boot used the first-boot profile, which does not check the volumes; the next one does." ;;
              enrolled_since) missing="$missing\n  - tpm-enroll ran after this boot: reboot once, that boot checks the volumes." ;;
              *) missing="$missing\n  - the initrd did not check the volumes of this boot: $state''${reason:+ ($reason)}. docs/key-slots.md." ;;
            esac
          fi

          if [ -z "$missing" ]; then
            echo "LUKS secured: Secure Boot enforcing, every volume holds the recovery slot and the TPM slot and no other, the TPM slots fit the signed volume list, first-boot key gone."
            exit 0
          fi

          echo "############################################################" >&2
          echo "## INSECURE: the disk unlock is NOT in its secured state  ##" >&2
          echo "############################################################" >&2
          printf '%b\n' "$missing" >&2
          if [ -f "${cfg.firstBootKeyFile}" ]; then
            echo "The system still boots unattended via the cleartext ESP key. Reach the" >&2
            echo "secure end-state so tpm-auto-enroll can bind the TPM and retire that key." >&2
          fi
          echo "See docs/install-enrollment-flow.md and docs/key-slots.md." >&2
          exit 1
        '';
      };

      # Put the enrollment state ON THE SCREEN. The three-boot dance otherwise
      # ends every boot at a bare `terra login:` with the state buried in the
      # journal - and console login is disabled, so a person at the machine
      # cannot even look. This writes /etc/issue.d/phylactery.issue, which
      # agetty prints above the prompt (it reads /etc/issue.d whenever
      # /etc/issue exists, which NixOS provides), and holds getty@tty1 until
      # enrollment has run so the banner is the final state, not a snapshot.
      systemd.services.phylactery-console-status = {
        description = "Phylactery: enrollment state on the console login prompt";
        wantedBy = [ "multi-user.target" ];
        after = [ "tpm-unlock-status.service" "secureboot-enroll.service" ];
        before = [ "getty@tty1.service" "getty.target" ];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
        };
        path = [ pkgs.cryptsetup ];
        script = "${consoleBanner}/bin/phylactery-console-banner ${deviceArgs}";
      };
    })
  ];
}
