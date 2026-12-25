#!/usr/bin/env bash
# Phase A of the installer e2e: fetch/build EVERYTHING the test will need,
# before any test timeout starts ticking. Idempotent; on a warm store it
# completes in seconds.
#
# Why the split: test duration must not depend on network luck. The wrappers
# run this first, then run the actual test hermetically (E2E_HERMETIC=1):
# host-side nix goes --offline and the guest installer gets the local cache as
# its ONLY substituter — a cache miss fails the run loudly instead of silently
# fetching from upstream mid-test.
set -euo pipefail

repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo"

arch="${E2E_ARCH:-aarch64-linux}"
host="${E2E_HOST:-luna}"
state="${E2E_STATE:-$repo-e2e-state}"
cache="$state/cache"

# Install the `-lab` variant of the host by default: identical to production
# except the initrd emergency shell is open, which is how a failed unlock gets
# debugged from the serial console. E2E_LAB=0 tests the exact closure a real
# machine would get instead (no shell if it drops to emergency).
if [ "${E2E_LAB:-1}" = 1 ]; then
  host_attr="$host-$arch-lab"
else
  host_attr="$host-$arch"
fi

# nix-shell in the wrappers resolves <nixpkgs>; environments without channels
# (fresh devcontainer) have no NIX_PATH, so default to the flake registry —
# the same source the nixpkgs# builds below resolve against.
export NIX_PATH="${NIX_PATH:-nixpkgs=flake:nixpkgs}"

nix() { command nix --extra-experimental-features "nix-command flakes" "$@"; }

# The e2e's qemu attaches disks with serial=disk1/disk2, so the guest always
# sees /dev/disk/by-id/virtio-disk1 (and virtio-disk2 for terra). Bake those
# ids into disks.json BEFORE building: phase B consumes these closures with no
# in-guest eval, so the disk identity must be decided here — with a placeholder
# disks.json the baked disko script aborts on a nonexistent device.
echo "==> [prefetch] baking e2e disk ids into hosts/$host/disks.json"
# E2E_BESIDE=1: the disks hold partitions that stay (scripts/installer_e2e.py, #29).
mkdir -p "hosts/$host"
if [ "$host" = terra ]; then
  disks='"disk1": "virtio-disk1", "disk2": "virtio-disk2"' beside='"disk1", "disk2"'
else
  disks='"disk1": "virtio-disk1"' beside='"disk1"'
fi
[ "${E2E_BESIDE:-0}" != 1 ] || disks="$disks, \"beside\": [$beside]"
printf '{ %s }\n' "$disks" > "hosts/$host/disks.json"

echo "==> [prefetch] flake inputs"
nix flake archive --no-write-lock-file >/dev/null

# A path flake, not `.`: a git flake leaves out the gitignored files written
# above (hosts/*/disks.json) and by ci-prep.sh (keys/admin.pub).
flake="path:$repo"
cfg="$flake#nixosConfigurations.$host_attr.config.system.build"
echo "==> [prefetch] installer ISO + $host_attr closures (toplevel, diskoScript)"
outs=$(nix build --no-link --no-write-lock-file --print-out-paths \
  "$flake#packages.$arch.installerIso" "$cfg.toplevel" "$cfg.diskoScript")
iso_dir=$(echo "$outs" | sed -n 1p)
toplevel=$(echo "$outs" | sed -n 2p)
disko_script=$(echo "$outs" | sed -n 3p)

echo "==> [prefetch] host-side firmware (OVMFFull) + harness shell env"
ovmf=$(nix build nixpkgs#OVMFFull.fd --no-link --print-out-paths)
nix-shell -p qemu swtpm sshpass openssh util-linux cryptsetup e2fsprogs 'python3.withPackages(ps:[ps.pexpect])' \
  --run true

echo "==> [prefetch] exporting guest closures -> $cache (uncompressed)"
mkdir -p "$cache"
nix copy --to "file://$cache?compression=none" --no-write-lock-file \
  "$cfg.toplevel" "$cfg.diskoScript"

# Publish the evaluated store paths next to the NARs. The harness serves them
# to the hermetic guest (disko + nixos-install --system, no in-guest eval),
# and on the mac flow the driver cannot compute them itself (no Linux nix).
printf '%s\n' "$toplevel" > "$cache/toplevel-$host"
printf '%s\n' "$disko_script" > "$cache/disko-script-$host"

# Mac flow: export the boot artifacts themselves to the (shared) state dir so
# a qemu running natively on macOS can use them directly.
if [ "${E2E_EXPORT_ARTIFACTS:-0}" = 1 ]; then
  echo "==> [prefetch] exporting ISO + firmware -> $state"
  cp -f "$iso_dir"/iso/*.iso "$state/installer.iso"
  mkdir -p "$state/firmware"
  cp -f "$ovmf/FV/AAVMF_CODE.fd" "$state/firmware/AAVMF_CODE.fd"
  cp -f "$ovmf/FV/AAVMF_VARS.fd" "$state/firmware/AAVMF_VARS.fd"
  chmod u+w "$state/installer.iso" "$state/firmware/"*.fd
fi

echo "==> [prefetch] done"
