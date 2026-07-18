#!/usr/bin/env bash
# Post-create setup for the phylactery devcontainer (wired up in devcontainer.json).
set -euo pipefail

# KVM device node arrives with the host's gid; open it up for the dev user.
sudo chmod 666 /dev/kvm 2>/dev/null || true

# colima mounts the workspace root-owned; nix's libgit2 refuses dubious owners.
# (cwd is the workspace folder when postCreateCommand runs.)
ws="$(pwd)"
git config --global --get-all safe.directory 2>/dev/null | grep -qx "$ws" ||
  git config --global --add safe.directory "$ws"

# The persisted /nix volume outlives the container image. After a rebuild, the
# nix feature's fresh profile in $HOME dangles: its store paths live in an
# image layer that the volume shadows. Repoint the profile at the newest nix
# already present in the volume's store.
if [ ! -e "$HOME/.nix-profile/bin/nix" ]; then
  best="$(for d in /nix/store/*-nix-*/; do
            if [ -x "${d}bin/nix" ]; then echo "$d"; fi
          done | sort -t- -k3 -V | tail -1)"
  if [ -n "$best" ]; then
    state="$HOME/.local/state/nix/profiles"
    mkdir -p "$state"
    ln -sfn "${best%/}" "$state/profile-1-link"
    ln -sfn profile-1-link "$state/profile"
    ln -sfn "$state/profile" "$HOME/.nix-profile"
    echo "post-create: relinked ~/.nix-profile -> ${best%/}"
  fi
fi
