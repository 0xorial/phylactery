#!/usr/bin/env bash
# Negative test for the installer's HARD Secure Boot setup-mode requirement.
#
# A full e2e negative (boot the ISO on user-mode firmware) is impossible: in
# user mode SB enforces, and the firmware would reject the unsigned installer
# ISO before it ever runs - so we could never observe the installer's own
# refusal. Instead we source installer.sh and call its guard against a FAKE
# efivars dir (EFIVARS_DIR override), faking each firmware state byte-for-byte.
#
# Proves: user mode -> refuse, no SB vars -> refuse, setup mode -> pass,
# explicit override -> pass.
set -euo pipefail

repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
g=8be4df61-93ca-11d2-aa0d-00e098032b8c
fake="$(mktemp -d)"
trap 'rm -rf "$fake"' EXIT

# 4-byte efivar attribute header (NV+BS+RT = 0x07) + 1 value byte.
write_var() { printf '\x07\x00\x00\x00%b' "$2" > "$fake/$1-$g"; }

# Source the installer for its functions only; the entry-point guard keeps it
# from running the menu, and there is no top-level root check anymore.
# shellcheck source=/dev/null
source "$repo/bootstrap/installer.sh"

# Run the guard in a subshell so its `exit 1` can't kill this test.
guard() { ( EFIVARS_DIR="$fake" require_secureboot_setup_mode ) >"$fake/out" 2>&1; }
fail() { echo "FAIL: $1"; echo "--- guard output ---"; cat "$fake/out"; exit 1; }

# 1) user mode (SetupMode=0) -> must refuse.
write_var SetupMode '\x00'; write_var SecureBoot '\x01'
guard && fail "accepted user mode (SetupMode=0)"
grep -q "NOT in setup mode" "$fake/out" || fail "user mode: wrong/missing message"

# 2) firmware without Secure Boot (no SetupMode var) -> must refuse.
rm -f "$fake/SetupMode-$g"
guard && fail "accepted firmware with no SetupMode variable"
grep -q "does not expose Secure Boot" "$fake/out" || fail "no-SB: wrong/missing message"

# 3) setup mode (SetupMode=1) -> must pass.
write_var SetupMode '\x01'; write_var SecureBoot '\x00'
guard || fail "rejected setup mode (SetupMode=1)"
grep -q "setup mode detected" "$fake/out" || fail "setup mode: missing confirmation"

# 4) explicit override accepts an unsecured install even in user mode.
write_var SetupMode '\x00'
( EFIVARS_DIR="$fake" INSTALLER_ALLOW_NO_SECUREBOOT=1 require_secureboot_setup_mode ) \
  >"$fake/out" 2>&1 || fail "override did not bypass the check"
grep -q "skipping the Secure Boot setup-mode check" "$fake/out" || fail "override: missing warning"

echo "PASS: installer enforces SB setup mode (refuses user mode / no-SB; passes setup mode; honors override)"
