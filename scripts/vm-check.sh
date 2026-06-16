#!/usr/bin/env bash
# Run a flake check inside the Lima NixOS VM, streaming the log live.
#
#   ./scripts/vm-check.sh [check] [arch]
#
# Defaults: check=disk-encryption-lifecycle, arch=aarch64-linux.
# The repo isn't mounted in the VM, so we tar the working tree into
# /tmp/nix-terra-luna and build from there. `nix` lives only inside the VM.
set -euo pipefail

check="${1:-disk-encryption-lifecycle}"
arch="${2:-aarch64-linux}"
vm="${LIMA_VM:-mynixos}"
repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
dest="/tmp/nix-terra-luna"

# REBUILD=1 forces the VM test to actually run (and stream its boot log) even
# when the result is already cached - otherwise a cached pass returns instantly
# with no output.
rebuild=""
[ -n "${REBUILD:-}" ] && rebuild="--rebuild"

# --workdir avoids Lima's "cd: <host path>" noise; --no-*/COPYFILE_DISABLE strip
# macOS xattrs so GNU tar in the guest doesn't warn on every file.
sh() { limactl shell --workdir /tmp "$vm" -- bash -c "$1"; }

echo "==> Syncing $repo -> $vm:$dest"
COPYFILE_DISABLE=1 tar --no-xattrs --no-fflags --no-mac-metadata -czf - -C "$repo" \
  --exclude=.git --exclude=result --exclude='result.iso' \
  --exclude=.qemu-state --exclude=test/.vm . \
| sh "rm -rf '$dest' && mkdir -p '$dest' && tar --warning=no-unknown-keyword -xzf - -C '$dest'"

echo "==> nix build .#checks.$arch.$check${rebuild:+ (forced re-run)}"
sh "cd '$dest' && nix build '.#checks.$arch.$check' -L --no-write-lock-file $rebuild"
