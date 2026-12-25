#!/usr/bin/env bash
# Run the real installer e2e on a Linux host with KVM (GitHub Actions, devcontainer).
# Mac users should use scripts/installer-e2e.sh (Lima wrapper) instead.
set -euo pipefail

repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo"

arch="${E2E_ARCH:-aarch64-linux}"
host="${E2E_HOST:-luna}"
stop="${E2E_STOP_AFTER:-}"

# nix-shell below resolves <nixpkgs>; environments without channels (fresh
# devcontainer) have no NIX_PATH, so default to the flake registry — the same
# source the nixpkgs# build below resolves against.
export NIX_PATH="${NIX_PATH:-nixpkgs=flake:nixpkgs}"

"$repo/scripts/ci-prep.sh"

# Phase A: everything network-dependent happens HERE, with no test timeout
# ticking. Phase B (the test) then runs hermetically by default: host-side
# nix is --offline and the guest's only substituter is the local cache, so a
# prefetch gap is a loud failure, never silent mid-test slowness.
"$repo/scripts/e2e-prefetch.sh"
export E2E_HERMETIC="${E2E_HERMETIC:-1}"
offline=()
[[ "$E2E_HERMETIC" = 1 ]] && offline=(--offline)

echo "==> Asserting installer's Secure Boot setup-mode hard requirement"
bash scripts/test_setupmode_guard.sh

if [[ ! -e /dev/kvm ]]; then
  echo "WARN: /dev/kvm missing — QEMU will use TCG (much slower)"
fi

echo "==> Running installer e2e (arch=$arch host=$host beside=${E2E_BESIDE:-0} stop_after=${stop:-<full>} hermetic=$E2E_HERMETIC)"
ovmf="$(nix --extra-experimental-features 'nix-command flakes' \
  build nixpkgs#OVMFFull.fd --no-link --print-out-paths "${offline[@]}")"
export E2E_OVMF="$ovmf"
export E2E_FIRMWARE=ovmf
export E2E_ARCH="$arch"
export E2E_HOST="$host"
export E2E_STOP_AFTER="$stop"

exec nix-shell -p qemu swtpm sshpass openssh util-linux cryptsetup e2fsprogs 'python3.withPackages(ps:[ps.pexpect])' \
  --run 'python3 scripts/installer_e2e.py'
