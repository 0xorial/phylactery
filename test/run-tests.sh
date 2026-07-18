#!/usr/bin/env bash
# Run nix flake check inside the phylactery devcontainer (Mac workflow —
# see .devcontainer/README.md). For the full installer lifecycle test, use
# scripts/installer-e2e.sh instead.
set -euo pipefail

cd "$(dirname "$0")/.."
arch="${E2E_ARCH:-aarch64-linux}"
dest="/tmp/phylactery"
repo="$(pwd)"

if ! command -v devcontainer >/dev/null; then
  echo "devcontainer CLI not found. Install: npm install -g @devcontainers/cli"
  exit 1
fi

./scripts/ci-prep.sh

echo "==> Ensuring devcontainer is up"
devcontainer up --workspace-folder . >/dev/null

# Plain-dir copy (no .git) so nix sees the gitignored prep files (keys/,
# hosts/*/disks.json) that a git-based flake source would exclude.
echo "==> Syncing repo -> container:$dest"
COPYFILE_DISABLE=1 tar --no-xattrs --no-fflags --no-mac-metadata -czf - -C "$repo" \
  --exclude=.git --exclude='result*' --exclude=test/.vm . \
  | devcontainer exec --workspace-folder . bash -c \
      "rm -rf '$dest' && mkdir -p '$dest' && tar --warning=no-unknown-keyword -xzf - -C '$dest'"

echo "==> nix flake check ($arch) in devcontainer"
devcontainer exec --workspace-folder . bash -lc \
  "cd '$dest' && nix flake check -L --print-build-logs --system $arch"

echo "=== Tests passed ==="
