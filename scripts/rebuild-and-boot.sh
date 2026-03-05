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
/Applications/UTM.app/Contents/MacOS/utmctl stop "$VM_NAME" || true
sleep 1

CACHE_PROXY_PORT=15959
echo "==> Starting Nix cache proxy on Mac (port $CACHE_PROXY_PORT)..."
CACHE_DIR="${HOME}/Library/Caches/nix-cache-proxy"
mkdir -p "$CACHE_DIR"
PROXY_CONF_TMP="/tmp/nix-cache-proxy.conf.$$"
sed "s|__CACHE_PATH__|$CACHE_DIR|g" "$REPO_DIR/scripts/nix-cache-proxy.conf" > "$PROXY_CONF_TMP"
NGINX_BIN=$(command -v nginx || true)
if [[ -z "$NGINX_BIN" ]]; then
  echo "  nginx not found. Install: brew install nginx"
  echo "  VM will use cache.nixos.org directly (slower)."
else
  "$NGINX_BIN" -c "$PROXY_CONF_TMP" -s quit 2>&1 || true
  PIDS=$(lsof -ti :$CACHE_PROXY_PORT || true)
  if [[ -n "$PIDS" ]]; then
    echo "$PIDS" | xargs kill -9 || true
    sleep 2
  fi
  if ! "$NGINX_BIN" -c "$PROXY_CONF_TMP" 2>&1; then
    echo "  nginx failed to start (port $CACHE_PROXY_PORT in use?). VM will use cache.nixos.org directly."
  elif curl -s -o /dev/null -w "%{http_code}" http://127.0.0.1:$CACHE_PROXY_PORT/nix-cache-info | grep -q 200; then
    echo "  Cache proxy ready: VM will use <gateway>:$CACHE_PROXY_PORT (cache: $CACHE_DIR)"
  else
    echo "  nginx started but proxy not responding on $CACHE_PROXY_PORT"
  fi
  rm -f "$PROXY_CONF_TMP"
fi

echo "==> Starting Lima if needed..."
limactl start mynixos || true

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
