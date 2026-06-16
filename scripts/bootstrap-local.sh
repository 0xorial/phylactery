#!/usr/bin/env bash
# One-time local bootstrap after cloning: create gitignored config files and
# print the next commands. Safe to run repeatedly.
set -euo pipefail

repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo"

"$repo/scripts/ci-prep.sh"

cat <<EOF

Local repo is ready. Pick a path:

  Try in UTM (Mac):
    ./scripts/build-iso.sh
    ./scripts/utm-new-vm.sh my-terra ./result.iso          # 2 disks (terra)
    DISK_COUNT=1 ./scripts/utm-new-vm.sh my-luna ./result.iso   # 1 disk (luna)
    # Boot the VM, then in the installer shell:
    ./bootstrap/installer.sh terra    # or: luna

  Run automated tests (Mac + Lima):
    ./scripts/installer-e2e.sh

  Run automated tests (Linux / devcontainer):
    nix flake check -L
    ./scripts/ci-installer-e2e.sh

  Optional — serve the install closure locally (faster than cache.nixos.org):
    ./scripts/serve-cache.sh terra

After install: reboot 3 times (installer → SB enroll → TPM bind → steady).
Details: docs/install-enrollment-flow.md
EOF
