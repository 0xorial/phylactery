#!/usr/bin/env bash
set -euo pipefail

# Rebuild ISO and boot VM in UTM
# Usage: ./scripts/rebuild-and-boot.sh [vm-name]
#
# ONE-TIME SETUP: In UTM, set the VM's CD drive to point to:
#   /Users/timurseitosmanov/repos/nix-terra-luna/result.iso
# This script overwrites that file each time, so no manual ISO swapping needed.

VM_NAME="${1:-terra-test}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(dirname "$SCRIPT_DIR")"
MACOS_ISO="$REPO_DIR/result.iso"

echo "==> Stopping VM if running..."
/Applications/UTM.app/Contents/MacOS/utmctl stop "$VM_NAME" 2>/dev/null || true
sleep 1

echo "==> Starting Lima if needed..."
limactl start mynixos 2>/dev/null || true

echo "==> Building ISO in Lima..."
limactl shell mynixos -- bash -c "cd '$REPO_DIR' && nix build .#packages.aarch64-linux.installerIso"
ISO_STORE_PATH=$(limactl shell mynixos -- bash -c "cd '$REPO_DIR' && nix build .#packages.aarch64-linux.installerIso --print-out-paths --no-link")
ISO_PATH=$(limactl shell mynixos -- bash -c "ls $ISO_STORE_PATH/iso/*.iso")

echo "==> Copying ISO to $MACOS_ISO..."
limactl shell mynixos -- cat "$ISO_PATH" > "$MACOS_ISO"

echo "==> Starting VM..."
/Applications/UTM.app/Contents/MacOS/utmctl start "$VM_NAME"

echo ""
echo "Done! VM '$VM_NAME' started with ISO: $MACOS_ISO"
