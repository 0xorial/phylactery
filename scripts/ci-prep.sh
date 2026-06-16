#!/usr/bin/env bash
# Create gitignored files required for nix eval / install tests in CI (and locally
# after a fresh clone). Safe to run repeatedly.
set -euo pipefail

repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo"

mkdir -p keys hosts/terra hosts/luna

if [[ ! -f keys/admin.pub ]]; then
  echo "==> Generating throwaway keys/admin.pub for CI"
  ssh-keygen -t ed25519 -N "" -f keys/admin -C "ci@nix-terra-luna" >/dev/null
  rm -f keys/admin
fi

for host in terra luna; do
  if [[ ! -f "hosts/$host/disks.json" ]]; then
    echo "==> Creating hosts/$host/disks.json from example"
    cp "hosts/$host/disks.json.example" "hosts/$host/disks.json"
  fi
done

echo "==> CI prep done"
