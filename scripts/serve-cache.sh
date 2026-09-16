#!/usr/bin/env bash
# Serve a local Nix binary cache for the installer, so a UTM/QEMU VM installs
# from your Mac instead of downloading the whole system closure from
# cache.nixos.org.
#
#   ./scripts/serve-cache.sh [host]      # host: luna (default) | terra
#
# How it fits together: the installer probes http://<default-gateway>:15959 and
# uses it first when it answers. In UTM "Shared Network" the guest's gateway is
# your Mac (192.168.64.1 / .65.1), so a server bound to 0.0.0.0:15959 is found
# automatically - IF the macOS firewall lets it through. It usually won't on its
# own (Homebrew's python3 isn't Apple-trusted), so this script allows the binary
# through once (sudo). The Mac can't build aarch64-linux paths, so we build the
# host's closure inside the Lima VM, export it UNCOMPRESSED, copy it to the Mac,
# and serve it. Leave this running, boot the installer, then Ctrl-C when done.
#
# Build the ISO from the SAME tree (./scripts/build-iso.sh) so the store paths
# match. Note: flake-input source fetches (nixpkgs/lanzaboote/etc.) still hit the
# internet at eval time - this only serves the big prebuilt closure.
#
# Env: LIMA_VM (default mynixos), E2E_ARCH (default aarch64-linux),
#      CACHE_PORT (default 15959), SERVE_ONLY=1 (reuse a built cache, just serve).
set -euo pipefail

host="${1:-luna}"
arch="${E2E_ARCH:-aarch64-linux}"
vm="${LIMA_VM:-mynixos}"
port="${CACHE_PORT:-15959}"
repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
dest="/tmp/phylactery"
cache="$HOME/.cache/phylactery-installer-cache"
# Match what `PHYLACTERY_LAB=1 installer` will ask for in the guest, so the
# cache actually holds the closure the install then wants.
if [ "${PHYLACTERY_LAB:-0}" = 1 ]; then
  cfg=".#nixosConfigurations.$host-$arch-lab.config.system.build"
else
  cfg=".#nixosConfigurations.$host-$arch.config.system.build"
fi

# Resolve the real interpreter (Homebrew's python3 is a symlink); the firewall
# tracks the actual binary, and we must serve with the SAME one we allow.
py="$(python3 -c 'import sys; print(sys.executable)')"

# In UTM "Shared Network" the guest reaches the Mac at its gateway IP and the
# server binds 0.0.0.0 - so the network path is fine. The real blocker is the
# macOS Application Firewall: when it's on (and python3 isn't Apple-trusted) it
# silently DROPS the guest's inbound connection, so the installer's probe times
# out and falls back to cache.nixos.org. Allow this binary through, once.
ensure_firewall_allows() {
  local fw=/usr/libexec/ApplicationFirewall/socketfilterfw
  [ -x "$fw" ] || return 0
  "$fw" --getglobalstate 2>/dev/null | grep -q 'State = 0' && return 0  # firewall off
  "$fw" --getappblocked "$py" 2>/dev/null | grep -qi 'is permitted' && return 0
  echo "==> macOS firewall is ON and is blocking incoming connections to:"
  echo "      $py"
  echo "    Allowing it (one-time sudo) so the UTM guest can reach the cache..."
  sudo "$fw" --add "$py" >/dev/null 2>&1 || true
  sudo "$fw" --unblockapp "$py" >/dev/null 2>&1 || true
}

# SERVE_ONLY=1 reuses an already-built cache dir and just (re)starts the server -
# instant, for when you only need to bring it back up (e.g. after a reboot).
if [ "${SERVE_ONLY:-0}" = "1" ] && [ -f "$cache/nix-cache-info" ]; then
  echo "==> SERVE_ONLY=1: reusing $cache (skipping rebuild/copy)"
else
  echo "==> Syncing $repo -> $vm:$dest"
  COPYFILE_DISABLE=1 tar --no-xattrs --no-fflags --no-mac-metadata -czf - -C "$repo" \
    --exclude=.git --exclude=result --exclude='result.iso' --exclude=test/.vm . \
    | limactl shell --workdir /tmp "$vm" -- bash -c \
        "rm -rf '$dest' && mkdir -p '$dest' && tar --warning=no-unknown-keyword -xzf - -C '$dest'"

  echo "==> Building $host closure in $vm (toplevel + diskoScript) and exporting it"
  limactl shell --workdir /tmp "$vm" -- bash -lc \
    "cd '$dest' && nix build --no-link '$cfg.toplevel' '$cfg.diskoScript' \
     && rm -rf /tmp/installer-cache \
     && nix copy --to 'file:///tmp/installer-cache?compression=none' '$cfg.toplevel' '$cfg.diskoScript'"

  echo "==> Copying cache from $vm -> $cache"
  rm -rf "$cache"; mkdir -p "$cache"
  limactl shell --workdir /tmp "$vm" -- bash -c 'tar -C /tmp/installer-cache -cf - .' | tar -C "$cache" -xf -
fi

ensure_firewall_allows

echo "==> Serving $cache on http://0.0.0.0:$port  (Ctrl-C to stop)"
gws="$(ifconfig 2>/dev/null | grep -oE 'inet 192\.168\.6[0-9]\.1' | awk '{print $2}')"
for gw in ${gws:-<vm-gateway>}; do
  echo "    UTM Shared-Network guest reaches it at  http://$gw:$port"
done
echo "    Quick test from inside the VM:  curl -sf http://<gateway>:$port/nix-cache-info"
cd "$cache" && exec "$py" -m http.server "$port" --bind 0.0.0.0
