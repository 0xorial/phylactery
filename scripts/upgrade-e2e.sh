#!/usr/bin/env bash
# The upgrade of an installed machine to this tree, in the installer e2e's VM (#18):
#   E2E_HOST=luna|terra E2E_STATE=<dir> scripts/upgrade-e2e.sh OLD_TREE
# OLD_TREE: a checkout of what the machine runs now (git worktree add, or git archive | tar x).
# It is copied; its installer installs it, this tree's harness drives (E2E_UPGRADE_TO there).
set -euo pipefail

new="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
old_tree="$(cd "${1:?usage: upgrade-e2e.sh OLD_TREE}" && pwd)"
export E2E_ARCH="${E2E_ARCH:-x86_64-linux}" E2E_HOST="${E2E_HOST:-luna}"
: "${E2E_STATE:?a directory for the disks, the cache and the logs}"
export E2E_STATE
nix() { command nix --extra-experimental-features "nix-command flakes" "$@"; }

mkdir -p "$E2E_STATE/cache"
old="$E2E_STATE/old-tree"
if [ -e "$old" ]; then chmod -R u+w "$old"; rm -r "$old"; fi
cp -r "$old_tree" "$old"
rm -rf "$old/.git"
cp "$new/scripts/installer_e2e.py" "$old/scripts/"

# The same site files in both trees: a deploy takes them over from the machine.
if [ "$E2E_HOST" = terra ]; then
  printf '{ "disk1": "virtio-disk1", "disk2": "virtio-disk2" }\n' > "$new/hosts/terra/disks.json"
else
  printf '{ "disk1": "virtio-disk1" }\n' > "$new/hosts/$E2E_HOST/disks.json"
fi
"$new/scripts/ci-prep.sh"
cp "$new/keys/admin.pub" "$old/keys/admin.pub"

attr="$E2E_HOST-$E2E_ARCH"; [ "${E2E_LAB:-1}" != 1 ] || attr="$attr-lab"
echo "==> [upgrade] building $attr of $new"
E2E_UPGRADE_TO="$(nix build --no-link --no-write-lock-file --print-out-paths "path:$new#nixosConfigurations.$attr.config.system.build.toplevel")"
export E2E_UPGRADE_TO
echo "==> [upgrade] $E2E_UPGRADE_TO -> $E2E_STATE/cache"
nix copy --to "file://$E2E_STATE/cache?compression=none" "$E2E_UPGRADE_TO"

exec env E2E_REPO="$old" "$old/scripts/ci-installer-e2e.sh"
