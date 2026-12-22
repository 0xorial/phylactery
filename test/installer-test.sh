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
# installed without the marker that keeps its keys apart from production, or production with it.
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
export LAB_MARKER="$work/mnt/etc/phylactery/lab"

mkdir "$work/bin"
stub() { { printf '#!%s\n' "$BASH"; cat; } > "$work/bin/$1"; chmod +x "$work/bin/$1"; }
stub lsblk <<'S'
# Two partitions on every disk but the one called empty.
case "$*" in
  *by-id/empty) echo "/dev/empty disk" ;;
  *) d="${*: -1}"; d="${d##*/}"; printf '/dev/%s disk\n/dev/%s1 part\n/dev/%s2 part\n/dev/%s3 part\n' "$d" "$d" "$d" "$d" ;;
esac
S
stub cryptsetup <<'S'
# Partition 1 is the ESP; UNREADABLE and REFUSES_KEY name a partition.
last="${*: -1}"
echo "$*" >> "$CALLS"
case "$1" in
  isLuks) case "$last" in *1) exit 1 ;; esac; [ "$last" != "${UNREADABLE:-}" ] ;;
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
printf 'echo disko ran\n' > "$work/disko"
export CALLS="$work/calls" DISKO="$work/disko" PATH="$work/bin:$PATH"

# --- the first-boot key
create_firstboot_key > "$work/out" 2>&1 || fail "create_firstboot_key failed"
[ "$(stat -c '%s %a' "$PASS_FILE")" = "32 600" ] || fail "key: $(stat -c '%s bytes, mode %a' "$PASS_FILE")"
[ "$(tail -c 2 "$PASS_FILE" | od -An -tx1 | tr -d ' ')" = 000a ] || fail "key: does not end in NUL, newline"
cp "$PASS_FILE" "$work/first"; create_firstboot_key
! cmp -s "$work/first" "$PASS_FILE" || fail "key: the same for two installs"

# --- the recovery slot on every volume
add_recovery_slot 2 a > "$work/out" 2>&1 || fail "one disk, two volumes: refused"
[ "${LUKS_PARTS[*]}" = "/dev/a2 /dev/a3" ] || fail "one disk: volumes ${LUKS_PARTS[*]}"
[ "$(grep -c '^luksAddKey' "$CALLS")" = 2 ] || fail "one disk: $(grep -c '^luksAddKey' "$CALLS") slots added"
! grep -qF "$RECOVERY_PASSPHRASE" "$CALLS" || fail "the passphrase is in an argument list"
export UNREADABLE=/dev/a3
! add_recovery_slot 2 a "" > "$work/out" 2>&1 || fail "a volume that isLuks could not read: accepted"
says "1 LUKS partitions found on a , expected 2: /dev/a2." "unreadable volume"
unset UNREADABLE
! add_recovery_slot 3 a empty > "$work/out" 2>&1 || fail "a second disk without partitions: accepted"
says "expected 3" "second disk without partitions"

# --- the copy on the ESP
add_recovery_slot 2 a > "$work/out" 2>&1
stage_firstboot_key "$work/mnt/boot" > "$work/out" 2>&1 || fail "staging failed"
cmp "$PASS_FILE" "$work/mnt/boot/LUKSKEY.BIN" || fail "the staged copy differs"
export REFUSES_KEY=/dev/a3
! stage_firstboot_key "$work/mnt/boot" > "$work/out" 2>&1 || fail "a staged key that opens one volume only: accepted"
says "LUKSKEY.BIN does not open /dev/a3" "staged key"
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
install_run() {
  set +e
  (
    set -e
    require_secureboot_setup_mode() { :; }
    cv_mount() { return 1; }
    cp() { case "$*" in *nixos-installer*) mkdir -p "$FLAKE_DIR/hosts/luna" ;; *) command cp "$@" ;; esac; }
    do_install luna a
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
UNREADABLE=/dev/a3 install_run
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
