#!/usr/bin/env bash
set -euo pipefail

# Rebuild ISO and boot VM in UTM
# Usage: ./scripts/rebuild-and-boot.sh [vm-name]

VM_NAME="${1:-terra-test}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(dirname "$SCRIPT_DIR")"
MACOS_ISO="$REPO_DIR/result.iso"

echo "==> Stopping VM '$VM_NAME' if running..."
osascript -e "
  tell application \"UTM\"
    set vmList to virtual machines
    repeat with vm in vmList
      if name of vm is \"$VM_NAME\" then
        if status of vm is started then
          stop vm
        end if
      end if
    end repeat
  end tell
" 2>/dev/null || true
sleep 2

echo "==> Building ISO in Lima..."
limactl shell mynixos -- bash -c "cd '$REPO_DIR' && nix build .#packages.aarch64-linux.installerIso"
ISO_STORE_PATH=$(limactl shell mynixos -- bash -c "cd '$REPO_DIR' && nix build .#packages.aarch64-linux.installerIso --print-out-paths --no-link")
ISO_PATH=$(limactl shell mynixos -- bash -c "ls $ISO_STORE_PATH/iso/*.iso")

echo "==> Copying ISO to $MACOS_ISO..."
limactl shell mynixos -- cat "$ISO_PATH" > "$MACOS_ISO"

echo "==> Configuring and starting VM..."
osascript -e "
  tell application \"UTM\"
    set vmList to virtual machines
    repeat with vm in vmList
      if name of vm is \"$VM_NAME\" then
        -- Remove existing CD drives and add new one with our ISO
        set drvs to removable drives of vm
        repeat with drv in drvs
          if type of drv is CD then
            delete drv
          end if
        end repeat
        
        -- Add CD drive with our ISO
        make new removable drive at vm with properties {type:CD, source:\"$MACOS_ISO\"}
        
        start vm
        return
      end if
    end repeat
    
    display dialog \"VM '$VM_NAME' not found in UTM\"
  end tell
"

echo ""
echo "Done! VM '$VM_NAME' is starting with ISO attached."
