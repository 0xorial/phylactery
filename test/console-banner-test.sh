#!/usr/bin/env bash
# Drives phylactery-console-banner (modules/console-banner.nix) with fake
# efivars and a stub cryptsetup. Catches: a LUKS header or firmware variable
# that could not be read being shown as "unbound" / "OFF" (the wording before
# #22 item 4); a volume with a third key slot, or without a recovery slot, being
# shown as SECURED (#13); and the regular stages changing.
# Usage: console-banner-test.sh /path/to/phylactery-console-banner
set -euo pipefail
banner="$1"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
g=8be4df61-93ca-11d2-aa0d-00e098032b8c

mkdir -p "$work/bin"
printf '#!%s\n' "$BASH" > "$work/bin/cryptsetup"   # the build sandbox has no /usr/bin/env
cat >> "$work/bin/cryptsetup" <<'STUB'
# luksDump --dump-json-metadata DEVICE, the last argument naming the slots:
# *-bound recovery 1 + TPM 2; *-unbound first-boot 0 + recovery 1, no token;
# *-stale a token whose slot was killed; *-extra first-boot 0 still there;
# *-twotpm two TPM slots; *-norecovery the TPM slot alone; else an error.
[ "$1 $2" = "luksDump --dump-json-metadata" ] || { echo "stub cryptsetup: unexpected call: $*" >&2; exit 1; }
slot() { printf '"%s":{"type":"luks2"}' "$1"; }
tpm() { printf '"%s":{"type":"systemd-tpm2","keyslots":[%s]}' "$1" "$2"; }
case "$3" in
  *-bound) echo "{\"keyslots\":{$(slot 1),$(slot 2)},\"tokens\":{$(tpm 0 '"2"')}}" ;;
  *-unbound) echo "{\"keyslots\":{$(slot 0),$(slot 1)},\"tokens\":{}}" ;;
  *-stale) echo "{\"keyslots\":{$(slot 1)},\"tokens\":{$(tpm 0 '')}}" ;;
  *-extra) echo "{\"keyslots\":{$(slot 0),$(slot 1),$(slot 2)},\"tokens\":{$(tpm 0 '"2"')}}" ;;
  *-twotpm) echo "{\"keyslots\":{$(slot 1),$(slot 2),$(slot 10)},\"tokens\":{$(tpm 0 '"2"'),$(tpm 1 '"10"')}}" ;;
  *-norecovery) echo "{\"keyslots\":{$(slot 2)},\"tokens\":{$(tpm 0 '"2"')}}" ;;
  *) echo "Device $3 is not a valid LUKS device." >&2; exit 1 ;;
esac
STUB
chmod +x "$work/bin/cryptsetup"

fails=0
key="$work/no-key"
# run NAME SB(1|0|dir|absent) -- DEVICES... ; then expect lines
run() {
  local name="$1" sb="$2"; shift 3
  rm -rf "$work/efi"; mkdir -p "$work/efi"
  case "$sb" in
    dir) mkdir "$work/efi/SecureBoot-$g" ;;           # od fails on it: a read error
    absent) ;;
    *) printf "\x07\x00\x00\x00\x0$sb" > "$work/efi/SecureBoot-$g" ;;
  esac
  printf '\x07\x00\x00\x00\x00' > "$work/efi/SetupMode-$g"
  PATH="$work/bin:$PATH" EFIVARS_DIR="$work/efi" ISSUE_FILE="$work/issue" KEY_FILE="$key" \
    "$banner" "$@" 2>"$work/stderr"
  current="$name"
}
expect() {
  if ! grep -qF -- "$1" "$work/issue"; then
    echo "FAIL [$current]: missing: $1"; sed 's/^/    /' "$work/issue"; fails=$((fails + 1))
  fi
}

run "header not read" 1 -- sys1=/dev/x-bound data2=/dev/x-broken
expect "NOT READ: the LUKS header of data2 could not be read; the enrollment state is not known."
expect "TPM-bound: sys1; data2 not read"
grep -q "phylactery-luks-slots /dev/x-broken (data2) failed" "$work/stderr" || { echo "FAIL [$current]: no error on stderr"; fails=$((fails + 1)); }

run "two headers not read" 1 -- sys1=/dev/x-broken data2=/dev/x-broken
expect "NOT READ: the LUKS headers of sys1 and data2 could not be read"
expect "TPM-bound: none; sys1 data2 not read"

run "SecureBoot not read" dir -- sys1=/dev/x-bound
expect "NOT READ: the firmware variable SecureBoot could not be read"
expect "Secure Boot: not read"

run "unbound" 1 -- sys1=/dev/x-bound data2=/dev/x-unbound
expect "BOOT 2 - INCOMPLETE: Secure Boot enforcing, but TPM binding did not finish (unbound: data2; key file gone)."
expect "TPM-bound: sys1; data2 unbound"

run "secured" 1 -- sys1=/dev/x-bound data2=/dev/x-bound
expect "SECURED: Secure Boot enforcing, TPM-only unlock, no key on disk."
expect "Secure Boot: enforcing   profile: default   TPM-bound: all"

run "not enforcing, header not read" 0 -- sys1=/dev/x-bound data2=/dev/x-broken
expect "BOOT 1 done: Secure Boot keys enrolled, Secure Boot not enforcing yet."
expect "Secure Boot: OFF"

run "token without its slot" 1 -- sys1=/dev/x-bound data2=/dev/x-stale
expect "BOOT 2 - INCOMPLETE: Secure Boot enforcing, but TPM binding did not finish (unbound: data2; key file gone)."

run "extra slot" 1 -- sys1=/dev/x-bound data2=/dev/x-extra
expect "EXTRA KEY SLOT: data2 (TPM slots 2, other slots 0,1); a key besides the recovery passphrase and the TPM may open it."
expect "NEXT: cryptsetup open --test-passphrase -v /dev/x-extra names the recovery passphrase's slot"
expect "TPM-bound: all"

run "two TPM slots" 1 -- sys1=/dev/x-twotpm
expect "EXTRA KEY SLOT: sys1 (TPM slots 2,10, other slots 1);"

run "no recovery slot, before an extra slot" 1 -- sys1=/dev/x-norecovery data2=/dev/x-extra
expect "NO RECOVERY SLOT: only the TPM opens sys1; a TPM or board failure loses the data."
expect "NEXT: systemd-cryptenroll --unlock-tpm2-device=auto --password /dev/x-norecovery"

key="$work/key"; : > "$key"
run "bound, key file still there" 1 -- sys1=/dev/x-extra
expect "BOOT 2 - INCOMPLETE: every volume is TPM-bound, but the first-boot key is still on the ESP."
if grep -q "Still boots via the ESP key" "$work/issue"; then
  echo "FAIL [$current]: claims the box boots via the ESP key"; fails=$((fails + 1))
fi
run "unbound, key file still there" 1 -- sys1=/dev/x-unbound
expect "Still boots via the ESP key until this is fixed."

[ "$fails" = 0 ] || { echo "$fails failure(s)"; exit 1; }
echo "PASS: console banner, 12 cases"
