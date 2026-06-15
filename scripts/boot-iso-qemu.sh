#!/usr/bin/env bash
# Boot the installer ISO headless in QEMU (aarch64) with an emulated TPM 2.0
# and terra's two-disk layout. Intended to run inside the devcontainer:
#
#   nix build .#packages.aarch64-linux.installerIso
#   nix develop -c scripts/boot-iso-qemu.sh result/iso/*.iso
#
# Serial console is on stdio (Ctrl-A X to quit). Set SERIAL_PORT=4444 to expose
# it as a telnet server instead, for driving the installer from scripts.
#
# Machine state (disks, TPM, EFI vars) lives in .qemu-state/ — delete the
# directory for a factory-fresh machine. Set DISKS=1 to simulate luna.
set -euo pipefail

iso="${1:?usage: boot-iso-qemu.sh <path-to-iso>}"
state="${STATE_DIR:-.qemu-state}"
mkdir -p "$state/tpm"

disk_args=()
for i in $(seq 1 "${DISKS:-2}"); do
  img="$state/disk$i.qcow2"
  [ -f "$img" ] || qemu-img create -f qcow2 "$img" "${DISK_SIZE:-40G}"
  disk_args+=(-drive "file=$img,if=virtio,format=qcow2")
done

# Firmware comes from the flake devShell (QEMU_FW = pkgs.OVMF.fd)
fw="${QEMU_FW:?run via 'nix develop' so QEMU_FW points at the EFI firmware}"
code=$(ls "$fw"/FV/*CODE*.fd | head -1)
vars="$state/efi-vars.fd"
if [ ! -f "$vars" ]; then
  cp "$(ls "$fw"/FV/*VARS*.fd | head -1)" "$vars"
  chmod +w "$vars"
fi

swtpm socket --tpm2 --tpmstate "dir=$state/tpm" \
  --ctrl "type=unixio,path=$state/tpm/swtpm.sock" &
swtpm_pid=$!
trap 'kill $swtpm_pid 2>/dev/null || true' EXIT

accel=tcg cpu=max
if [ -e /dev/kvm ]; then accel=kvm cpu=host; fi

serial_args=(-nographic)
if [ -n "${SERIAL_PORT:-}" ]; then
  serial_args=(-display none -serial "telnet:127.0.0.1:${SERIAL_PORT},server,nowait")
  echo "Serial console: nc 127.0.0.1 ${SERIAL_PORT}"
fi

qemu-system-aarch64 \
  -machine "virt,accel=$accel" -cpu "$cpu" -smp "${CORES:-4}" -m "${MEMORY:-4096}" \
  -drive "if=pflash,format=raw,readonly=on,file=$code" \
  -drive "if=pflash,format=raw,file=$vars" \
  "${disk_args[@]}" \
  -device virtio-scsi-pci \
  -drive "if=none,id=cd0,media=cdrom,format=raw,file=$iso" \
  -device scsi-cd,drive=cd0 \
  -chardev "socket,id=chrtpm,path=$state/tpm/swtpm.sock" \
  -tpmdev emulator,id=tpm0,chardev=chrtpm \
  -device tpm-tis-device,tpmdev=tpm0 \
  -nic user,model=virtio-net-pci,hostfwd=tcp::2222-:22 \
  "${serial_args[@]}"
