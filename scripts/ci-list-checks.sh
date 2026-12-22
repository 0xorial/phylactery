#!/usr/bin/env bash
# ci-list-checks.sh SYSTEM vm|plain: the names of the flake's checks as a JSON list,
# `vm` = the NixOS tests (they need KVM), `plain` = the others. Run scripts/ci-prep.sh
# first.
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."

system="${1:?usage: ci-list-checks.sh SYSTEM vm|plain}"
case "${2:?usage: ci-list-checks.sh SYSTEM vm|plain}" in
  vm) want=true ;;
  plain) want=false ;;
  *) echo "ci-list-checks.sh: '$2' is neither vm nor plain" >&2; exit 2 ;;
esac

names=$(nix --extra-experimental-features 'nix-command flakes' eval --json --no-write-lock-file \
  "path:.#checks.$system" --apply "checks:
    builtins.filter
      (name: (checks.\${name} ? driver) == $want)  # only a NixOS test has a test driver
      (builtins.attrNames checks)")
if [ "$names" = "[]" ]; then
  echo "ci-list-checks.sh: no $2 check for $system in the flake" >&2
  exit 1
fi
printf '%s\n' "$names"
