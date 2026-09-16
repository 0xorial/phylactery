#!/usr/bin/env bash
# Build the installer ISO inside the Lima NixOS VM and copy it back to the Mac.
#
#   ./scripts/build-iso.sh [output.iso]
#
# The Mac can't build aarch64-linux directly, so we sync the working tree into
# the VM (where `nix` lives), build .#packages.<arch>.installerIso there, and
# stream the resulting .iso back out. Point UTM/QEMU at the output file.
#
# Env: LIMA_VM (default mynixos), E2E_ARCH (default aarch64-linux),
#      FIRMWARE=1 to build the bare-metal image instead of the lean one. That
#      carries redistributable firmware + the stock hardware module set, so the
#      ISO can bring up a real NIC (no NIC = no SSH = no headless install). It
#      is much larger; the lean default is what the e2e loop wants.
set -euo pipefail

vm="${LIMA_VM:-mynixos}"
arch="${E2E_ARCH:-aarch64-linux}"
if [ "${FIRMWARE:-0}" = "1" ]; then
  pkg="installerIsoFirmware"
else
  pkg="installerIso"
fi
repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
out="${1:-./result.iso}"
dest="/tmp/phylactery"

echo "==> Syncing $repo -> $vm:$dest"
# Strip macOS xattrs so GNU tar in the guest doesn't choke; exclude build junk.
COPYFILE_DISABLE=1 tar --no-xattrs --no-fflags --no-mac-metadata -czf - -C "$repo" \
  --exclude=.git --exclude=result --exclude='result*.iso' --exclude=.DS_Store --exclude=test/.vm . \
  | limactl shell --workdir /tmp "$vm" -- bash -c \
      "rm -rf '$dest' && mkdir -p '$dest' && tar --warning=no-unknown-keyword -xzf - -C '$dest'"

echo "==> Building .#packages.$arch.$pkg in $vm (streaming to $out)"
limactl shell --workdir /tmp "$vm" -- bash -lc \
  "cd '$dest' && p=\$(nix build '.#packages.$arch.$pkg' --no-link --print-out-paths) && cat \"\$p\"/iso/*.iso" \
  > "$out"

echo "==> Done: $(ls -lh "$out" | awk '{print $5, $NF}')"
