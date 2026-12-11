#!/usr/bin/env bash
# What the initrd says when it cannot start the system (`phylactery-volume-check emergency`,
# modules/volume-check.nix), from a journal with the entries as journald writes them. The
# machine powers off after a minute and this journal is in its memory, so the cause is on the
# console or nowhere. Catches: systemd's closing lines about a unit ("exited, code=...",
# "Failed with result ...") in the place of what the unit wrote; an error that only the kernel
# logged left out.
# In a VM: the case second-pass of checks.volume-swap-luna, with a mount that fails.
# Usage: emergency-text-test.sh PHYLACTERY-VOLUME-CHECK RUN-DIR   (built with this runDir;
#   systemd-journal-remote and journalctl in PATH)
set -euo pipefail
check="$1" run_dir="$2"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
fails=0
export WORK="$work" ESP=/none VOLUMES="" DEVICES="" STOP_SECONDS=0

mkdir "$work/bin"
stub() { { printf '#!%s\n' "$BASH"; cat; } > "$work/bin/$1"; chmod +x "$work/bin/$1"; }
stub systemctl <<'S'
case "$1" in
  list-units) cat "$WORK/failed" ;;
  poweroff) kill "$PPID" ;;   # the machine is off: the tool ends here
  *) echo "stub systemctl: unexpected call: $*" >&2; exit 9 ;;
esac
S
real_journalctl="$(command -v journalctl)"
stub journalctl <<S
exec "$real_journalctl" --file "\$WORK/boot.journal" "\$@"
S

# The journal, one line per entry: who (kernel, systemd about a unit, the unit itself), the
# unit, the priority, the text.
now=$(date +%s%6N) n=0
entry() {
  n=$((n + 1))
  printf '__REALTIME_TIMESTAMP=%s\n__MONOTONIC_TIMESTAMP=%s\n_BOOT_ID=%s\n_MACHINE_ID=%s\nPRIORITY=%s\n' \
    $((now + n)) $((1000000 + n)) 0123456789abcdef0123456789abcdef fedcba9876543210fedcba9876543210 "$3"
  case "$1" in
    kernel) printf '_TRANSPORT=kernel\n' ;;
    systemd) printf '_TRANSPORT=journal\n_PID=1\n_UID=0\n_SYSTEMD_CGROUP=/init.scope\n_SYSTEMD_UNIT=init.scope\nUNIT=%s\n' "$2" ;;
    unit) printf '_TRANSPORT=stdout\n_PID=300\n_UID=0\n_SYSTEMD_UNIT=%s\n' "$2" ;;
  esac
  printf 'MESSAGE=%s\n\n' "$4"
}
journal() {
  rm -f "$work/boot.journal"
  while IFS='|' read -r who unit priority text; do entry "$who" "$unit" "$priority" "$text"; done \
    | systemd-journal-remote -o "$work/boot.journal" - > "$work/remote" 2>&1 || { cat "$work/remote"; exit 1; }
}
# run NAME FAILED-UNIT...
run() {
  name="$1"; shift
  : > "$work/failed"
  for unit in "$@"; do echo "$unit loaded failed failed A description" >> "$work/failed"; done
  rm -rf "$run_dir"
  PATH="$work/bin:$PATH" "$check" emergency > "$work/out" 2>&1 || true   # ended by the stub's kill
  says "phylactery: Power off in 0 seconds."
}
fail() { echo "FAIL [$name]: $1"; sed 's/^/    /' "$work/out"; fails=$((fails + 1)); }
says() { grep -qF -- "$1" "$work/out" || fail "missing: $1"; }
says_not() { ! grep -qF -- "$1" "$work/out" || fail "says: $1"; }

closing() { printf '%s\n' "systemd|$1|5|$1: Main process exited, code=exited, status=1/FAILURE" "systemd|$1|4|$1: Failed with result 'exit-code'." "systemd|$1|3|Failed to start $2."; }

# A pool that another system had and did not export; zpool's words (OpenZFS 2.4).
journal <<J
systemd|zfs-import-sys.service|6|Starting Import ZFS pool "sys"...
unit|zfs-import-sys.service|6|importing ZFS pool "sys"...
unit|zfs-import-sys.service|6|cannot import 'sys': pool was previously in use from another system.
unit|zfs-import-sys.service|6|Last accessed by nixos (hostid=0) at Tue Dec 22 17:16:27 2026
unit|zfs-import-sys.service|6|The pool can be imported, use 'zpool import -f' to import the pool.
$(closing zfs-import-sys.service 'Import ZFS pool "sys"')
J
run "a pool in use by another system" zfs-import-sys.service
says "phylactery: zfs-import-sys.service failed. The last lines it wrote:"
says "phylactery:   cannot import 'sys': pool was previously in use from another system."
says "phylactery:   The pool can be imported, use 'zpool import -f' to import the pool."
says_not "Main process exited"

journal <<J
kernel||6|EXT4-fs: not an error
kernel||3|EXT4-fs (dm-0): VFS: Can't find ext4 filesystem
systemd|sysroot.mount|6|Mounting /sysroot...
unit|sysroot.mount|5|mount: /sysroot: wrong fs type, bad option, bad superblock on /dev/dm-0.
$(closing sysroot.mount /sysroot)
$(closing killed.service "a unit that wrote nothing")
J
run "two units, one wrote nothing; an error of the kernel" sysroot.mount killed.service
says "phylactery:   mount: /sysroot: wrong fs type, bad option, bad superblock on /dev/dm-0."
says "phylactery: killed.service failed and wrote nothing. What systemd says about it:"
says "phylactery:   killed.service: Failed with result 'exit-code'."
says_not "sysroot.mount: Failed with result"
says "phylactery:   EXT4-fs (dm-0): VFS: Can't find ext4 filesystem"
says_not "not an error"

run "no failed unit"
says "phylactery: The last 5 errors in the journal:"
says "phylactery:   EXT4-fs (dm-0): VFS: Can't find ext4 filesystem"

[ "$fails" = 0 ] || { echo "$fails failure(s)"; exit 1; }
echo "PASS: emergency text"
