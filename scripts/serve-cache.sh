#!/usr/bin/env bash
# Serve a local Nix binary cache for the installer, so a UTM/QEMU VM installs
# from your Mac instead of downloading the whole system closure from
# cache.nixos.org.
#
#   ./scripts/serve-cache.sh [host]      # host: luna (default) | terra
#
# How it fits together: the installer probes http://<default-gateway>:15959 and
# uses it first when it answers. In UTM "Shared Network" the guest's gateway is
# your Mac (192.168.65.1), so a server bound to 0.0.0.0:15959 here is found
# automatically. The Mac can't build aarch64-linux paths, so we build the host's
# closure inside the Lima VM, export it UNCOMPRESSED, copy it to the Mac, and
# serve it. Leave this running, boot the installer, then Ctrl-C when done.
#
# Build the ISO from the SAME tree (./scripts/build-iso.sh) so the store paths
# match. Note: flake-input source fetches (nixpkgs/lanzaboote/etc.) still hit the
# internet at eval time - this only serves the big prebuilt closure.
#
# Env: LIMA_VM (default mynixos), E2E_ARCH (default aarch64-linux),
#      CACHE_PORT (default 15959).
set -euo pipefail

host="${1:-luna}"
arch="${E2E_ARCH:-aarch64-linux}"
vm="${LIMA_VM:-mynixos}"
port="${CACHE_PORT:-15959}"
repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
dest="/tmp/nix-terra-luna"
cache="$HOME/.cache/nix-terra-luna-installer-cache"
cfg=".#nixosConfigurations.$host-$arch.config.system.build"

echo "==> Syncing $repo -> $vm:$dest"
COPYFILE_DISABLE=1 tar --no-xattrs --no-fflags --no-mac-metadata -czf - -C "$repo" \
  --exclude=.git --exclude=result --exclude='result.iso' --exclude=test/.vm . \
  | limactl shell "$vm" -- bash -c \
      "rm -rf '$dest' && mkdir -p '$dest' && tar --warning=no-unknown-keyword -xzf - -C '$dest'"

echo "==> Building $host closure in $vm (toplevel + diskoScript) and exporting it"
limactl shell "$vm" -- bash -lc \
  "cd '$dest' && nix build --no-link '$cfg.toplevel' '$cfg.diskoScript' \
   && rm -rf /tmp/installer-cache \
   && nix copy --to 'file:///tmp/installer-cache?compression=none' '$cfg.toplevel' '$cfg.diskoScript'"

echo "==> Copying cache from $vm -> $cache"
rm -rf "$cache"; mkdir -p "$cache"
limactl shell "$vm" -- bash -c 'tar -C /tmp/installer-cache -cf - .' | tar -C "$cache" -xf -

echo "==> Serving $cache on http://0.0.0.0:$port"
echo "    UTM guest reaches it at http://192.168.65.1:$port (its default gateway)."
echo "    macOS may prompt to allow incoming connections - allow it. Ctrl-C to stop."
cd "$cache" && exec python3 -m http.server "$port" --bind 0.0.0.0
