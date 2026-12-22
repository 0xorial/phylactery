#!/usr/bin/env bash
# The tools of modules/tpm-unlock.nix that take volumes as arguments, on a system that
# configures two (sys-crypt, data1-crypt). Catches: tpm-auto-enroll or tpm-enroll at work on
# a part of the volumes (the signed list is then for that part, and tpm-auto-enroll deletes
# the first-boot key while its slot stays on the others).
# The rest of what they do is in test/secure-boot.nix, on a machine with a TPM.
# Writes to $dir: run it in the nix sandbox (the flake check volume-tools).
# Usage: volume-tools-test.sh DIR TPM-AUTO-ENROLL TPM-ENROLL
set -euo pipefail
dir="$1" auto_enroll="$2" enroll="$3"
mkdir -p "$dir"
fails=0
fail() { echo "FAIL [$name]: $1"; sed 's/^/    /' "$dir/out"; fails=$((fails + 1)); }

# run NAME EXIT COMMAND...: then says
run() {
  local want="$2" rc=0
  name="$1"; shift 2
  "$@" > "$dir/out" 2>&1 || rc=$?
  [ "$rc" = "$want" ] || fail "exit $rc, expected $want"
}
says() { grep -qF -- "$1" "$dir/out" || fail "missing: $1"; }

for tool in "$auto_enroll" "$enroll"; do
  run "${tool##*/} on one volume of two" 2 "$tool" "data1-crypt=$dir/data1"
  says "This system opens sys-crypt data1-crypt, in this order; given: data1-crypt. Run ${tool##*/} without names. Nothing was changed."
done
run "tpm-auto-enroll without names" 0 "$auto_enroll"
says "No TPM device found"   # past the arguments

[ "$fails" = 0 ] || { echo "$fails failure(s)"; exit 1; }
echo "PASS: tools that take volumes"
