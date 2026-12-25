#!/usr/bin/env bash
set -euo pipefail

export PATH="/run/current-system/sw/bin:$PATH"

# Config-volume helpers (bootstrap/config-volume.sh). On the ISO both scripts
# live in /run/current-system/sw/bin; from a checkout (unit tests) they sit
# side by side. Sourcing defines functions only.
for _cv in "$(command -v config-volume || true)" \
           "$(dirname "${BASH_SOURCE[0]}")/config-volume.sh"; do
  if [ -n "$_cv" ] && [ -f "$_cv" ]; then
    # shellcheck source=/dev/null
    source "$_cv"
    break
  fi
done

# Local cache: set to <gateway>:15959 so VM reaches Mac proxy (pull-through cache.nixos.org)
LOCAL_CACHE="${LOCAL_CACHE:-}"

# Where UEFI variables live. Overridable so the Secure Boot setup-mode guard can
# be unit-tested against a fake efivars dir (scripts/test_setupmode_guard.sh)
# without real firmware. The root check + menu only run when this file is
# executed directly (see the entry point at the bottom), so sourcing it for a
# test does not partition anything.
EFIVARS_DIR="${EFIVARS_DIR:-/sys/firmware/efi/efivars}"

# Two secrets, each with its own key slot on every volume (docs/key-slots.md):
#   first-boot key       32 bytes in PASS_FILE, made new for every install (the last
#                        two are fixed, create_firstboot_key). disko formats every volume
#                        with it, a copy goes to the unencrypted ESP (the initrd
#                        unlocks with it, unattended), and tpm-auto-enroll removes
#                        its slots once the TPM is bound. The path is fixed: the
#                        disko script reads it (hosts/*/disko.nix), also the one
#                        a hermetic install takes pre-built from the cache.
#   recovery passphrase  added to every volume by add_recovery_slot, printed once
#                        at the end, written to no disk and to no file. RECORD_FILE on
#                        the installed system says so; without it tpm-unlock-status, the
#                        banner and the status page do not report the machine as secured.
# They were one secret until #13, so the permanent passphrase lay on the ESP.
RECOVERY_PASSPHRASE="$(od -An -tx1 -N16 /dev/urandom | tr -d ' \n')"
PASS_FILE="/tmp/luks-password"
FIRSTBOOT_KEY_BYTES=32
RECORD_FILE=/mnt/etc/phylactery/recovery-passphrase-never-on-esp   # modules/tpm-unlock.nix, recordFile
LAB_MARKER="/mnt/etc/phylactery/lab"   # modules/sb-rekey.nix reads it

# One install at a time: PASS_FILE, /mnt and the flake copy in /tmp have fixed paths, and
# the console runs on three terminals beside SSH.
INSTALL_LOCK="${INSTALL_LOCK:-/run/lock/phylactery-installer.lock}"
VOLUMES=()      # the volumes of this install by partition label, set by do_install
LUKS_PARTS=()   # the same as the devices found, filled by add_recovery_slot
# The partitions by name. Overridable for test/installer-test.sh.
PARTLABEL_DIR="${PARTLABEL_DIR:-/dev/disk/by-partlabel}"

# The partitions of a host: names, sizes and types. hosts/<host>/disko.nix reads the same file.
layout() { echo "/etc/nixos-installer/hosts/$1/partitions.json"; }

# Colors
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m'

echo_info() { echo -e "${GREEN}==>${NC} $1"; }
echo_warn() { echo -e "${YELLOW}==>${NC} $1"; }
echo_err() { echo -e "${RED}==>${NC} $1"; }

# HARD REQUIREMENT: the firmware must expose Secure Boot AND be in SETUP MODE.
# Only in setup mode can the installed system enroll its own keys on first boot,
# flip SB to enforcing, and bind the LUKS keys to the TPM. Without it the
# disk could only ever boot via the cleartext key staged on the ESP - which
# never gets wiped - so we refuse to install rather than hand over a box that
# can never reach the secured end-state. Reads byte 5 of the efivar (4-byte attr
# header + 1-byte value). Override only if you knowingly accept an unsecurable
# install: INSTALLER_ALLOW_NO_SECUREBOOT=1.
require_secureboot_setup_mode() {
  local g=8be4df61-93ca-11d2-aa0d-00e098032b8c
  local sm="$EFIVARS_DIR/SetupMode-$g"
  local sb="$EFIVARS_DIR/SecureBoot-$g"
  local setup secure

  if [ "${INSTALLER_ALLOW_NO_SECUREBOOT:-0}" = "1" ]; then
    echo_warn "INSTALLER_ALLOW_NO_SECUREBOOT=1 - skipping the Secure Boot setup-mode check (UNSECURED install)."
    return 0
  fi

  setup="" secure=""
  if [ -e "$sm" ]; then
    setup=$(od -An -tu1 -j4 "$sm" | tr -d '[:space:]') \
      || { echo_err "Reading $sm failed (error above)."; exit 1; }
  fi
  if [ -e "$sb" ]; then
    secure=$(od -An -tu1 -j4 "$sb" | tr -d '[:space:]') \
      || { echo_err "Reading $sb failed (error above)."; exit 1; }
  fi

  if [ ! -e "$sm" ] || [ -z "$setup" ]; then
    echo_err "Firmware does not expose Secure Boot (no SetupMode variable in $EFIVARS_DIR)."
    echo "    Boot the installer in UEFI mode on Secure-Boot-capable firmware so the"
    echo "    system can reach the SB + TPM secured end-state. We refuse to set up disk"
    echo "    encryption otherwise. Override: INSTALLER_ALLOW_NO_SECUREBOOT=1"
    exit 1
  fi

  if [ "$setup" != "1" ]; then
    echo_err "Secure Boot is NOT in setup mode (SetupMode=$setup, SecureBoot=${secure:-?})."
    echo "    This installer requires setup mode so the system can enroll its own keys"
    echo "    on first boot and bind the TPM. Otherwise the disk could only boot via the"
    echo "    cleartext key on the ESP, which we refuse to do."
    echo ""
    echo "    Fix: in your firmware/UEFI setup, put Secure Boot into Setup Mode"
    echo "    (Erase/Clear all Secure Boot keys, a.k.a. 'Reset to Setup Mode'), save,"
    echo "    and re-run the installer. Override: INSTALLER_ALLOW_NO_SECUREBOOT=1"
    exit 1
  fi

  echo_info "Secure Boot setup mode detected (SetupMode=1) - keys enroll on first boot."
}

# What Linux shows of the TPM. Overridable for test/installer-test.sh.
SYSFS_DIR="${SYSFS_DIR:-/sys}"
DEV_DIR="${DEV_DIR:-/dev}"
# The TPM drivers in the initrd of the installed system: availableKernelModules in
# modules/tpm-unlock.nix. The flake check installer-functions compares the two.
INITRD_TPM_MODULES="tpm_tis tpm_crb"

# HARD REQUIREMENT, before the disks are erased: a TPM that the firmware lists must be one
# the installed system can use. Else its initrd stops at every start, the first included;
# the tests are those of `start` in modules/volume-check.nix. Where the firmware lists
# none, the system starts without one.
# These are the TPM's device and PCRs under the stick's kernel. The installed system's
# initrd has fewer drivers than the stick, so the one in use here has to be among them. A
# difference that this does not show: the same driver failing in the other kernel.
require_usable_tpm() {
  local tpm="$SYSFS_DIR/class/tpm/tpm0" module cause fix
  if [ -e "$DEV_DIR/tpmrm0" ] && [ -e "$tpm/pcr-sha256/15" ]; then
    [ -e "$tpm/device/driver/module" ] || return 0   # built into the kernel
    module=$(basename "$(readlink -f "$tpm/device/driver/module")")
    case " $INITRD_TPM_MODULES " in *" $module "*) return 0 ;; esac
    cause="This machine's TPM works through the kernel module $module, which the installed system does not load before it opens the disks."
    fix="Add $module to boot.initrd.availableKernelModules in modules/tpm-unlock.nix and to
    INITRD_TPM_MODULES in bootstrap/installer.sh, and build the stick again. Or switch the
    TPM off in the firmware setup."
  elif [ -e "$DEV_DIR/tpmrm0" ]; then
    cause="The TPM has no SHA-256 PCRs, and the disk encryption is bound to those."
    fix="In the firmware setup, switch its SHA-256 PCR bank on, or the TPM off. Save, and run
    the installer again."
  elif [ -e "$SYSFS_DIR/firmware/acpi/tables/TPM2" ]; then
    cause="The firmware lists a TPM, and Linux has no working device for it."
    fix="In the firmware setup, switch the TPM on or off (names differ: Security Device
    Support, TPM Device, fTPM, PTT). Save, and run the installer again."
  else
    return 0
  fi
  echo_err "$cause"
  echo "    The installed system would stop at every start. The disks were not touched."
  echo "    $fix"
  exit 1
}

# Make systemd-boot default to a given entry id by writing the LoaderEntryDefault
# EFI variable - the same variable `bootctl set-default` writes and that
# tpm-auto-enroll later clears with `bootctl set-default ""`. We cannot use
# `bootctl set-default` here: the installer ISO is not booted via systemd-boot,
# so bootctl refuses ("Not booted with a supported boot loader"). Writing
# efivarfs directly works from any UEFI boot. Returns non-zero if EFI variables
# are unavailable or not writable. set -e/pipefail safe.
set_default_boot_entry() {
  local entry="$1"
  local guid="4a67b082-0a4c-41cf-b6c7-440b29bb8c4f"   # systemd-boot vendor GUID
  local var="/sys/firmware/efi/efivars/LoaderEntryDefault-$guid"
  [ -d /sys/firmware/efi/efivars ] || return 1
  local tmp; tmp="$(mktemp)" || return 1
  # 4-byte attributes (NV|BS|RT = 0x07) + entry id as UTF-16LE + UTF-16 NUL.
  printf '\x07\x00\x00\x00' > "$tmp"
  printf '%s' "$entry" \
    | awk '{for(i=1;i<=length($0);i++)printf "%s%c",substr($0,i,1),0} END{printf "%c%c",0,0}' \
    >> "$tmp"
  local rc=0 err
  if [ -e "$var" ] && ! err="$(chattr -i "$var" 2>&1)"; then
    echo_warn "chattr -i $var failed: $err"
  fi
  # efivarfs requires attributes+data in a single write(); dd with a big bs does that.
  # status=none keeps dd's record counts out; its error text is kept.
  if ! err="$(dd if="$tmp" of="$var" bs=4096 status=none 2>&1)"; then
    rc=1
    echo_warn "Writing $var failed: $err"
  fi
  rm -f "$tmp"
  return "$rc"
}

# Register an NVRAM boot entry for the systemd-boot we just installed on the ESP
# and set it as BootNext, so the next reboot boots the disk directly instead of
# the ISO or the firmware boot menu. We derive the ESP disk + partition number
# from /mnt/boot's backing device, so it works for any disko layout. Returns
# non-zero (and changes nothing) if it can't determine the loader/ESP or write
# efivars, after printing which step failed and why (tools' stderr goes to the
# console). set -e/pipefail safe (every step is guarded).
set_next_boot_to_esp() {
  local esp_part esp_disk esp_pnum loader loader_efi next
  esp_part=$(findmnt -no SOURCE /mnt/boot) \
    || { echo_warn "findmnt /mnt/boot failed: no ESP mounted there"; return 1; }
  esp_disk="/dev/$(lsblk -no PKNAME "$esp_part")" \
    || { echo_warn "lsblk could not name the disk of $esp_part"; return 1; }
  esp_pnum=$(cat "/sys/class/block/$(basename "$esp_part")/partition") \
    || { echo_warn "No partition number for $esp_part in /sys/class/block"; return 1; }
  # lanzaboote/systemd-boot stub; arch suffix (aa64/x64) varies, so glob it.
  loader=$(cd /mnt/boot && ls EFI/systemd/systemd-boot*.efi | head -1) \
    || { echo_warn "No EFI/systemd/systemd-boot*.efi on the ESP at /mnt/boot"; return 1; }
  if [ "$esp_disk" = /dev/ ] || [ -z "$esp_pnum" ] || [ -z "$loader" ]; then
    echo_warn "ESP not resolved: disk '$esp_disk', partition '$esp_pnum', loader '$loader'"
    return 1
  fi
  loader_efi="\\$(printf '%s' "$loader" | tr '/' '\\')"   # \EFI\systemd\systemd-boot*.efi
  local out
  if ! out="$(efibootmgr -c -d "$esp_disk" -p "$esp_pnum" -L NixOS -l "$loader_efi" 2>&1)"; then
    echo_warn "efibootmgr -c -d $esp_disk -p $esp_pnum -L NixOS -l $loader_efi failed: $out"
  fi
  # New entry's id: the label sits in $2 (efibootmgr pads it with a TAB + path).
  if ! out="$(efibootmgr 2>&1)"; then
    echo_warn "efibootmgr (list entries) failed: $out"
    return 1
  fi
  next=$(printf '%s\n' "$out" \
    | awk '$1 ~ /^Boot[0-9A-Fa-f]{4}\*?$/ && $2=="NixOS"{print substr($1,5,4); exit}')
  if [ -z "$next" ]; then
    echo_warn "No boot entry labelled NixOS in efibootmgr's list."
    return 1
  fi
  if ! out="$(efibootmgr -n "$next" 2>&1)"; then
    echo_warn "efibootmgr -n $next (BootNext) failed: $out"
    return 1
  fi
  echo_info "Registered boot entry NixOS ($next) on $esp_disk and set it as next boot."
  return 0
}

# Kernel name of the disk the live ISO is running from (e.g. sda), or empty.
# Never an install target: it is the stick you booted.
live_medium() {
  local src
  src=$(findmnt -no SOURCE /iso 2>/dev/null) || return 0
  [ -b "$src" ] || return 0
  lsblk -no PKNAME "$src" 2>/dev/null | grep -m1 . || basename "$src"
}

# One by-id name per physical disk. A single NVMe shows up under several
# aliases (model_serial, model_serial_1, nvme-eui.*); listing each as its own
# drive made a one-SSD laptop look like a 3-disk box - and offered the same SSD
# as its own mirror. Keep the first alias per kernel device (glob order puts
# model_serial ahead of the eui form), and drop the live medium.
get_disks() {
  local live seen=" " id target dev
  live=$(live_medium)
  for id in /dev/disk/by-id/*; do
    case "$id" in
      *-part*|*wwn*) continue ;;
    esac
    [ -e "$id" ] || continue
    target=$(readlink -f "$id")
    case "$target" in
      /dev/sd[a-z]|/dev/vd[a-z]|/dev/nvme[0-9]n[0-9]|/dev/hd[a-z]) ;;
      *) continue ;;
    esac
    dev=$(basename "$target")
    [ "$dev" = "$live" ] && continue
    case "$seen" in *" $dev "*) continue ;; esac
    seen="$seen$dev "
    basename "$id"
  done
}

get_my_ip() {
  # Primary address = source IP used to reach the world (respects default route)
  ip -4 route get 1.1.1.1 | awk '{print $7; exit}'
}

wait_for_network() {
  local max=30
  echo "Waiting for DHCP (up to ${max}s)..."
  while [ "$max" -gt 0 ]; do
    [ -n "$(get_my_ip)" ] && return 0
    sleep 1
    max=$((max - 1))
  done
  echo "Warning: no network after 30s, continuing anyway."
  # The volume says it when its Wi-Fi settings cannot work (2); without Wi-Fi in it (1), nothing.
  if cv_mount > /dev/null && cv_wifi; then cv_wifi_report; fi
}

show_disks() {
  echo ""
  MY_IP=$(get_my_ip) || MY_IP=""
  if [ -n "$MY_IP" ]; then
    echo "  SSH: ssh root@$MY_IP (password: root)"
  else
    echo "  SSH: no IP (no default route or DHCP not ready)"
    echo "  Debug: ip -4 addr:"
    ip -4 addr show || true
  fi
  echo ""
  echo "=========================================="
  echo "  DISK INFORMATION"
  echo "=========================================="
  echo ""
  lsblk -o NAME,SIZE,TYPE,FSTYPE,LABEL,MOUNTPOINT
  echo ""
  echo "Disks (one line per physical disk; the boot stick is excluded):"
  echo "----------------------------------------------------------------"
  local live name target size
  live=$(live_medium)
  while IFS= read -r name; do
    target=$(readlink -f "/dev/disk/by-id/$name")
    size=$(lsblk -dno SIZE "$target" 2>/dev/null || echo "?")
    echo "  $(basename "$target") -> $name ($size)"
  done < <(get_disks)
  [ -n "$live" ] && echo "  $live -> (installer medium, excluded)"
  echo ""
}

select_disk() {
  local prompt="$1"
  local exclude="$2"
  local disks=()
  
  while IFS= read -r disk; do
    [ "$disk" != "$exclude" ] && disks+=("$disk")
  done < <(get_disks)
  
  echo "$prompt" >&2
  local i=1
  for disk in "${disks[@]}"; do
    echo "  $i) $disk" >&2
    ((i++))
  done
  echo "" >&2
  
  local selection
  read -p "Select (1-${#disks[@]}): " selection
  
  if ! [[ "$selection" =~ ^[0-9]+$ ]] || [ "$selection" -lt 1 ] || [ "$selection" -gt ${#disks[@]} ]; then
    echo_err "Invalid selection (must be 1-${#disks[@]})" >&2
    select_disk "$prompt" "$exclude"
    return
  fi
  
  echo "${disks[$((selection-1))]}"
}

# pick_disk HOST ROLE PROMPT EXCLUDE: the disk in PICKED_DISK, and in PICKED_USE whether it is
# erased as a whole or gets phylactery's partitions beside those it has (#29). An empty disk
# is not asked about. ROLE is the disk's name in hosts/<host>/partitions.json.
pick_disk() {
  local uses answer
  while :; do
    PICKED_DISK=$(select_disk "$3" "$4") || return 1
    [ -n "$PICKED_DISK" ] || return 1
    echo "Selected: $PICKED_DISK"
    uses=$(phylactery-partitions look "$(layout "$1")" "$2" "$PICKED_DISK") || {
      echo_err "$PICKED_DISK was not read (error above). Choose another disk."; continue; }
    read -ra uses <<< "$uses"
    answer=1
    if [ "${#uses[@]}" -gt 1 ]; then
      while :; do
        read -r -p "This disk [1-${#uses[@]}]: " answer || return 1
        [[ "$answer" =~ ^[0-9]+$ ]] && [ "$answer" -ge 1 ] && [ "$answer" -le "${#uses[@]}" ] && break
        echo_err "Invalid choice (must be 1-${#uses[@]})"
      done
    fi
    PICKED_USE="${uses[$((answer-1))]}"
    case "$PICKED_USE" in
      whole|beside) return 0 ;;
      other) echo "" ;;
      *) echo_err "phylactery-partitions said '$PICKED_USE' about $PICKED_DISK, which this installer does not know."; return 1 ;;
    esac
  done
}

# Advisory only - the menu decides. With the aliases deduplicated the count is
# real, but one disk is a valid terra now, so say what is there, not what to pick.
detect_host() {
  local n
  n=$(get_disks | wc -l)
  if [ "$n" -ge 2 ]; then
    echo "$n disks - terra can mirror, or luna"
  else
    echo "$n disk - terra installs single-device (mirror later), or luna"
  fi
}

# Held until this process ends; a second run stops here, before it writes anything.
lock_install() {
  exec 9>"$INSTALL_LOCK"
  flock -n 9 && return 0
  echo_err "Another installer run is at work on this machine (it holds $INSTALL_LOCK). This one changed nothing."
  return 1
}

# EXIT trap from the moment the disks are erased until the passphrase is on the screen.
install_not_finished() {
  local rc=$? plan disk
  echo ""
  echo_err "The install stopped before its end (exit $rc; the cause is above)."
  for plan in "${INSTALL_PLAN[@]}"; do
    disk="${plan#*:*:}"
    case "$plan" in
      *:whole:*) echo "    $disk: erased, and no usable system on it." ;;
      *:beside:*) echo "    $disk: no usable system in phylactery's partitions. The others were not touched." ;;
    esac
  done
  echo "    The recovery passphrase was not shown and is gone with this run: a boot from"
  echo "    the disk can ask for a passphrase that nobody has."
  echo "    Run 'installer' again; it erases the disk again, or replaces phylactery's"
  echo "    partitions where others are beside them."
}

# The first-boot key, a fresh one per install, readable by root only. It ends in a NUL
# byte and a newline: whatever passes a key through a shell variable drops these, so a
# disko that does it again fails in every install and every test, not in 1 of 8. The
# other 30 bytes are random.
create_firstboot_key() {
  local size
  rm -f "$PASS_FILE"
  ( umask 077 && { head -c $((FIRSTBOOT_KEY_BYTES - 2)) /dev/urandom && printf '\0\n'; } > "$PASS_FILE" )
  size=$(stat -c %s "$PASS_FILE")
  if [ "$size" != "$FIRSTBOOT_KEY_BYTES" ]; then
    echo_err "The first-boot key $PASS_FILE has $size bytes, expected $FIRSTBOOT_KEY_BYTES."
    return 1
  fi
}

# add_recovery_slot VOLUME...: give every volume of the layout (partition names) a second key
# slot for the recovery passphrase, and prove that it opens the volume before it is printed as
# the only way back in. By name and not over all partitions of the disk: beside phylactery's
# there can be a LUKS partition of somebody else (#29). The names come from
# hosts/<host>/partitions.json, and disko makes no partition that is not in it.
# Runs between disko and nixos-install: a failure stops the install before the
# long part. The passphrase goes through a pipe, never through an argument list.
add_recovery_slot() {
  local volume part rc
  LUKS_PARTS=()
  [ "$#" -gt 0 ] || { echo_err "No volume named to add the recovery passphrase to."; return 1; }
  for volume in "$@"; do
    part=$(readlink -e "$PARTLABEL_DIR/$volume") \
      || { echo_err "No partition named $volume in $PARTLABEL_DIR: the install stops here."; return 1; }
    rc=0; cryptsetup isLuks "$part" || rc=$?
    # It exits with 1 for a read error too, and says nothing then.
    [ "$rc" = 0 ] || { echo_err "$volume ($part) is not a LUKS volume, or was not readable (cryptsetup isLuks: exit $rc). It has no recovery slot, so the install stops here."; return 1; }
    echo_info "Adding the recovery passphrase to $volume ($part)..."
    cryptsetup luksAddKey --batch-mode --key-file "$PASS_FILE" "$part" \
      <(printf '%s' "$RECOVERY_PASSPHRASE") \
      || { echo_err "cryptsetup luksAddKey on $part failed: no recovery slot, so the install stops here."; return 1; }
    cryptsetup open --test-passphrase --key-file <(printf '%s' "$RECOVERY_PASSPHRASE") "$part" \
      || { echo_err "The recovery passphrase just added does not open $part: the install stops here."; return 1; }
    LUKS_PARTS+=("$part")
  done
  echo_info "Recovery passphrase added to $# volumes and tested on each."
}

# check_disko_script SCRIPT PLAN...: disko's script names the disks that are erased, and none of
# those that hold something else. The script can come pre-built from outside this machine.
check_disko_script() {
  local script="$1" plan disk rc; shift
  for plan in "$@"; do
    disk="${plan#*:*:}"
    rc=0; grep -qF -- "/dev/disk/by-id/$disk" "$script" || rc=$?
    case "$plan:$rc" in
      *:whole:*:0|*:beside:*:1) ;;
      *:whole:*:1) echo_err "$script does not have the chosen disk $disk. Nothing was changed."; return 1 ;;
      *:beside:*:0) echo_err "$script has the whole disk $disk, whose other partitions are to stay. Nothing was changed."; return 1 ;;
      *) echo_err "Reading $script for $disk failed (grep: exit $rc). Nothing was changed."; return 1 ;;
    esac
  done
}

# partition_disks SCRIPT: the partitions on disks that hold something else, then disko.
partition_disks() {
  check_disko_script "$1" "${INSTALL_PLAN[@]}" || return
  phylactery-partitions make "$INSTALL_LAYOUT" "${INSTALL_PLAN[@]}" || {
    echo_err "The install stops here, before a disk was erased or a partition formatted. 'installer' can be run again."
    return 1; }
  trap install_not_finished EXIT
  bash "$1" || return
  add_recovery_slot "${VOLUMES[@]}"
}

# Marks the new system as a lab machine when it is one ($1 = 1). Lab and production systems never
# sign with the same Secure Boot keys: a lab one refuses to activate without this file, a
# production one where it is (modules/sb-rekey.py, check_switch). nixos-install activates, so
# it is written before.
mark_lab_machine() {
  [ "$1" = 1 ] || return 0
  install -d -m755 "$(dirname "$LAB_MARKER")"
  echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) installer" > "$LAB_MARKER"
}

# stage_firstboot_key DIR: put the first-boot key on the ESP mounted at DIR, and try that
# copy on every volume: the first boot has nothing else to unlock them with.
stage_firstboot_key() {
  local part key="$1/LUKSKEY.BIN"
  install -Dm600 "$PASS_FILE" "$key"
  for part in "${LUKS_PARTS[@]}"; do
    cryptsetup open --test-passphrase --key-file "$key" "$part" \
      || { echo_err "$key does not open $part: the first boot could not unlock it, so the install stops here."; return 1; }
  done
}

# do_install HOST PLAN...: PLAN is ROLE:USE:DISK (bootstrap/partitions.py), disk1 first.
do_install() {
  local host="$1" plan; shift
  INSTALL_PLAN=("$@")
  INSTALL_LAYOUT=$(layout "$host")

  # Refuse before touching any disk if the firmware can't reach the secured
  # end-state (SB enforcing + TPM-bound), or could not start with this TPM. Runs ahead of
  # disko on purpose.
  require_secureboot_setup_mode
  require_usable_tpm
  lock_install

  VOLUMES=$(phylactery-partitions volumes "$INSTALL_LAYOUT" "${INSTALL_PLAN[@]}") || return
  read -ra VOLUMES <<< "$VOLUMES"

  echo_info "Installing $host..."
  for plan in "${INSTALL_PLAN[@]}"; do echo "  ${plan%%:*}: ${plan#*:*:}"; done
  echo ""
  
  # Write disk config
  rm -rf /tmp/config
  mkdir -p /tmp/config
  # It has disk2 only when a second disk was chosen, whatever the host: terra
  # installs on one disk too, and then `tank` is a single-device pool that
  # `zpool attach` can mirror later (docs/add-mirror-disk.md). hosts/terra/*.nix
  # read the same absence to drop the disk2 layout and its TPM enrollment.
  phylactery-partitions disks-json "${INSTALL_PLAN[@]}" > /tmp/config/disks.json || return
  
  create_firstboot_key
  
  # Create a working copy of the flake (dereference symlinks to get actual files)
  FLAKE_DIR="/tmp/nixos-flake"
  rm -rf "$FLAKE_DIR"
  cp -rL /etc/nixos-installer "$FLAKE_DIR"
  chmod -R u+w "$FLAKE_DIR"
  
  # Copy disk config to flake
  cp /tmp/config/disks.json "$FLAKE_DIR/hosts/$host/disks.json"

  # Config volume (bootstrap/config-volume.sh): a different admin key and/or
  # site settings from removable media, applied to the working copy so they
  # take effect without an ISO rebuild. Validated BEFORE any disk is touched:
  # a bad admin.pub would install a box nobody can log into.
  CV_USED=0
  CV_WIFI_NAME=""
  if cv_dev="$(cv_mount)"; then
    echo_info "Config volume found on $cv_dev"
    if [ -f "$CV_MNT/admin.pub" ]; then
      if cv_validate_pubkey "$CV_MNT/admin.pub"; then
        install -m644 "$CV_MNT/admin.pub" "$FLAKE_DIR/keys/admin.pub"
        echo_info "Using admin.pub from the config volume:"
        ssh-keygen -lf "$FLAKE_DIR/keys/admin.pub" 2>/dev/null || cat "$FLAKE_DIR/keys/admin.pub"
        CV_USED=1
      else
        echo_err "admin.pub on the config volume is not a valid OpenSSH public key - refusing to install with it."
        exit 1
      fi
    fi
    if [ -f "$CV_MNT/phylactery.conf" ]; then
      # Local nix cache for this install. The default probe below guesses
      # <gateway>:15959, which is right in the VM setups (the Mac is the
      # gateway) and wrong on real hardware (the router is).
      if cv_cache="$(cv_get cache)"; then
        LOCAL_CACHE="$cv_cache"
        echo_info "Local cache from the config volume: http://$LOCAL_CACHE"
      fi
      wifi_rc=0
      cv_wifi || wifi_rc=$?
      case "$wifi_rc" in
        0) echo_info "Wi-Fi from the config volume, for the installed system too: $CV_WIFI_NAME" ;;
        1) ;;   # no Wi-Fi in the file
        *) echo_err "The Wi-Fi settings on the config volume cannot work (above) - refusing to install with them. The disks were not touched."
           exit 1 ;;
      esac
      cv_write_site_nix "$host" "$FLAKE_DIR"
      echo_info "Site settings from the config volume (hosts/$host/site.nix):"
      sed 's/^/    /' "$FLAKE_DIR/hosts/$host/site.nix"
      CV_USED=1
    fi
  fi
  
  # Determine architecture
  ARCH="$(uname -m)-linux"

  # Which host configuration to install. The `-lab` variant is identical except
  # that modules/common.nix opens the initrd emergency shell, so a failed unlock
  # can be debugged from the console. NEVER default to it: on a real machine that
  # shell lets anyone who can trigger emergency mode have the TPM unseal the
  # disk. The e2e gets it through the pre-built closure (scripts/e2e-prefetch.sh,
  # E2E_LAB); this env var is for debugging a hand-run install in a VM.
  HOST_ATTR="$host-$ARCH"
  LAB="${PHYLACTERY_LAB:-0}"
  if [ "$LAB" = 1 ]; then
    HOST_ATTR="$host-$ARCH-lab"
    echo_warn "PHYLACTERY_LAB=1 - installing $HOST_ATTR (initrd emergency shell OPEN; not for real hardware)."
  fi
  
  # Local cache: in the dev setup the default gateway (the Mac) runs an nginx
  # pull-through cache on 15959. Use it as the top-priority substituter ONLY when
  # it actually answers - otherwise every fetch waits ~15s for it to time out
  # before falling back (e.g. a plain UTM/QEMU VM where nothing listens there).
  if [ -z "$LOCAL_CACHE" ]; then
    GATEWAY=$(ip route show default | awk '{print $3}')
    [ -n "$GATEWAY" ] && LOCAL_CACHE="$GATEWAY:15959"
  fi
  if [ -n "$LOCAL_CACHE" ] && curl -sf --connect-timeout 3 "http://$LOCAL_CACHE/nix-cache-info" >/dev/null; then
    # Hermetic test mode: the e2e harness (scripts/installer_e2e.py) drops a
    # "hermetic" marker into the cache it serves after scripts/e2e-prefetch.sh
    # populated it. Honor it by using the local cache as the ONLY substituter:
    # a miss then fails loudly instead of silently fetching upstream mid-test.
    if curl -sf --connect-timeout 3 "http://$LOCAL_CACHE/hermetic" >/dev/null; then
      echo_info "Using local cache ONLY (hermetic test mode): http://$LOCAL_CACHE"
      SUBSTITUTERS="http://$LOCAL_CACHE?priority=1"
      HERMETIC_CACHE=1
    else
      echo_info "Using local cache first: http://$LOCAL_CACHE"
      SUBSTITUTERS="http://$LOCAL_CACHE?priority=1 https://lanzaboote.cachix.org?priority=5 https://cache.nixos.org?priority=10"
    fi
  else
    [ -n "$LOCAL_CACHE" ] && echo_warn "Local cache http://$LOCAL_CACHE not reachable - using cache.nixos.org."
    # lanzaboote Cachix still avoids compiling the lzbt-systemd Rust tool.
    SUBSTITUTERS="https://lanzaboote.cachix.org?priority=5 https://cache.nixos.org?priority=10"
  fi
  TRUSTED_KEYS="lanzaboote.cachix.org-1:Nt9//zGmqkg1k5iu+B3bkj3OmHKjSw9pvf3faffLLNk= cache.nixos.org-1:6NCHdD59X431o0gWypbMrAURkbJ16ZPMQFGspcDShjY="
  NIX_OPTS=(--option substituters "$SUBSTITUTERS" --option trusted-public-keys "$TRUSTED_KEYS" --option require-sigs false --option download-buffer-size 67108864)
  export NIX_CONFIG="substituters = $SUBSTITUTERS
trusted-public-keys = $TRUSTED_KEYS
require-sigs = false
download-buffer-size = 67108864"

  if [ "${HERMETIC_CACHE:-0}" = 1 ]; then
    if [ "$CV_USED" = 1 ]; then
      echo_err "FATAL: config volume overrides cannot apply in hermetic mode - the system closure was pre-built without them."
      exit 1
    fi
    # Hermetic test mode: the harness pre-evaluated the system in phase A and
    # published the store paths next to the cache. Consume them directly — no
    # in-guest flake eval (slow and variance-prone on emulated CPU). Missing
    # paths are a prefetch bug and must fail loudly, never fall back to eval.
    DISKO_SCRIPT=$(curl -sf "http://$LOCAL_CACHE/disko-script-$host") && [ -n "$DISKO_SCRIPT" ] || {
      echo_warn "FATAL: hermetic cache does not publish disko-script-$host"; exit 1; }
    SYSTEM_TOPLEVEL=$(curl -sf "http://$LOCAL_CACHE/toplevel-$host") && [ -n "$SYSTEM_TOPLEVEL" ] || {
      echo_warn "FATAL: hermetic cache does not publish toplevel-$host"; exit 1; }
    # The system was chosen outside this guest: it says itself whether it is a lab one.
    build=$(nix store cat --store "http://$LOCAL_CACHE" "$SYSTEM_TOPLEVEL/phylactery-build") || {
      echo_warn "FATAL: $SYSTEM_TOPLEVEL/phylactery-build not read from the hermetic cache"; exit 1; }
    LAB=$(sed -n 's/^lab=//p' <<<"$build")
    echo_info "Partitioning disks (pre-evaluated: $DISKO_SCRIPT)..."
    nix-store --realise "$DISKO_SCRIPT" >/dev/null
    partition_disks "$DISKO_SCRIPT"
    mark_lab_machine "$LAB"
    echo_info "Installing NixOS (pre-built system: $SYSTEM_TOPLEVEL)..."
    nixos-install --system "$SYSTEM_TOPLEVEL" --no-root-passwd --no-channel-copy "${NIX_OPTS[@]}"
  else
    # Run disko via flake's disko script
    echo_info "Partitioning disks..."
    DISKO_SCRIPT=$(nix build "$FLAKE_DIR#nixosConfigurations.$HOST_ATTR.config.system.build.diskoScript" --no-link --print-out-paths "${NIX_OPTS[@]}")
    partition_disks "$DISKO_SCRIPT"

    # Install NixOS (NIX_CONFIG ensures daemon uses local cache)
    mark_lab_machine "$LAB"
    echo_info "Installing NixOS..."
    nixos-install --flake "$FLAKE_DIR#$HOST_ATTR" --no-root-passwd --no-channel-copy "${NIX_OPTS[@]}"
  fi
  
  # Keep the install-time inputs that are NOT in git (disks.json, and site.nix
  # when a config volume supplied one) on the installed system, so a later
  # rebuild from a fresh clone can get them back: /etc/phylactery/.
  install -d -m755 /mnt/etc/phylactery
  install -m644 "$FLAKE_DIR/hosts/$host/disks.json" /mnt/etc/phylactery/disks.json
  [ "${CV_USED:-0}" = 1 ] && [ -f "$FLAKE_DIR/hosts/$host/site.nix" ] \
    && install -m644 "$FLAKE_DIR/hosts/$host/site.nix" /mnt/etc/phylactery/site.nix
  echo_info "Saved disks.json${CV_USED:+ and site.nix} to /etc/phylactery on the installed system."
  if [ -n "$CV_WIFI_NAME" ]; then
    cv_write_wifi_conf "/mnt/$CV_WIFI_CONF" || { echo_err "Writing /mnt/$CV_WIFI_CONF failed (above): the installed system would have no Wi-Fi."; exit 1; }
    echo_info "Wrote the Wi-Fi $CV_WIFI_NAME to /$CV_WIFI_CONF on the installed system."
  fi

  # Stage the first-boot key on the (unencrypted) ESP. The initrd reads it from
  # there to unlock unattended; after binding the TPM, tpm-auto-enroll removes its
  # slot from every volume and wipes it. The recovery passphrase never goes here.
  # Uppercase 8.3 name so the initrd's vfat driver reads it via the short entry.
  echo_info "Staging first-boot LUKS key on the ESP..."
  stage_firstboot_key /mnt/boot
  echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) installer" > "$RECORD_FILE"

  # Make the "firstboot" profile the boot default so the first boots unlock
  # unattended via the ESP key (the default profile has a clean, TPM-only
  # crypttab and no key file). tpm-auto-enroll clears this override after it
  # binds the TPM, before it removes the key, so the key-file profile never persists.
  echo_info "Selecting the first-boot profile as the boot default..."
  # lanzaboote ships each entry as a Unified Kernel Image at EFI/Linux/<id>.efi;
  # plain systemd-boot uses loader/entries/<id>.conf. Match the firstboot
  # specialisation in either layout. `|| true`: with `set -o pipefail` a no-match
  # grep would otherwise abort the installer - here it just warns and TPM
  # enrollment still proceeds (first boot would prompt once for the passphrase).
  FIRSTBOOT_ENTRY=$(
    { ls /mnt/boot/EFI/Linux/ 2>/dev/null; ls /mnt/boot/loader/entries/ 2>/dev/null; } \
      | grep -E -- '-specialisation-firstboot[-.]' | sort -V | tail -1
  ) || true
  if [ -n "$FIRSTBOOT_ENTRY" ] && set_default_boot_entry "$FIRSTBOOT_ENTRY"; then
    echo_info "First boot will use the unattended key-file profile ($FIRSTBOOT_ENTRY)."
  else
    echo_warn "Could not preselect the first-boot profile (efivars read-only?)."
    echo_warn "First boot may prompt once for the recovery passphrase below; TPM enrollment still proceeds."
  fi

  finish_install
}

# The end of an install: show the recovery passphrase, reboot when the operator has it.
# Nothing stores it, and from the second start on no slot can be added without it
# (docs/key-slots.md). So the answer asked for is one that takes reading it, and what was
# typed during the install is thrown away: an Enter waiting in the terminal used to
# answer "Press Enter to reboot" before the passphrase could be read.
finish_install() {
  local answer
  # -N takes whole lines and one without its Enter. It ends with an error when 0.1 s have
  # passed: nothing more is waiting.
  while read -rs -N 4096 -t 0.1 answer; do :; done
  echo ""
  echo_info "Installation complete!"
  echo ""
  echo "=============================================================="
  echo "  RECOVERY PASSPHRASE (write it down, store it safely):"
  echo "      $RECOVERY_PASSPHRASE"
  echo "  This is the only way back in if the TPM or board is replaced."
  echo ""
  echo "  Not saved? Run 'installer' again. Or, as root on the installed system before its"
  echo "  second start, replace it:"
  echo "    for d in /dev/disk/by-partlabel/{$(IFS=,; echo "${VOLUMES[*]}")}; do"
  echo "      cryptsetup luksAddKey --key-file /boot/LUKSKEY.BIN \$d &&   # asks for the new one"
  echo "      cryptsetup luksKillSlot --key-file /boot/LUKSKEY.BIN \$d 1  # removes the one above"
  echo "    done"
  echo "=============================================================="
  trap - EXIT
  echo ""
  echo "First boot from disk is UNATTENDED - the initrd unlocks via the staged key."
  echo "Then:"
  echo "  1. The system creates and enrolls Secure Boot keys into the firmware."
  echo "  2. Enable Secure Boot in the firmware if it is not already on."
  echo "  3. Reboot - tpm-auto-enroll binds the TPM, switches the boot"
  echo "     default to the clean TPM-only profile, and removes the first-boot"
  echo "     key: its slot on every volume and its file on the ESP;"
  echo "     every later boot auto-unlocks via the TPM, no password needed."
  echo ""
  # Point the firmware at the just-installed system so it doesn't boot the ISO
  # (or the firmware boot menu) again. A chroot nixos-install registers NO NVRAM
  # boot entry for the new system - bootctl/lanzaboote can't write one without a
  # live efivarfs - so there is nothing to "match"; guessing among existing
  # entries lands on the firmware's BootManagerMenu. Instead register our own
  # entry for the ESP's systemd-boot (exactly what `bootctl install` does on a
  # running system) and make it the next boot. All best-effort (`|| true`): a
  # non-zero efibootmgr under pipefail must never abort before the reboot below.
  if command -v efibootmgr &>/dev/null; then
    set_next_boot_to_esp || echo_warn "Could not set next boot to disk; pick it from the firmware menu."
  fi
  while :; do
    if ! read -r -p "Recovery passphrase saved? Type its last 4 characters to reboot: " answer; then
      echo ""
      echo_err "No answer, the input ended. Not rebooting. With the passphrase saved: umount -R /mnt; zpool export -a && reboot"
      return 1
    fi
    [ "$answer" != "${RECOVERY_PASSPHRASE: -4}" ] || break
    echo_warn "These are not the last 4 characters of $RECOVERY_PASSPHRASE"
  done
  if ! finalize_disk; then
    echo_err "Not rebooting: the first boot would refuse the pool. Fix the error above, then: zpool export -a && reboot"
    exit 1
  fi
  reboot
}

# Cleanly release the disk so the FIRST boot imports the pool. disko creates the
# ZFS pool while running under the ISO's hostid (00000000); if we don't export
# it, the installed system boots with a DIFFERENT hostId and ZFS refuses to
# import ("pool was previously in use from another system") without -f, dropping
# straight to emergency mode. Exporting clears that owner lock. Done right before
# reboot (after the question) so /mnt stays available until the very end. A failed
# unmount is printed and the export still tried (it can succeed regardless); a
# failed export returns 1 so the caller stops before the reboot.
finalize_disk() {
  local err
  echo_info "Unmounting and exporting the pool so the first boot is clean..."
  sync
  if ! err="$(umount -R /mnt 2>&1)"; then
    echo_warn "umount -R /mnt failed: $err"
    echo_warn "What holds it: fuser -vm /mnt"
  fi
  if ! err="$(zpool export -a 2>&1)"; then
    echo_err "zpool export -a failed: $err"
    echo_err "Release what holds the pool (fuser -vm /mnt; umount -R /mnt), or force it: zpool export -f <pool>"
    return 1
  fi
  sync
}

# confirm_and_install HOST PLAN...: what happens to each disk, the question, the install.
confirm_and_install() {
  local host="$1" confirm; shift
  echo ""
  phylactery-partitions check "$(layout "$host")" "$@" || return 1
  read -p "Continue? (yes/no): " confirm
  [ "$confirm" = "yes" ] && do_install "$host" "$@"
}

main_menu() {
  echo ""
  wait_for_network
  echo ""
  echo "========================================"
  echo "  Phylactery Installer"
  echo "========================================"
  MY_IP=$(get_my_ip)
  if [ -n "$MY_IP" ]; then
    echo "  SSH: ssh root@$MY_IP (password: root)"
  fi
  echo "========================================"
  echo ""
  # The cache to use (local proxy vs cache.nixos.org) is probed in do_install.
  
  show_disks
  
  echo "Found: $(detect_host)"
  echo ""
  echo "Select host to install:"
  echo "  1) terra (primary; 1 disk, or 2 for a ZFS data mirror)"
  echo "  2) luna (1 disk, backup server)"
  echo "  3) Shell (exit to command line)"
  echo ""
  
  read -p "Choice [1-3]: " choice
  
  case "$choice" in
    1)
      echo ""
      pick_disk terra disk1 "Select PRIMARY disk (boot + sys + data):" "" || return 1
      disk1="$PICKED_DISK"
      plans=("disk1:$PICKED_USE:$disk1")
      echo ""
      if [ "$(get_disks | grep -vFx "$disk1" | wc -l)" -eq 0 ]; then
        echo_warn "Only one disk present - installing terra without the data mirror."
        echo "    tank becomes a single-device pool. ZFS will still detect"
        echo "    corruption but cannot repair it until a second copy exists."
        echo "    Add the mirror later: docs/add-mirror-disk.md (needs the"
        echo "    recovery passphrase printed at the end of this install)."
      else
        read -p "Add a data mirror disk now? (yes/no): " want_mirror
        case "$want_mirror" in y|Y|yes|YES) want_mirror=yes ;; esac
        if [ "$want_mirror" = "yes" ]; then
          pick_disk terra disk2 "Select SECONDARY disk (data mirror):" "$disk1" || return 1
          plans+=("disk2:$PICKED_USE:$PICKED_DISK")
        else
          echo_warn "No mirror: tank becomes a single-device pool (docs/add-mirror-disk.md)."
        fi
      fi
      confirm_and_install terra "${plans[@]}"
      ;;
    2)
      echo ""
      pick_disk luna disk1 "Select disk (boot + sys + store):" "" || return 1
      confirm_and_install luna "disk1:$PICKED_USE:$PICKED_DISK"
      ;;
    3)
      echo ""
      echo "Exiting to shell. Run 'installer' to restart."
      exit 0
      ;;
    *)
      echo_err "Invalid choice"
      sleep 1
      main_menu
      ;;
  esac
}

# Entry point. Skipped when the file is sourced (e.g. by the setup-mode guard
# test), so only a direct run does the root check and partitions disks.
if [ "${BASH_SOURCE[0]}" = "${0}" ]; then
  if [ "$(id -u)" -ne 0 ]; then
    echo "This installer must be run as root. Use: sudo installer"
    exit 1
  fi
  main_menu
fi
