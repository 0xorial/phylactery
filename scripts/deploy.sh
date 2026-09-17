#!/usr/bin/env bash
# Deploy this tree to an installed host and switch to it, building ON the box.
#
#   ./scripts/deploy.sh [host]          (default terra; needs `ssh <host>` to work)
#
# Why on the box: the Mac has no nix, the dev container has no nix and cannot
# reach the LAN, and the installed system has nix, the caches, and the Secure
# Boot signing keys lanzaboote needs. So: ship the working tree (minus .git,
# so gitignored per-site files travel with it), restore the install-time inputs
# the installer saved under /etc/phylactery, and nixos-rebuild there.
#
# The previous generation stays in the boot menu, so a bad switch is one
# reboot away from undone.
set -euo pipefail

host="${1:-terra}"
repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
dest="/root/phylactery"
arch="${DEPLOY_ARCH:-x86_64-linux}"
action="${DEPLOY_ACTION:-switch}"   # switch | boot | test | build | dry-activate

echo "==> Shipping $repo -> $host:$dest"
tar --no-xattrs -czf - -C "$repo" \
  --exclude=.git --exclude='result*' --exclude=test/.vm --exclude=config-volume --exclude=.mynixos-key . \
  | ssh "$host" "rm -rf '$dest' && mkdir -p '$dest' && tar -xzf - -C '$dest'"

echo "==> Restoring install-time inputs from /etc/phylactery"
ssh "$host" "
  set -e
  cd '$dest'
  cp /etc/phylactery/disks.json 'hosts/$host/disks.json'
  [ -f /etc/phylactery/site.nix ] && cp /etc/phylactery/site.nix 'hosts/$host/site.nix'
  # keys/admin.pub is what the config manages; the box's managed copy is truth.
  [ -s keys/admin.pub ] || cp /etc/ssh/authorized_keys.d/root keys/admin.pub
  echo 'disks:'; sed 's/^/    /' 'hosts/$host/disks.json'
"

echo "==> nixos-rebuild $action --flake $dest#$host-$arch (on $host)"
ssh "$host" "cd '$dest' && nixos-rebuild $action --flake '.#$host-$arch' 2>&1 | grep -vE '^(copying path|building )'" \
  || { echo "deploy FAILED - the previous generation is still the boot default" >&2; exit 1; }

echo "==> Now running:"
ssh "$host" "nixos-version; readlink /run/current-system | sed 's#.*/##'"
