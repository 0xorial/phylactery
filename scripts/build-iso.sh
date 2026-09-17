#!/usr/bin/env bash
# Build the installer ISO inside the Lima NixOS VM and copy it back to the Mac.
#
#   ./scripts/build-iso.sh [output.iso]
#
# The Mac can't build aarch64-linux directly, so we sync the working tree into
# the VM (where `nix` lives), build .#packages.<arch>.installerIso there, and
# stream the resulting .iso back out. Point UTM/QEMU at the output file.
#
# Transport: by default this drives the VM through `limactl` on the Mac. Set
# MYNIXOS_SSH_HOST to talk to the same VM over plain SSH instead — that needs no
# macOS command execution at all, only a reachable port on the VM's sshd, so it
# is the way in from a container that must not touch the host.
#
# Env: LIMA_VM (default mynixos), E2E_ARCH (default aarch64-linux),
#      MYNIXOS_SSH_HOST + MYNIXOS_SSH_PORT (default 22) + MYNIXOS_SSH_USER
#      (default $USER) + MYNIXOS_SSH_KEY (default /workspace/.mynixos-key),
#      FIRMWARE=1 to build the bare-metal image instead of the lean one. That
#      carries redistributable firmware + the stock hardware module set, so the
#      ISO can bring up a real NIC (no NIC = no SSH = no headless install). It
#      is much larger; the lean default is what the e2e loop wants.
set -euo pipefail

vm="${LIMA_VM:-mynixos}"
arch="${E2E_ARCH:-aarch64-linux}"
ssh_host="${MYNIXOS_SSH_HOST:-}"
ssh_port="${MYNIXOS_SSH_PORT:-22}"
ssh_user="${MYNIXOS_SSH_USER:-$(id -un)}"
ssh_key="${MYNIXOS_SSH_KEY:-/workspace/.mynixos-key}"

# Run one shell command inside the build VM. `bash -lc` in both branches: nix
# lives in the login profile, and neither `limactl shell` nor a non-interactive
# ssh command loads it otherwise. stdin passes through, so both branches can be
# piped into.
guest() {
  if [ -n "$ssh_host" ]; then
    ssh -i "$ssh_key" -p "$ssh_port" -o BatchMode=yes \
        -o StrictHostKeyChecking=accept-new \
        "$ssh_user@$ssh_host" "bash -lc $(printf '%q' "$1")"
  else
    limactl shell --workdir /tmp "$vm" -- bash -lc "$1"
  fi
}
if [ "${FIRMWARE:-0}" = "1" ]; then
  pkg="installerIsoFirmware"
else
  pkg="installerIso"
fi
repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
out="${1:-./result.iso}"
dest="/tmp/phylactery"

echo "==> Syncing $repo -> ${ssh_host:+$ssh_user@$ssh_host}${ssh_host:-$vm}:$dest"
# Strip macOS xattrs so GNU tar in the guest doesn't choke; exclude build junk.
# --no-fflags/--no-mac-metadata are bsdtar-only: on the Mac this is bsdtar, but
# over SSH the script may run from a Linux box (GNU tar), which rejects them.
tar_opts=(--no-xattrs)
if tar --version 2>/dev/null | head -1 | grep -qi bsdtar; then
  tar_opts+=(--no-fflags --no-mac-metadata)
fi
COPYFILE_DISABLE=1 tar "${tar_opts[@]}" -czf - -C "$repo" \
  --exclude=.git --exclude=result --exclude='result*.iso' --exclude=.DS_Store --exclude=test/.vm . \
  | guest "rm -rf '$dest' && mkdir -p '$dest' && tar --warning=no-unknown-keyword -xzf - -C '$dest'"

echo "==> Building .#packages.$arch.$pkg in ${ssh_host:-$vm} (streaming to $out)"
# Stream to a .part and rename on success: a failed build must not leave a
# truncated file under the name of the last good image.
guest "cd '$dest' && p=\$(nix build '.#packages.$arch.$pkg' --no-link --print-out-paths) && cat \"\$p\"/iso/*.iso" \
  > "$out.part"
[ -s "$out.part" ] || { rm -f "$out.part"; echo "build produced no image (see errors above)" >&2; exit 1; }
mv -f "$out.part" "$out"

echo "==> Done: $(ls -lh "$out" | awk '{print $5, $NF}')"
