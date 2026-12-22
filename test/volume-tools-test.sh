#!/usr/bin/env bash
# The tools of modules/tpm-unlock.nix that take volumes as arguments, on a system that
# configures two (sys-crypt, data1-crypt, the images $dir/sys and $dir/data1), with real LUKS
# headers. Catches: tpm-auto-enroll or tpm-enroll at work on a part of the volumes (the
# signed list is then for that part, and tpm-auto-enroll deletes the first-boot key while
# its slot stays on the others); phylactery-passphrase-replaced writing the record that
# stands for every volume after a look at some, after swapped answers, or without having
# read the ESP; a record that stays after a run found it untrue.
# The rest of what they do is in test/secure-boot.nix, on a machine with a TPM.
# Writes to $dir: run it in the nix sandbox (the flake check volume-tools).
# Usage: volume-tools-test.sh DIR PHYLACTERY-PASSPHRASE-REPLACED TPM-AUTO-ENROLL TPM-ENROLL
set -euo pipefail
dir="$1" replaced="$2" auto_enroll="$3" enroll="$4"
mkdir -p "$dir"
export RECORD_FILE="$dir/etc/record" ESP="$dir/esp" ESP_DEVICE="$dir/esp.img" WORK="$dir"
fails=0
fail() { echo "FAIL [$name]: $1"; sed 's/^/    /' "$dir/out"; fails=$((fails + 1)); }

# Exported functions come before the tools' own PATH. No root here: no /run, no mounts.
mktemp() { command mktemp -d "$WORK/run.XXXXXX"; }
findmnt() { [ -n "$ESP_DEVICE" ] && echo "$ESP_DEVICE"; }
export -f mktemp findmnt

printf 0123456789abcdef0123456789abcdef > "$dir/esp-pass"     # the installer from before #13 left it on the ESP
printf fedcba9876543210fedcba9876543210 > "$dir/new-pass"
for key in esp-pass new-pass; do
  truncate -s 20M "$dir/with-$key"
  cryptsetup luksFormat --type luks2 --batch-mode --pbkdf pbkdf2 --pbkdf-force-iterations 1000 "$dir/with-$key" "$dir/$key"
done
# The deleted file's bytes, after 300 MB of nothing, which must not become one line in grep's memory.
truncate -s 300M "$ESP_DEVICE"
cat "$dir/esp-pass" >> "$ESP_DEVICE"
truncate -s 301M "$ESP_DEVICE"

# volumes SYS DATA1: which passphrase opens each
volumes() { cp "$dir/with-$1" "$dir/sys"; cp "$dir/with-$2" "$dir/data1"; }
record() { mkdir -p "$(dirname "$RECORD_FILE")"; echo "from before" > "$RECORD_FILE"; }
no_record() { rm -rf "$(dirname "$RECORD_FILE")"; }
# run NAME EXIT COMMAND...: then says, recorded, not_recorded
run() {
  local want="$2" rc=0
  name="$1"; shift 2
  "$@" > "$dir/out" 2>&1 || rc=$?
  [ "$rc" = "$want" ] || fail "exit $rc, expected $want"
}
says() { grep -qF -- "$1" "$dir/out" || fail "missing: $1"; }
says_not() { ! grep -qF -- "$1" "$dir/out" || fail "says: $1"; }
recorded() { [ -e "$RECORD_FILE" ] || fail "there is no record"; }
not_recorded() { [ ! -e "$RECORD_FILE" ] || fail "there is a record: $(cat "$RECORD_FILE")"; }
# answers OLD NEW: what is typed at the two prompts
answers() { export OLD_KEY_FILE="$dir/$1" NEW_KEY_FILE="$dir/$2"; }

answers esp-pass new-pass
volumes new-pass esp-pass; no_record
run "one volume of two, replaced" 1 "$replaced" "sys-crypt=$dir/sys"
says "Not tried: data1-crypt."
says_not "opens every volume"
not_recorded
record
run "one volume of two, replaced, with a record from before" 1 "$replaced" "sys-crypt=$dir/sys"
recorded
run "every volume, one not replaced, with a record from before" 1 "$replaced"
says "STILL OPENS WITH THE OLD PASSPHRASE: data1-crypt"
says "Removed $RECORD_FILE"
not_recorded
record
run "the one that is not replaced, with a record from before" 1 "$replaced" "data1-crypt=$dir/data1"
says "Not tried: sys-crypt."
not_recorded

volumes esp-pass esp-pass; answers new-pass esp-pass; no_record
run "nothing replaced, the answers swapped" 1 "$replaced"
says "The passphrase given as the new one is on the raw ESP ($ESP_DEVICE)"
not_recorded
record
run "nothing replaced, the answers swapped, with a record from before" 1 "$replaced"
not_recorded

volumes new-pass new-pass; answers esp-pass new-pass; no_record
ESP_DEVICE="" run "the ESP not mounted" 1 "$replaced"
says "The ESP is not mounted at $ESP"
not_recorded
ESP_DEVICE="$dir/gone" run "the ESP not readable" 1 "$replaced"
says "$dir/gone was not searched"
not_recorded
rm "$dir/data1"; record
run "a volume that is not there, with a record from before" 1 "$replaced"
says "NOT CHECKED: data1-crypt ($dir/data1), error above"
recorded
volumes new-pass new-pass; no_record
run "every volume replaced, with 200 MB of memory" 0 bash -c 'ulimit -v 204800; exec "$1"' - "$replaced"
says "recorded in $RECORD_FILE"
recorded
no_record
run "every volume by name, in another order" 0 "$replaced" "data1-crypt=$dir/data1" "sys-crypt=$dir/sys"
recorded

for tool in "$auto_enroll" "$enroll"; do
  run "${tool##*/} on one volume of two" 2 "$tool" "data1-crypt=$dir/data1"
  says "This system opens sys-crypt data1-crypt, in this order; given: data1-crypt. Run ${tool##*/} without names. Nothing was changed."
done
run "tpm-auto-enroll without names" 0 "$auto_enroll"
says "No TPM device found"   # past the arguments

[ "$fails" = 0 ] || { echo "$fails failure(s)"; exit 1; }
echo "PASS: tools that take volumes"
