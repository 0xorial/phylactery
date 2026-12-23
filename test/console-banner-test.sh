#!/usr/bin/env bash
# Drives phylactery-console-banner (modules/console-banner.nix) and what
# tpm-unlock-status runs (modules/unlock-status.nix) with fake efivars and a stub
# cryptsetup, both on every case. Catches: a LUKS header or firmware variable
# that could not be read being shown as "unbound" / "OFF" (the wording before
# #22 item 4); a volume with a third key slot, or without a recovery slot, being
# shown as SECURED (#13), or an install whose recovery passphrase may lie on the ESP
# (#13); a TPM slot bound to PCR 7 alone, or a boot that did not check its volumes,
# being shown as SECURED (#12); a re-key that is not finished being shown as SECURED, or
# its steps with the text of another state (#17); the one passing where the other does
# not; and the regular stages changing.
# Usage: console-banner-test.sh PHYLACTERY-CONSOLE-BANNER PHYLACTERY-UNLOCK-STATUS
set -euo pipefail
banner="$1" status="$2"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
g=8be4df61-93ca-11d2-aa0d-00e098032b8c

mkdir -p "$work/bin"
printf '#!%s\n' "$BASH" > "$work/bin/cryptsetup"   # the build sandbox has no /usr/bin/env
cat >> "$work/bin/cryptsetup" <<'STUB'
# luksDump --dump-json-metadata DEVICE, the last argument naming the slots:
# *-bound recovery 1 + TPM 2; *-unbound first-boot 0 + recovery 1, no token;
# *-stale a token whose slot was killed; *-extra first-boot 0 still there;
# *-twotpm two TPM slots; *-norecovery the TPM slot alone; *-pcr7 as -bound, the
# TPM slot bound to PCR 7 alone; *-fido the TPM slot and one of a FIDO2 key; else an error.
[ "$1 $2" = "luksDump --dump-json-metadata" ] || { echo "stub cryptsetup: unexpected call: $*" >&2; exit 1; }
slot() { printf '"%s":{"type":"luks2"}' "$1"; }
tpm() { printf '"%s":{"type":"systemd-tpm2","keyslots":[%s],"tpm2-pcrs":[%s]}' "$1" "$2" "${3:-7,12,13,15}"; }
case "$3" in
  *-bound) echo "{\"keyslots\":{$(slot 1),$(slot 2)},\"tokens\":{$(tpm 0 '"2"')}}" ;;
  *-pcr7) echo "{\"keyslots\":{$(slot 1),$(slot 2)},\"tokens\":{$(tpm 0 '"2"' 7)}}" ;;
  *-unbound) echo "{\"keyslots\":{$(slot 0),$(slot 1)},\"tokens\":{}}" ;;
  *-stale) echo "{\"keyslots\":{$(slot 1)},\"tokens\":{$(tpm 0 '')}}" ;;
  *-extra) echo "{\"keyslots\":{$(slot 0),$(slot 1),$(slot 2)},\"tokens\":{$(tpm 0 '"2"')}}" ;;
  *-twotpm) echo "{\"keyslots\":{$(slot 1),$(slot 2),$(slot 10)},\"tokens\":{$(tpm 0 '"2"'),$(tpm 1 '"10"')}}" ;;
  *-norecovery) echo "{\"keyslots\":{$(slot 2)},\"tokens\":{$(tpm 0 '"2"')}}" ;;
  *-fido) echo "{\"keyslots\":{$(slot 1),$(slot 2)},\"tokens\":{$(tpm 0 '"2"'),\"1\":{\"type\":\"systemd-fido2\",\"keyslots\":[\"1\"]}}}" ;;
  *) echo "Device $3 is not a valid LUKS device." >&2; exit 1 ;;
esac
STUB
printf '#!%s\n' "$BASH" > "$work/bin/phylactery-volume-list"
cat >> "$work/bin/phylactery-volume-list" <<'STUB'
# slots NAME=DEVICE...: *-misfit does not fit the list, *-nolist is an error.
[ "$1" = slots ] || { echo "stub phylactery-volume-list: unexpected call: $*" >&2; exit 1; }
shift
for pair in "$@"; do
  case "$pair" in
    *-nolist-bound) echo "phylactery-volume-list: there is no volume list" >&2; exit 1 ;;
    *-misfit-bound) echo "${pair%%=*} other" ;;
    *) echo "${pair%%=*} fits" ;;
  esac
done
STUB
chmod +x "$work/bin/cryptsetup" "$work/bin/phylactery-volume-list"

fails=0
key="$work/no-key"
check="$work/check"
printf 'state=checked\nreason=\n' > "$check"
record="$work/record"; : > "$record"
rekey="$work/rekey"   # the tool's directory: there while the Secure Boot keys are being replaced
setup=0   # SetupMode: a value, dir or absent
pk=""     # the platform key: there or none, empty, dir; "": there unless SetupMode is 1
cases=0
# efivar NAME VALUE(1|0|dir|absent)
efivar() {
  case "$2" in
    dir) mkdir "$work/efi/$1-$g" ;;           # od fails on it: a read error
    absent) ;;
    *) printf "\x07\x00\x00\x00\x0$2" > "$work/efi/$1-$g" ;;
  esac
}
# run NAME SB(1|0|dir|absent) -- DEVICES... ; then expect lines of the banner, and
# passes or fails_with lines of tpm-unlock-status
run() {
  local name="$1" sb="$2"; shift 3
  cases=$((cases + 1))
  rm -rf "$work/efi"; mkdir -p "$work/efi"
  efivar SecureBoot "$sb"; efivar SetupMode "$setup"
  case "${pk:-$setup}" in
    1|none) ;;
    empty) : > "$work/efi/PK-$g" ;;
    dir) mkdir "$work/efi/PK-$g" ;;
    *) printf '\x27\x00\x00\x00 list' > "$work/efi/PK-$g" ;;
  esac
  current="$name"
  export EFIVARS_DIR="$work/efi" ISSUE_FILE="$work/issue" KEY_FILE="$key" CHECK_FILE="$check" RECORD_FILE="$record" REKEY_DIR="$rekey"
  PATH="$work/bin:$PATH" "$banner" "$@" 2>"$work/stderr"
  rc=0; PATH="$work/bin:$PATH" "$status" "$@" >"$work/status" 2>&1 || rc=$?
  # Whatever the case: SECURED on the screen and a passed unit go together, but for the
  # reboot that a finished boot 2 still asks for.
  case "$(sed -n 2p "$work/issue")|$rc" in
    "SECURED: "*"|0"|"TPM BOUND, no first-boot key left"*"|0") ;;
    "SECURED: "*"|1") wrong "the banner says SECURED, tpm-unlock-status fails" ;;
    *"|0") wrong "tpm-unlock-status passes, the banner does not say SECURED" ;;
    *"|1") ;;
    *) wrong "tpm-unlock-status exited $rc" ;;
  esac
}
wrong() { echo "FAIL [$current]: $1"; sed 's/^/    /' "$work/issue" "$work/status"; fails=$((fails + 1)); }
passes() { [ "$rc" = 0 ] || wrong "tpm-unlock-status exited $rc"; }
fails_with() {
  [ "$rc" = 1 ] || wrong "tpm-unlock-status exited $rc, expected 1"
  grep -qF -- "$1" "$work/status" || wrong "tpm-unlock-status, missing: $1"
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
fails_with "data2 (/dev/x-broken): the LUKS header was not read"

run "two headers not read" 1 -- sys1=/dev/x-broken data2=/dev/x-broken
expect "NOT READ: the LUKS headers of sys1 and data2 could not be read"
expect "TPM-bound: none; sys1 data2 not read"

run "SecureBoot not read" dir -- sys1=/dev/x-bound
expect "NOT READ: the firmware variable SecureBoot could not be read"
expect "Secure Boot: not read"
fails_with "Secure Boot was not read: reading the firmware variable SecureBoot failed"

run "SecureBoot not there" absent -- sys1=/dev/x-bound
expect "NOT READ: the firmware variable SecureBoot could not be read"
expect "Secure Boot: not read"
fails_with "Secure Boot was not read: the firmware variable SecureBoot is not there"

setup=dir
run "SetupMode not read" 0 -- sys1=/dev/x-unbound
expect "NOT READ: the firmware variable SetupMode could not be read"
expect "Secure Boot: OFF"
setup=absent
run "SetupMode not there" 0 -- sys1=/dev/x-unbound
expect "NOT READ: the firmware variable SetupMode could not be read"
setup=1
run "setup mode" 0 -- sys1=/dev/x-unbound
expect "BOOT 1 - PROBLEM: Secure Boot keys did NOT enroll (firmware still in setup mode)."
pk=there
run "enrolled in this boot, SetupMode reads 1 until the next start" 0 -- sys1=/dev/x-unbound
expect "BOOT 1 done: Secure Boot keys enrolled, Secure Boot not enforcing yet."

# phylactery-sb-rekey --undo after its first run deleted the platform key: every slot fits this boot's PCR 7.
while IFS='|' read -r name setup pk device; do
  run "no platform key: $name" 1 -- "sys1=$device"
  case "$setup" in 1) step="systemctl restart secureboot-enroll, then reboot" ;; *) step="reboot; that start puts the keys in; then reboot once more" ;; esac
  expect "NO PLATFORM KEY in the firmware: the next start has Secure Boot off and waits for the recovery passphrase."
  expect "NEXT: $step."
  expect "Secure Boot: off from the next start on"
  fails_with "the firmware has no platform key: the next start has Secure Boot off and waits for the recovery passphrase ($step)."
done <<'STATES'
SetupMode reads 1 at once|1|none|/dev/x-bound
SetupMode reads 0 until the next start|0|none|/dev/x-bound
its variable left empty|0|empty|/dev/x-bound
the volume list not usable|1|none|/dev/x-nolist-bound
STATES
setup=1; pk=there
run "keys in again, SetupMode reads 1 until the next start" 1 -- sys1=/dev/x-bound
expect "SECURED: "
passes
while IFS='|' read -r setup pk variable; do
  run "$variable not read, setup=$setup" 1 -- sys1=/dev/x-bound
  expect "NOT READ: the firmware variable $variable could not be read; the enrollment state is not known."
  fails_with "whether the firmware has a platform key was not read: no value from the firmware variable $variable"
done <<'STATES'
dir|there|SetupMode
absent|there|SetupMode
absent|none|SetupMode
0|dir|PK
STATES
setup=0; pk=""

run "unbound" 1 -- sys1=/dev/x-bound data2=/dev/x-unbound
expect "BOOT 2 - INCOMPLETE: Secure Boot enforcing, but TPM binding did not finish (unbound: data2; key file gone)."
expect "TPM-bound: sys1; data2 unbound"
fails_with "data2 (/dev/x-unbound) is NOT bound to the TPM."

run "secured" 1 -- sys1=/dev/x-bound data2=/dev/x-bound
expect "SECURED: Secure Boot enforcing, only the TPM or the recovery passphrase opens a volume, no first-boot key file on the ESP."
expect "Secure Boot: enforcing   profile: default   TPM-bound: all"
expect "Read at $(date -u +%Y-)"
passes

mv "$record" "$record.away"
run "installed before #13: no record about the recovery passphrase" 1 -- sys1=/dev/x-bound data2=/dev/x-bound
expect "NOT SECURED: no record that the recovery passphrase was never on the ESP"
expect "NEXT: replace the passphrase: docs/key-slots.md, \"An install made before the two keys were separated\"."
fails_with "no record that the recovery passphrase was never on the ESP ($record)"
run "no record about the recovery passphrase, and a slot that does not open at the next start" 1 -- sys1=/dev/x-bound data2=/dev/x-misfit-bound
expect "THE NEXT START WAITS FOR THE PASSPHRASE: the TPM does not open data2."
fails_with "no record that the recovery passphrase was never on the ESP ($record)"
fails_with "data2: its TPM slot does not open in the next boot (other)"
printf 'state=disk_missing\nreason=data2-crypt\n' > "$check"
run "no record about the recovery passphrase, and a boot that did not check its volumes" 1 -- sys1=/dev/x-bound
expect "VOLUMES NOT CHECKED in this boot: no disk for data2-crypt."
fails_with "no record that the recovery passphrase was never on the ESP ($record)"
fails_with "the initrd did not check the volumes of this boot: disk_missing (data2-crypt)"
printf 'state=checked\nreason=\n' > "$check"
mv "$record.away" "$record"

run "a new TPM: no slot opens at the next start" 1 -- sys1=/dev/x-misfit-bound data2=/dev/x-misfit-bound
expect "THE NEXT START WAITS FOR THE PASSPHRASE: the TPM does not open sys1 and data2."
expect "NEXT: tpm-enroll, with the recovery passphrase, then reboot"
fails_with "sys1: its TPM slot does not open in the next boot (other)"
run "a slot does not fit the volume list" 1 -- sys1=/dev/x-bound data2=/dev/x-misfit-bound
expect "THE NEXT START WAITS FOR THE PASSPHRASE: the TPM does not open data2."
run "a slot bound before #12 comes before one that does not fit" 1 -- sys1=/dev/x-pcr7 data2=/dev/x-misfit-bound
expect "NOT BOUND TO THE DISKS"
run "no usable volume list" 1 -- sys1=/dev/x-nolist-bound
expect "NOT READ: the comparison of the TPM slots with the volume list could not be read"
fails_with "the TPM slots were not compared with the volume list"

run "not enforcing, header not read" 0 -- sys1=/dev/x-bound data2=/dev/x-broken
expect "BOOT 1 done: Secure Boot keys enrolled, Secure Boot not enforcing yet."
expect "Secure Boot: OFF"
fails_with "Secure Boot is NOT enforcing"

run "token without its slot" 1 -- sys1=/dev/x-bound data2=/dev/x-stale
expect "BOOT 2 - INCOMPLETE: Secure Boot enforcing, but TPM binding did not finish (unbound: data2; key file gone)."

run "extra slot" 1 -- sys1=/dev/x-bound data2=/dev/x-extra
expect "EXTRA KEY SLOT: data2 (TPM slots 2, other slots 0,1); a key besides the recovery passphrase and the TPM may open it."
expect "NEXT: cryptsetup open --test-passphrase -v /dev/x-extra names the recovery passphrase's slot"
expect "TPM-bound: all"
fails_with "data2 (/dev/x-extra) has an EXTRA KEY SLOT besides recovery and TPM (TPM slots 2, other slots 0,1)"

run "the other slot is a FIDO2 key's" 1 -- sys1=/dev/x-fido
expect "EXTRA KEY SLOT: sys1 (TPM slots 2, other slots 1);"
fails_with "EXTRA KEY SLOT"

run "two TPM slots" 1 -- sys1=/dev/x-twotpm
expect "EXTRA KEY SLOT: sys1 (TPM slots 2,10, other slots 1);"

run "no recovery slot, before an extra slot" 1 -- sys1=/dev/x-norecovery data2=/dev/x-extra
expect "NO RECOVERY SLOT: only the TPM opens sys1; a TPM or board failure loses the data."
expect "NEXT: copy the data off, then re-create the volume (no slot can be added now)"
fails_with "sys1 (/dev/x-norecovery) has NO RECOVERY SLOT"

run "bound before #12" 1 -- sys1=/dev/x-pcr7 data2=/dev/x-pcr7
expect "NOT BOUND TO THE DISKS: whoever swaps a disk gets the key of sys1 and data2 from the TPM."
expect "NEXT: tpm-enroll, with the recovery passphrase, then reboot"
fails_with "sys1 (/dev/x-pcr7): its TPM slot is bound to the Secure Boot state alone"
mv "$check" "$check.away"
run "bound before #12, not booted since the update" 1 -- sys1=/dev/x-pcr7
expect "NEXT: reboot once; then tpm-enroll, with the recovery passphrase; then reboot"
fails_with "Reboot once into this system, then run tpm-enroll"
mv "$check.away" "$check"

run "extra slot, before one bound before #12" 1 -- sys1=/dev/x-pcr7 data2=/dev/x-extra
expect "EXTRA KEY SLOT: data2"

# Every state of the volume check, each with bound volumes.
while IFS='|' read -r state reason want next; do
  printf 'state=%s\nreason=%s\n' "$state" "$reason" > "$check"
  run "volume check $state" 1 -- sys1=/dev/x-bound
  expect "$want"
  expect "NEXT: $next"
  case "$state" in
    first_boot_profile) passes ;;
    enrolled_since) fails_with "tpm-enroll ran after this boot" ;;
    *) fails_with "the initrd did not check the volumes of this boot: $state${reason:+ ($reason)}" ;;
  esac
done <<'STATES'
not_recorded||VOLUMES NOT CHECKED in this boot: no volume list on the ESP.|if nobody else changed a disk: tpm-enroll --force
list_not_used|it has no signature line|VOLUMES NOT CHECKED in this boot: the volume list was refused: it has no signature line.|if nobody else changed a disk: tpm-enroll --force
esp_not_mounted||VOLUMES NOT CHECKED in this boot: the initrd did not mount the ESP.|journalctl -b -g phylactery-esp
disk_missing|data2-crypt, /dev/disk/by-partlabel/data2|VOLUMES NOT CHECKED in this boot: no disk for data2-crypt, /dev/disk/by-partlabel/data2.|put the disk back
first_boot_profile||TPM BOUND, no first-boot key left; this boot used the first-boot profile|reboot (Ctrl+Alt+Del)
no_tpm||VOLUMES NOT CHECKED in this boot: this machine shows no TPM.|look at the TPM
checking||VOLUMES NOT CHECKED in this boot: the check did not finish.|if nobody else changed a disk: tpm-enroll --force
enrolled_since||TPM BOUND AGAIN: every volume is bound; this boot started before that.|reboot once
nonsense||NOT READ: the volume check's record|journalctl
STATES
rm "$check"
run "volume check without a record" 1 -- sys1=/dev/x-bound
expect "VOLUMES NOT CHECKED in this boot: the initrd left no record."
expect "NEXT: reboot into the present system"
fails_with "the initrd did not check the volumes of this boot: no record"
printf 'state=checked\nreason=\n' > "$check"

# Every state between the first run of phylactery-sb-rekey and the end of the second one.
mkdir "$rekey"
while IFS='|' read -r name sb setup pk state device; do
  printf 'state=%s\nreason=\n' "$state" > "$check"
  run "re-key: $name" "$sb" -- "sys1=$device"
  expect "SECURE BOOT KEYS ARE BEING REPLACED"
  expect "NEXT: phylactery-sb-rekey, which goes on with it"
  fails_with "the Secure Boot keys are being replaced: phylactery-sb-rekey"
  if grep -E "(Run|run|NEXT:) tpm-enroll|secureboot-enroll|setup mode|reboot once|not compared" "$work/issue" "$work/status"; then wrong "names another step than the tool"; fi
done <<'STATES'
the firmware refused, the old keys in it|1|0|there|checked|/dev/x-bound
platform key deleted, new keys not in|1|1|none|checked|/dev/x-bound
the same, SetupMode reads 0 until the next start|1|0|none|checked|/dev/x-bound
new keys in, before the reboot|1|0|there|checked|/dev/x-nolist-bound
in setup mode|0|1|none|list_not_used|/dev/x-bound
new keys in, not enforcing|0|0|there|list_not_used|/dev/x-bound
the same, SetupMode reads 1 until the next start|0|1|there|list_not_used|/dev/x-bound
first start with the new keys|1|0|there|list_not_used|/dev/x-misfit-bound
the list refused|1|0|there|list_not_used|/dev/x-nolist-bound
bound, the old keys not deleted|1|0|there|enrolled_since|/dev/x-bound
bound and rebooted, the old keys not deleted|1|0|there|checked|/dev/x-bound
an old TPM slot left|1|0|there|checked|/dev/x-twotpm
STATES
setup=0; pk=""
run "re-key: a header not read" 1 -- sys1=/dev/x-broken
expect "NOT READ: the LUKS header of sys1"
rmdir "$rekey"
run "re-key finished" 1 -- sys1=/dev/x-bound
expect "SECURED: "
passes

key="$work/key"; : > "$key"
run "bound, key file still there" 1 -- sys1=/dev/x-extra
expect "BOOT 2 - INCOMPLETE: every volume is TPM-bound, but the first-boot key is still on the ESP."
if grep -q "Still boots via the ESP key" "$work/issue"; then
  echo "FAIL [$current]: claims the box boots via the ESP key"; fails=$((fails + 1))
fi
fails_with "is STILL on the ESP"
fails_with "what keeps the key file: journalctl -u tpm-auto-enroll"
if grep -q "still boots unattended via the cleartext ESP key" "$work/status"; then
  wrong "tpm-unlock-status claims the box boots via the ESP key"
fi
run "unbound, key file still there" 1 -- sys1=/dev/x-unbound
expect "Still boots via the ESP key until this is fixed."
fails_with "still boots unattended via the cleartext ESP key"

[ "$fails" = 0 ] || { echo "$fails failure(s)"; exit 1; }
echo "PASS: console banner and tpm-unlock-status, $cases cases"
