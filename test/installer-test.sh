#!/usr/bin/env bash
# The parts of bootstrap/installer.sh between disko and the reboot, with stubs for the
# tools that touch a disk. Catches: a first-boot key that would survive being passed
# through a shell variable (disko's passwordFile); a volume left without a recovery slot
# and not noticed, because isLuks exits 1 for a read error too; a second run replacing
# the key of the first; a staged key that opens nothing; an install that stops after the
# disks are erased and does not say that the machine has no usable system, or says so
# when nothing was erased; a reboot before the recovery passphrase was read, because an
# Enter typed during the install answered the question at its end; disks erased on a machine
# whose TPM the installed system cannot use, so that it stops at every start; a lab system
# installed without the marker that keeps its keys apart from production, or production with it;
# a disk that holds something else handed to disko, or another one than was chosen; a disk
# erased although the operator chose to install beside what it holds, or the reverse (#29).
# Writes to /tmp/config, /tmp/nixos-flake: run it in the nix sandbox (the flake check
# installer-functions).
# Usage: installer-test.sh /path/to/bootstrap/installer.sh MODULE...
#   MODULE: boot.initrd.availableKernelModules of the installed system
set -euo pipefail
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
fails=0
fail() { echo "FAIL: $1"; sed 's/^/    /' "$work/out"; fails=$((fails + 1)); }
says() { grep -qF -- "$1" "$work/out" || fail "$2: missing: $1"; }
says_not() { ! grep -qF -- "$1" "$work/out" || fail "$2: says: $1"; }

# shellcheck source=/dev/null
source "$1"
PASS_FILE="$work/luks-password" INSTALL_LOCK="$work/lock" RECORD_FILE="$work/mnt/record"
PARTLABEL_DIR="$work/by-partlabel"
mkdir "$PARTLABEL_DIR"
: > "$work/part2"; : > "$work/part3"
ln -s "$work/part2" "$PARTLABEL_DIR/sys"; ln -s "$work/part3" "$PARTLABEL_DIR/store"
export LAB_MARKER="$work/mnt/etc/phylactery/lab"

mkdir "$work/bin"
stub() { { printf '#!%s\n' "$BASH"; cat; } > "$work/bin/$1"; chmod +x "$work/bin/$1"; }
stub phylactery-partitions <<'S'
# test/test_partitions.py tests the real one. LOOK is what can be done with a disk.
echo "partitions $1 ${*: -1}" >> "$CALLS"
case "$1" in
  look) echo "the disk's screen" >&2; [ -n "${LOOK:-}" ] || { echo "==> cannot be read" >&2; exit 1; }; echo "$LOOK" ;;
  volumes) echo "sys store" ;;
  disks-json) echo "{}" ;;
  make) [ "${FAIL_AT:-}" != make ] || { echo "==> the table is not as it was" >&2; exit 1; } ;;
  *) echo "stub phylactery-partitions: unexpected call: $*" >&2; exit 9 ;;
esac
S
stub cryptsetup <<'S'
# UNREADABLE and REFUSES_KEY name a partition.
last="${*: -1}"
echo "$*" >> "$CALLS"
case "$1" in
  isLuks) [ "$last" != "${UNREADABLE:-}" ] ;;
  luksAddKey) ;;
  open) case "$*" in *LUKSKEY.BIN*) [ "$last" != "${REFUSES_KEY:-}" ] || { echo "No key available with this passphrase." >&2; exit 2; } ;; esac ;;
  *) echo "stub cryptsetup: unexpected call: $*" >&2; exit 9 ;;
esac
S
stub nix <<'S'
[ "${FAIL_AT:-}" != eval ] || { echo "error: attribute missing" >&2; exit 1; }
case "$*" in "store cat"*) echo "volume-check=1"; echo "lab=$PREBUILT_LAB" ;; *) echo "$DISKO" ;; esac
S
stub nix-store <<<'exit 0'
stub nixos-install <<'S'
if [ -s "$LAB_MARKER" ]; then echo "marked as a lab machine"; fi
[ "${FAIL_AT:-}" != nixos-install ] || { echo "error: disk full" >&2; exit 4; }
S
stub curl <<'S'
[ -n "${PREBUILT_LAB:-}" ] || exit 7
case "$*" in */disko-script-*) echo "$DISKO" ;; */toplevel-*) echo /nix/store/system ;; esac
S
stub ip <<<'exit 0'
printf 'echo disko ran # /dev/disk/by-id/a\n' > "$work/disko"
export CALLS="$work/calls" DISKO="$work/disko" PATH="$work/bin:$PATH"

# --- the first-boot key
create_firstboot_key > "$work/out" 2>&1 || fail "create_firstboot_key failed"
[ "$(stat -c '%s %a' "$PASS_FILE")" = "32 600" ] || fail "key: $(stat -c '%s bytes, mode %a' "$PASS_FILE")"
[ "$(tail -c 2 "$PASS_FILE" | od -An -tx1 | tr -d ' ')" = 000a ] || fail "key: does not end in NUL, newline"
cp "$PASS_FILE" "$work/first"; create_firstboot_key
! cmp -s "$work/first" "$PASS_FILE" || fail "key: the same for two installs"

# --- the recovery slot on every volume
add_recovery_slot sys store > "$work/out" 2>&1 || fail "two volumes: refused"
[ "${LUKS_PARTS[*]}" = "$work/part2 $work/part3" ] || fail "two volumes: ${LUKS_PARTS[*]}"
[ "$(grep -c '^luksAddKey' "$CALLS")" = 2 ] || fail "two volumes: $(grep -c '^luksAddKey' "$CALLS") slots added"
! grep -qF "$RECOVERY_PASSPHRASE" "$CALLS" || fail "the passphrase is in an argument list"
export UNREADABLE="$work/part3"
! add_recovery_slot sys store > "$work/out" 2>&1 || fail "a volume that isLuks could not read: accepted"
says "store ($work/part3) is not a LUKS volume, or was not readable" "unreadable volume"
unset UNREADABLE
! add_recovery_slot sys data2 > "$work/out" 2>&1 || fail "a volume without a partition: accepted"
says "No partition named data2" "volume without a partition"
! add_recovery_slot > "$work/out" 2>&1 || fail "no volume named: accepted"

# --- which disks disko's script may have
check_disko_script "$DISKO" disk1:whole:a disk2:beside:b > "$work/out" 2>&1 || fail "disko script with a, to erase a: refused"
! check_disko_script "$DISKO" disk1:whole:b > "$work/out" 2>&1 || fail "disko script with a, to erase b: accepted"
says "does not have the chosen disk b" "disko script of another disk"
! check_disko_script "$DISKO" disk1:beside:a > "$work/out" 2>&1 || fail "disko script with a, whose partitions stay: accepted"
says "has the whole disk a, whose other partitions are to stay" "disko script with a disk to keep"
! check_disko_script "$work/none" disk1:beside:a > "$work/out" 2>&1 || fail "disko script not readable: accepted"
says "failed (grep: exit 2)" "disko script not readable"

# --- what is done with a chosen disk
select_disk() { echo a; }
# pick LOOK ANSWERS: PICKED_USE, or refused
pick() { LOOK="$1" pick_disk luna disk1 "" "" <<< "$2" > "$work/out" 2>&1 && echo "$PICKED_USE" || echo refused; }
[ "$(pick whole "")" = whole ] || fail "empty disk: not erased without a question"
says_not "This disk [" "empty disk"
[ "$(pick "beside whole other" 1)" = beside ] || fail "disk with room, answer 1"
says "the disk's screen" "disk with room"
[ "$(pick "beside whole other" 2)" = whole ] || fail "disk with room, answer 2"
[ "$(pick "whole other" 1)" = whole ] || fail "disk without room, answer 1"
[ "$(pick "whole other" $'0\n4\nx\n\n1')" = whole ] || fail "disk without room, wrong answers first"
[ "$(grep -c "Invalid choice (must be 1-2)" "$work/out")" = 4 ] || fail "wrong answers: not said four times"
[ "$(pick "beside whole other" $'3\n1')" = beside ] || fail "another disk, then answer 1"
[ "$(grep -c "Selected: a" "$work/out")" = 2 ] || fail "another disk: not asked again"
[ "$(pick "beside whole other" 3)" = refused ] || fail "input ended: accepted"
[ "$(pick "new" "")" = refused ] || fail "an answer of phylactery-partitions that is not known: accepted"

# --- the copy on the ESP
add_recovery_slot sys store > "$work/out" 2>&1
stage_firstboot_key "$work/mnt/boot" > "$work/out" 2>&1 || fail "staging failed"
cmp "$PASS_FILE" "$work/mnt/boot/LUKSKEY.BIN" || fail "the staged copy differs"
export REFUSES_KEY="$work/part3"
! stage_firstboot_key "$work/mnt/boot" > "$work/out" 2>&1 || fail "a staged key that opens one volume only: accepted"
says "LUKSKEY.BIN does not open $work/part3" "staged key"
unset REFUSES_KEY

# --- the TPM, before the disks are touched
installer="$1"; shift
initrd_modules=" ${*//-/_} "
for module in $INITRD_TPM_MODULES; do
  case "$initrd_modules" in *" $module "*) ;; *) : > "$work/out"; fail "INITRD_TPM_MODULES has $module, the initrd of modules/tpm-unlock.nix does not:$initrd_modules" ;; esac
done
# machine WHAT...: a machine that has acpi (the firmware's table), dev (/dev/tpmrm0), sha256
# (that PCR bank), and the driver of the last argument
machine() {
  rm -rf "$work/sys" "$work/dev"; mkdir -p "$work/sys/firmware/acpi/tables" "$work/dev"
  SYSFS_DIR="$work/sys" DEV_DIR="$work/dev"
  local tpm="$work/sys/class/tpm/tpm0" x
  for x in "$@"; do
    case "$x" in
      acpi) : > "$work/sys/firmware/acpi/tables/TPM2" ;;
      dev) : > "$work/dev/tpmrm0"; mkdir -p "$tpm" ;;
      sha256) mkdir -p "$tpm/pcr-sha256"; : > "$tpm/pcr-sha256/15" ;;
      *) mkdir -p "$work/sys/module/$x" "$tpm/device/driver"; ln -s "$work/sys/module/$x" "$tpm/device/driver/module" ;;
    esac
  done
}
tpm_case() { ( require_usable_tpm ) > "$work/out" 2>&1; }
machine; tpm_case || fail "no TPM listed: refused"
machine acpi dev sha256 tpm_crb; tpm_case || fail "a TPM that works: refused"
machine acpi dev sha256; tpm_case || fail "a TPM whose driver is built into the kernel: refused"
machine acpi; ! tpm_case || fail "a listed TPM without a device: accepted"
says "The firmware lists a TPM, and Linux has no working device for it." "listed TPM without a device"
machine acpi dev tpm_tis; ! tpm_case || fail "no SHA-256 PCRs: accepted"
says "The TPM has no SHA-256 PCRs" "no SHA-256 PCRs"
says "switch its SHA-256 PCR bank on" "no SHA-256 PCRs"
machine acpi dev sha256 tpm_tis_spi; ! tpm_case || fail "a driver that the initrd lacks: accepted"
says "This machine's TPM works through the kernel module tpm_tis_spi" "driver that the initrd lacks"

# --- do_install up to the failure, in a process of its own as on the stick. Its exit
# code is taken with $?: behind || or ! bash would switch the installer's set -e off.
PLAN=disk1:whole:a
install_run() {
  set +e
  (
    set -e
    require_secureboot_setup_mode() { :; }
    cv_mount() { return 1; }
    cp() { case "$*" in *nixos-installer*) mkdir -p "$FLAKE_DIR/hosts/luna" ;; *) command cp "$@" ;; esac; }
    do_install luna "$PLAN"
  ) > "$work/out" 2>&1 < /dev/null
  rc=$?
  set -e
}
machine acpi
install_run
[ "$rc" = 1 ] || fail "TPM not usable: exit $rc"
says "The disks were not touched." "TPM not usable"
says_not "Installing luna" "TPM not usable"
says_not "disko ran" "TPM not usable"
machine acpi dev sha256 tpm_tis
FAIL_AT=eval install_run
[ "$rc" = 1 ] || fail "evaluation failed: exit $rc"
says_not "The install stopped before its end" "nothing erased yet"
FAIL_AT=nixos-install install_run
[ "$rc" = 4 ] || fail "nixos-install failed: exit $rc, expected its 4"
says "The install stopped before its end (exit 4" "nixos-install failed"
says "a: erased, and no usable system on it." "nixos-install failed"
says "Run 'installer' again" "nixos-install failed"
FAIL_AT=make install_run
[ "$rc" = 1 ] || fail "partitions not made: exit $rc"
says "before a disk was erased or a partition formatted" "partitions not made"
says_not "disko ran" "partitions not made"
says_not "erased, and no usable system" "partitions not made"
PLAN=disk1:beside:a install_run
[ "$rc" = 1 ] || fail "disko would erase a disk that is to stay: exit $rc"
says_not "disko ran" "disko would erase a disk that is to stay"
echo 'echo disko ran # /dev/disk/by-partlabel/sys' > "$work/disko-beside"
PLAN=disk1:beside:a DISKO="$work/disko-beside" FAIL_AT=nixos-install install_run
[ "$rc" = 4 ] || fail "beside, nixos-install failed: exit $rc"
says "disko ran" "beside, nixos-install failed"
says "a: no usable system in phylactery's partitions. The others were not touched." "beside, nixos-install failed"
says_not "a: erased" "beside, nixos-install failed"
FAIL_AT=nixos-install install_run
says_not "$RECOVERY_PASSPHRASE" "nixos-install failed"
says_not "marked as a lab machine" "production"
PHYLACTERY_LAB=1 FAIL_AT=nixos-install install_run
says "marked as a lab machine" "PHYLACTERY_LAB=1"
rm "$LAB_MARKER"
for PREBUILT_LAB in 1 0; do   # the e2e's way: the system comes from its cache
  export PREBUILT_LAB
  LOCAL_CACHE=cache FAIL_AT=nixos-install install_run
  says "Installing NixOS (pre-built system: /nix/store/system)" "pre-built, lab=$PREBUILT_LAB"
  if [ "$PREBUILT_LAB" = 1 ]; then says "marked as a lab machine" "pre-built lab system"; rm "$LAB_MARKER"
  else says_not "marked as a lab machine" "pre-built production system"; fi
done
unset PREBUILT_LAB
UNREADABLE="$work/part3" install_run
[ "$rc" = 1 ] || fail "volume missing: exit $rc"
says "The install stopped before its end (exit 1" "volume missing"
says_not "Installing NixOS" "volume missing"

cp "$PASS_FILE" "$work/first"
flock "$INSTALL_LOCK" sleep 20 & holder=$!
until ! flock -n "$INSTALL_LOCK" true; do kill -0 "$holder"; sleep 0.1; done
install_run
pkill -P "$holder"; wait "$holder" || true   # the sleep of this test
[ "$rc" = 1 ] || fail "second run: exit $rc"
says "Another installer run is at work on this machine" "second run"
says_not "The install stopped before its end" "second run"
cmp -s "$work/first" "$PASS_FILE" || fail "second run: replaced the key of the first"

# --- the end of the install, on a terminal as on the stick
stub umount <<<'echo "umount $*" >> "$CALLS"'
stub zpool <<<'echo "zpool $*" >> "$CALLS"'
stub reboot <<<'echo reboot >> "$CALLS"'
cat > "$work/finish" <<'S'
source "$INSTALLER"
RECOVERY_PASSPHRASE=0123456789 VOLUMES=(sys data1)
echo installing
for _ in $(seq 100); do [ ! -e "$TYPED" ] || break; sleep 0.1; done
finish_install
S
mkfifo "$work/keys"
question="Type its last 4 characters to reboot"
# seen TEXT [TIMES]: wait until the terminal shows it on that many lines
seen() {
  local _
  for _ in $(seq 100); do
    [ "$(grep -cF -- "$1" "$work/out")" -lt "${2:-1}" ] || return 0
    sleep 0.1
  done
  fail "end of the install: not shown ${2:-1} times within 10 s: $1 (commands run: $(tr '\n' ';' < "$CALLS"))"
}
# finish_start KEYS: begin with KEYS already in the terminal's buffer, stop at the question
finish_start() {
  rm -f "$work/typed"; : > "$CALLS"; : > "$work/out"
  INSTALLER="$1" TYPED="$work/typed" script -qec "$BASH $work/finish" /dev/null < "$work/keys" > "$work/out" 2>&1 & term=$!
  exec 8> "$work/keys"
  seen installing
  printf '%b' "$2" >&8
  [ -z "$2" ] || seen ab   # the terminal's echo: they are in its buffer
  touch "$work/typed"
  seen "$question"
}
# finish_end: the terminal closes; its exit code in rc
finish_end() { rc=0; wait "$term" || rc=$?; exec 8>&-; }

finish_start "$installer" '\nab'
says "0123456789" "Enter typed during the install"
says "for d in /dev/disk/by-partlabel/{sys,data1}; do" "Enter typed during the install"
[ ! -s "$CALLS" ] || fail "Enter typed during the install: went on without an answer: $(tr '\n' ';' < "$CALLS")"
printf '6789\n' >&8
finish_end
says_not "These are not" "Enter typed during the install"
[ "$rc:$(tr '\n' ';' < "$CALLS")" = "0:umount -R /mnt;zpool export -a;reboot;" ] || fail "right answer: exit $rc, $(tr '\n' ';' < "$CALLS")"

finish_start "$installer" ""
printf '\n' >&8; seen "$question" 2
printf '0123\n' >&8; seen "$question" 3
says "$question: 0123" "wrong answers: typed without an echo"
[ "$(grep -c "These are not the last 4 characters of 0123456789" "$work/out")" = 2 ] || fail "wrong answers: not said twice"
[ ! -s "$CALLS" ] || fail "wrong answers: went on: $(tr '\n' ';' < "$CALLS")"
printf '\004' >&8   # Ctrl-D
finish_end
[ "$rc" = 1 ] || fail "input ended: exit $rc"
says "Not rebooting" "input ended"
[ ! -s "$CALLS" ] || fail "input ended: went on: $(tr '\n' ';' < "$CALLS")"

[ "$fails" = 0 ] || { echo "$fails checks failed"; exit 1; }
echo "PASS: installer functions"
