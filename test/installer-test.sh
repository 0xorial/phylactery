#!/usr/bin/env bash
# The parts of bootstrap/installer.sh between disko and the reboot, with stubs for the
# tools that touch a disk. Catches: a first-boot key that would survive being passed
# through a shell variable (disko's passwordFile); a volume left without a recovery slot
# and not noticed, because isLuks exits 1 for a read error too; a second run replacing
# the key of the first; a staged key that opens nothing; an install that stops after the
# disks are erased and does not say that the machine has no usable system, or says so
# when nothing was erased.
# Writes to /tmp/config, /tmp/nixos-flake: run it in the nix sandbox (the flake check
# installer-functions).
# Usage: installer-test.sh /path/to/bootstrap/installer.sh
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
echo "$DISKO"
S
stub nixos-install <<'S'
[ "${FAIL_AT:-}" != nixos-install ] || { echo "error: disk full" >&2; exit 4; }
S
stub curl <<<'exit 7'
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
FAIL_AT=eval install_run
[ "$rc" = 1 ] || fail "evaluation failed: exit $rc"
says_not "The install stopped before its end" "nothing erased yet"
FAIL_AT=nixos-install install_run
[ "$rc" = 4 ] || fail "nixos-install failed: exit $rc, expected its 4"
says "The install stopped before its end (exit 4" "nixos-install failed"
says "a: erased, and no usable system on it." "nixos-install failed"
says "Run 'installer' again" "nixos-install failed"
says_not "$RECOVERY_PASSPHRASE" "nixos-install failed"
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

[ "$fails" = 0 ] || { echo "$fails checks failed"; exit 1; }
echo "PASS: installer functions"
