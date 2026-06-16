#!/usr/bin/env bash
# Host-side launcher for the REAL installer end-to-end test.
#
#   ./scripts/installer-e2e.sh                 # full lifecycle
#   E2E_STOP_AFTER=install ./scripts/installer-e2e.sh   # stop after nixos-install
#
# Syncs the working tree into the Lima VM (where qemu/kvm + swtpm live) and runs
# scripts/installer_e2e.py there: it boots the real installer ISO in QEMU with
# SB-capable firmware + an emulated TPM, drives the interactive installer over
# the serial console, and watches the unattended boot lifecycle.
#
# Stop points (E2E_STOP_AFTER): install | firstboot | sb-enroll | tpm-bind.
set -euo pipefail

vm="${LIMA_VM:-mynixos}"
repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
dest="/tmp/nix-terra-luna"
stop="${E2E_STOP_AFTER:-}"
host="${E2E_HOST:-luna}"

sh() { limactl shell --workdir /tmp "$vm" -- bash -lc "$1"; }

echo "==> Syncing $repo -> $vm:$dest"
COPYFILE_DISABLE=1 tar --no-xattrs --no-fflags --no-mac-metadata -czf - -C "$repo" \
  --exclude=.git --exclude=result --exclude='result.iso' \
  --exclude=.qemu-state --exclude=.e2e-state --exclude=test/.vm . \
| sh "rm -rf '$dest' && mkdir -p '$dest' && tar --warning=no-unknown-keyword -xzf - -C '$dest'"

# Firmware: default to UTM's own edk2 build so the e2e reproduces UTM's Secure
# Boot / TPM (PCR7) behavior rather than AAVMF's. Both code images are 64 MiB, so
# UTM's drops straight into the code pflash slot; the AAVMF vars stay as the
# setup-mode NVRAM. Override with E2E_FIRMWARE=ovmf to use nixpkgs AAVMF instead.
utm_code="/Applications/UTM.app/Contents/Resources/qemu/edk2-aarch64-secure-code.fd"
code_env=""
if [ "${E2E_FIRMWARE:-utm}" = utm ] && [ -f "$utm_code" ]; then
  echo "==> Using UTM firmware -> copying $utm_code to $vm:/tmp/utm-edk2-code.fd"
  cat "$utm_code" | limactl shell --workdir /tmp "$vm" -- bash -c 'cat > /tmp/utm-edk2-code.fd'
  code_env="E2E_CODE=/tmp/utm-edk2-code.fd"
else
  echo "==> Using nixpkgs AAVMF firmware (E2E_FIRMWARE=${E2E_FIRMWARE:-utm})"
fi

# Fast, deterministic negative test: the installer must refuse without SB setup
# mode. Runs before the (slow) QEMU lifecycle so a regression fails quickly.
echo "==> Asserting installer's Secure Boot setup-mode hard requirement"
sh "cd '$dest' && bash scripts/test_setupmode_guard.sh"

echo "==> Running installer e2e in $vm (host=$host stop_after=${stop:-<full>})"
sh "cd '$dest' \
  && ovmf=\$(nix --extra-experimental-features 'nix-command flakes' build nixpkgs#OVMFFull.fd --no-link --print-out-paths) \
  && $code_env E2E_OVMF=\"\$ovmf\" E2E_STOP_AFTER='$stop' E2E_HOST='$host' \
     nix-shell -p qemu swtpm sshpass openssh 'python3.withPackages(ps:[ps.pexpect])' \
     --run 'python3 scripts/installer_e2e.py'"
