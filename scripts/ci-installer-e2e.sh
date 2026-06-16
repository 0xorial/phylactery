#!/usr/bin/env bash
# Run the real installer e2e on a Linux host with KVM (GitHub Actions, devcontainer).
# Mac users should use scripts/installer-e2e.sh (Lima wrapper) instead.
set -euo pipefail

repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo"

arch="${E2E_ARCH:-aarch64-linux}"
host="${E2E_HOST:-luna}"
stop="${E2E_STOP_AFTER:-}"

"$repo/scripts/ci-prep.sh"

echo "==> Asserting installer's Secure Boot setup-mode hard requirement"
bash scripts/test_setupmode_guard.sh

if [[ ! -e /dev/kvm ]]; then
  echo "WARN: /dev/kvm missing — QEMU will use TCG (much slower)"
fi

echo "==> Running installer e2e (arch=$arch host=$host stop_after=${stop:-<full>})"
ovmf="$(nix --extra-experimental-features 'nix-command flakes' \
  build nixpkgs#OVMFFull.fd --no-link --print-out-paths)"
export E2E_OVMF="$ovmf"
export E2E_FIRMWARE=ovmf
export E2E_ARCH="$arch"
export E2E_HOST="$host"
export E2E_STOP_AFTER="$stop"

exec nix-shell -p qemu swtpm sshpass openssh 'python3.withPackages(ps:[ps.pexpect])' \
  --run 'python3 scripts/installer_e2e.py'
