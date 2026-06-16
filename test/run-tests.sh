#!/usr/bin/env bash
# Run nix flake check inside the Lima builder VM (Mac workflow).
# For the full installer lifecycle test, use scripts/installer-e2e.sh instead.
set -euo pipefail

cd "$(dirname "$0")/.."
vm="${LIMA_VM:-mynixos}"
arch="${E2E_ARCH:-aarch64-linux}"
dest="/tmp/nix-terra-luna"
repo="$(pwd)"

if ! command -v limactl >/dev/null; then
  echo "Lima not found. Install: brew install lima"
  exit 1
fi

./scripts/ci-prep.sh

echo "==> Syncing repo -> $vm:$dest"
COPYFILE_DISABLE=1 tar --no-xattrs --no-fflags --no-mac-metadata -czf - -C "$repo" \
  --exclude=.git --exclude=result --exclude='result.iso' --exclude=test/.vm . \
  | limactl shell --workdir /tmp "$vm" -- bash -c \
      "rm -rf '$dest' && mkdir -p '$dest' && tar --warning=no-unknown-keyword -xzf - -C '$dest'"

echo "==> nix flake check ($arch) in $vm"
limactl shell --workdir /tmp "$vm" -- bash -lc \
  "cd '$dest' && nix flake check -L --print-build-logs --system $arch"

echo "=== Tests passed ==="
