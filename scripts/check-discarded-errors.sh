#!/usr/bin/env bash
# Fails on shell lines that throw a command's error away AND ignore its exit
# code (`2>/dev/null || true`, `>/dev/null 2>&1 || true`, `&>/dev/null || :`).
# The rule (Timur's CLAUDE.md, "Errors are never swallowed"; ticket #22): every
# failure reaches the log or the caller. A line where the failure IS the answer
# (an absent path, a probe) stays allowed when it says so on the same line:
#   x=$(readlink -f /maybe 2>/dev/null || true)  # discard-ok: absent = empty
# Usage: check-discarded-errors.sh [DIR...]   (default: bootstrap modules)
set -euo pipefail
[ "$#" -gt 0 ] || set -- bootstrap modules
pattern='(2>/dev/null|>/dev/null 2>&1|&>/dev/null)[^#]*\|\|[[:space:]]*(true|:)([[:space:];)]|$)'
rc=0
matches="$(grep -rnE --include='*.sh' --include='*.nix' "$pattern" "$@")" || rc=$?
# grep: 0 = matches, 1 = none, 2 = it could not read something (its error is above).
if [ "$rc" -gt 1 ]; then
  echo "grep over $* failed with exit $rc" >&2
  exit 2
fi
hits="$(printf '%s\n' "$matches" | awk 'NF && !/discard-ok:/')"
if [ -n "$hits" ]; then
  echo "Discarded errors without a '# discard-ok: <reason>' comment on the line:" >&2
  printf '%s\n' "$hits" >&2
  exit 1
fi
echo "No discarded errors in: $*"
