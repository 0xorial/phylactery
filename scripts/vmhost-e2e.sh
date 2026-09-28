#!/usr/bin/env bash
# Installer e2e from a hive node in terra's dev VM: build here, test VM on terra.
#
#   Build + harness: a nix container on this node's Docker (store kept in the volume
#                    phylactery-nix), running scripts/ci-installer-e2e.sh.
#   Test VM:         qemu-system-x86_64 + swtpm on the VM host (terra), one level of
#                    virtualisation, started through its e2e launcher (terra-config
#                    site/e2e-launcher.py) over ssh as e2e@<this node's gateway>:2200.
#   Shared files:    E2E_STATE under /e2e (ISO, firmware, disks, TPM state, logs);
#                    the VM host sees the same files.
#   Cache:           the harness serves the closure on :15959 here; the test VM reaches
#                    it as 10.0.2.2:15959 (VM host loopback, forwarded to this node).
#
#   scripts/vmhost-e2e.sh                     # luna (single disk)
#   E2E_HOST=terra scripts/vmhost-e2e.sh      # terra (ZFS mirror, two disks)
#   E2E_STOP_AFTER=install scripts/vmhost-e2e.sh
#
# Needs in the node: ~/.ssh/e2e_vmhost (the key the VM host's `e2e` user accepts),
# /e2e mounted, port 15959 published (hive new <node> -- -v /e2e:/e2e -p 15959:15959).
set -euo pipefail

repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
host="${E2E_HOST:-luna}"
gw="$(ip route | awk '/default/ {print $3; exit}')"
key="${E2E_VM_KEY:-$HOME/.ssh/e2e_vmhost}"
state="${E2E_STATE:-/e2e/phylactery-$host}"

[ -r "$key" ] || { echo "vmhost-e2e: no launcher key at $key" >&2; exit 1; }
[ -d /e2e ] || { echo "vmhost-e2e: /e2e is not mounted in this node" >&2; exit 1; }

docker volume create phylactery-nix >/dev/null
tty=(); [ -t 0 ] && tty=(-t)
exec docker run --rm -i "${tty[@]}" --privileged --network host \
  -v phylactery-nix:/nix -v "$repo:$repo" -v /e2e:/e2e \
  -v "$key:/root/.ssh/e2e_vmhost:ro" \
  -w "$repo" \
  -e E2E_ARCH=x86_64-linux -e E2E_HOST="$host" -e E2E_STATE="$state" \
  -e E2E_STOP_AFTER="${E2E_STOP_AFTER:-}" -e E2E_LAB="${E2E_LAB:-1}" \
  -e E2E_SSH_PORT="${E2E_SSH_PORT:-22222}" \
  -e E2E_VM_HOST="e2e@$gw" \
  -e E2E_VM_SSH_OPTS="-p 2200 -i /root/.ssh/e2e_vmhost -o StrictHostKeyChecking=accept-new -o UserKnownHostsFile=/e2e/.vmhost_known_hosts" \
  "${E2E_NIX_IMAGE:-nixos/nix}" \
  bash -c 'set -e
    # Plain-dir copy (no .git), as scripts/installer-e2e.sh does: a git flake only sees
    # tracked files, and the prep files (hosts/*/disks.json, keys/admin.pub) are ignored.
    rm -rf /build/src && mkdir -p /build/src
    tar -C "$PWD" --exclude=.git --exclude="result*" --exclude=test/.vm -cf - . | tar -C /build/src -xf -
    # nixos/nix has no sed or awk; take them from the repo'"'"'s locked nixpkgs
    cd /build/src && exec nix --extra-experimental-features "nix-command flakes" shell \
      --inputs-from . nixpkgs#gnused nixpkgs#gawk --command scripts/ci-installer-e2e.sh'
