#!/usr/bin/env bash
# Host-side launcher for the REAL installer end-to-end test — Mac flow.
#
#   ./scripts/installer-e2e.sh                 # full lifecycle
#   E2E_STOP_AFTER=install ./scripts/installer-e2e.sh   # stop after nixos-install
#
# Split across the two worlds:
#   phase A (devcontainer): build ISO + system closures, export cache/ISO/
#                           firmware into the shared state dir (Linux nix).
#   phase B (this Mac):     qemu-system-aarch64 with HVF — ONE virtualization
#                           level, near-native CPU — drives the real installer
#                           and the SB/TPM boot lifecycle (scripts/installer_e2e.py).
#
# Requirements on the Mac: brew install qemu swtpm; UTM.app optional (its
# Secure Boot edk2 firmware is preferred for PCR7 fidelity, AAVMF fallback).
# Stop points (E2E_STOP_AFTER): install | firstboot | sb-enroll | tpm-bind.
set -euo pipefail

repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
dest="/tmp/phylactery"                      # plain-dir copy inside the container
state="$repo-e2e-state"                     # host-side state dir (mac)
cstate="$dest-e2e-state"                    # container-side state dir
stop="${E2E_STOP_AFTER:-}"
host="${E2E_HOST:-luna}"
hermetic="${E2E_HERMETIC:-1}"

for c in qemu-system-aarch64 swtpm; do
  command -v "$c" >/dev/null || { echo "$c not found (brew install qemu swtpm)"; exit 1; }
done
command -v devcontainer >/dev/null || {
  echo "devcontainer CLI not found. Install: npm install -g @devcontainers/cli"; exit 1; }

mkdir -p "$state"
cd "$repo"
./scripts/ci-prep.sh

echo "==> Ensuring devcontainer is up"
devcontainer up --workspace-folder "$repo" >/dev/null

dc() {
  devcontainer exec --workspace-folder "$repo" bash -lc \
    "export NIX_PATH=\"\${NIX_PATH:-nixpkgs=flake:nixpkgs}\"; $1"
}

# Plain-dir copy (no .git) so nix sees the gitignored prep files (keys/,
# hosts/*/disks.json) that a git-based flake source would exclude.
echo "==> Syncing repo -> container:$dest"
COPYFILE_DISABLE=1 tar --no-xattrs --no-fflags --no-mac-metadata -czf - -C "$repo" \
  --exclude=.git --exclude='result*' --exclude=test/.vm . \
| devcontainer exec --workspace-folder "$repo" bash -c \
    "rm -rf '$dest' && mkdir -p '$dest' && tar --warning=no-unknown-keyword -xzf - -C '$dest'"

echo "==> Phase A in devcontainer (build + export, container-local)"
dc "cd '$dest' && E2E_HOST='$host' E2E_STATE='$cstate' E2E_EXPORT_ARTIFACTS=1 scripts/e2e-prefetch.sh"

# Pull the artifacts out as a tar stream: the mac writes its own filesystem
# natively. (Writing the nix cache straight onto the virtiofs mount fails —
# colima's vz virtiofs rejects some of nix's tmp->final renames.)
echo "==> Pulling phase A artifacts -> $state"
rm -rf "$state/cache"
devcontainer exec --workspace-folder "$repo" bash -c \
  "tar -C '$cstate' -cf - cache installer.iso firmware" \
| tar -xf - -C "$state"

# Fast, deterministic negative test: the installer must refuse without SB setup
# mode. Runs before the (slow) QEMU lifecycle so a regression fails quickly.
echo "==> Asserting installer's Secure Boot setup-mode hard requirement"
dc "cd '$dest' && bash scripts/test_setupmode_guard.sh"

# Python env for the driver (pexpect only). Kept inside the state dir.
venv="$state/venv"
if [ ! -x "$venv/bin/python3" ]; then
  echo "==> Creating driver venv ($venv)"
  python3 -m venv "$venv"
fi
"$venv/bin/python3" -c 'import pexpect' 2>/dev/null || "$venv/bin/pip" -q install pexpect

# Firmware: default to UTM's own edk2 build so the e2e reproduces UTM's Secure
# Boot / TPM (PCR7) behavior rather than AAVMF's; AAVMF vars stay as the
# setup-mode NVRAM. Override with E2E_FIRMWARE=ovmf to use AAVMF for both.
utm_code="/Applications/UTM.app/Contents/Resources/qemu/edk2-aarch64-secure-code.fd"
code="$state/firmware/AAVMF_CODE.fd"
if [ "${E2E_FIRMWARE:-utm}" = utm ] && [ -f "$utm_code" ]; then
  echo "==> Using UTM firmware: $utm_code"
  code="$utm_code"
else
  echo "==> Using exported AAVMF firmware (E2E_FIRMWARE=${E2E_FIRMWARE:-utm})"
fi

# Guest-ssh host-forward port: 2222 is often taken on a Mac (colima/lima
# forward it). Pick a free one so the forward rule doesn't collide.
ssh_port="${E2E_SSH_PORT:-}"
if [ -z "$ssh_port" ]; then
  for p in 2222 18222 18223 18224 18225; do
    if ! lsof -nP -iTCP:"$p" -sTCP:LISTEN >/dev/null 2>&1; then ssh_port=$p; break; fi
  done
  : "${ssh_port:=18222}"
fi
echo "==> Guest ssh forward port: $ssh_port"

echo "==> Running installer e2e natively (accel=hvf host=$host stop_after=${stop:-<full>} hermetic=$hermetic)"
cd "$repo"
exec env \
  E2E_ACCEL=hvf \
  E2E_CACHE_PREBUILT=1 \
  E2E_STATE="$state" \
  E2E_CODE="$code" \
  E2E_VARS="$state/firmware/AAVMF_VARS.fd" \
  E2E_HOST="$host" \
  E2E_STOP_AFTER="$stop" \
  E2E_HERMETIC="$hermetic" \
  E2E_SSH_PORT="$ssh_port" \
  "$venv/bin/python3" scripts/installer_e2e.py
