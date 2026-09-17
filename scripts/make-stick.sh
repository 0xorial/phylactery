#!/usr/bin/env bash
# Assemble a USB stick image: the installer ISO plus a FAT32 config partition
# (label PHYLACTERY) holding the files from CONFIG_DIR, so a single `dd` writes
# both and no second stick is needed. See bootstrap/config-volume.sh for what
# the installer reads from that partition.
#
#   ./scripts/make-stick.sh [output.img]        (default ./result.img)
#
# Env: CONFIG_DIR (default ./config-volume; must hold phylactery.conf and/or
#      admin.pub), CONFIG_SIZE_MB (default 64), and the same VM/transport
#      variables as build-iso.sh (E2E_ARCH, FIRMWARE, LIMA_VM, MYNIXOS_SSH_*).
#      The ISO is taken from the VM's nix store (built if missing); only the
#      finished image streams back.
#
# Why the partition goes into the MBR, not the GPT: the ISO is an xorriso
# hybrid whose MBR carries no 0xEE protective entry. Without one the Linux
# kernel ignores the GPT and uses the MBR - which is why the ESP appears as
# sdX2 when the ISO boots - and sgdisk refuses that GPT outright ("Invalid
# partition data"). So the new partition is MBR entry 3, type 0x0c (FAT32 LBA),
# 1 MiB aligned after the ISO. That is what the installer's scanner sees.
# macOS prefers a GPT when it finds one, so whether it mounts the partition
# for editing afterwards is not guaranteed; the files are baked in regardless.
set -euo pipefail

repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
out="${1:-./result.img}"
config_dir="${CONFIG_DIR:-$repo/config-volume}"
size_mb="${CONFIG_SIZE_MB:-64}"
vm="${LIMA_VM:-mynixos}"
arch="${E2E_ARCH:-aarch64-linux}"
pkg="installerIso"; [ "${FIRMWARE:-0}" = 1 ] && pkg="installerIsoFirmware"
ssh_host="${MYNIXOS_SSH_HOST:-}"
ssh_port="${MYNIXOS_SSH_PORT:-22}"
ssh_user="${MYNIXOS_SSH_USER:-$(id -un)}"
ssh_key="${MYNIXOS_SSH_KEY:-/workspace/.mynixos-key}"
dest="/tmp/phylactery"          # the tree build-iso.sh syncs; reused for the nix build
work="/tmp/phylactery-stick"

# Same transport helper as build-iso.sh.
guest() {
  if [ -n "$ssh_host" ]; then
    ssh -i "$ssh_key" -p "$ssh_port" -o BatchMode=yes -o StrictHostKeyChecking=accept-new \
        "$ssh_user@$ssh_host" "bash -lc $(printf '%q' "$1")"
  else
    limactl shell --workdir /tmp "$vm" -- bash -lc "$1"
  fi
}

# Refuse early on an empty or broken config dir: a bad admin.pub would make a
# box nobody can log into, and the installer would refuse it anyway - better
# to hear it before the stick exists.
have=0
for f in phylactery.conf admin.pub; do [ -f "$config_dir/$f" ] && have=1; done
[ "$have" = 1 ] || { echo "CONFIG_DIR=$config_dir holds neither phylactery.conf nor admin.pub" >&2; exit 1; }
if [ -f "$config_dir/admin.pub" ]; then
  # shellcheck source=../bootstrap/config-volume.sh
  source "$repo/bootstrap/config-volume.sh"
  cv_validate_pubkey "$config_dir/admin.pub" || { echo "$config_dir/admin.pub is not a valid OpenSSH public key file" >&2; exit 1; }
fi

echo "==> Shipping $config_dir -> $work/files"
tar -czf - -C "$config_dir" --exclude=.DS_Store . \
  | guest "rm -rf '$work' && mkdir -p '$work/files' && tar -xzf - -C '$work/files'"

echo "==> Assembling image in the VM (ISO .#packages.$arch.$pkg + ${size_mb}M config partition)"
guest "
set -euo pipefail
cd '$work'
[ -d '$dest' ] || { echo 'no synced tree at $dest - run scripts/build-iso.sh first' >&2; exit 1; }
p=\$(cd '$dest' && nix build '.#packages.$arch.$pkg' --no-link --print-out-paths)
iso=\$(ls \"\$p\"/iso/*.iso)

# FAT32 config partition, populated without mounting anything (mtools).
truncate -s '${size_mb}M' fat.img
mkfs.vfat -F 32 -n PHYLACTERY fat.img >/dev/null
for f in files/*; do [ -f \"\$f\" ] && mcopy -i fat.img \"\$f\" ::/; done

# ISO, padded to the next 1 MiB, then the FAT image.
cp \"\$iso\" stick.img && chmod u+w stick.img
secs=\$(( \$(stat -c %s \"\$iso\") / 512 ))
start=\$(( (secs + 2047) / 2048 * 2048 ))
truncate -s \$(( start * 512 )) stick.img
cat fat.img >> stick.img
size=\$(( ${size_mb} * 2048 ))

# MBR entry 3. sfdisk is the clean way; it may balk at the ISO's overlapping
# entries 1/2, so fall back to writing the 16-byte record directly at 0x1CE
# (status, CHS start, type, CHS end, LBA start, sector count; CHS set to max).
if ! printf 'start=%s, size=%s, type=c\n' \"\$start\" \"\$size\" | sfdisk --append --no-reread --no-tell-kernel stick.img >/dev/null 2>&1; then
  le32() { printf '\\\\x%02x\\\\x%02x\\\\x%02x\\\\x%02x' \$(( \$1 & 255 )) \$(( (\$1 >> 8) & 255 )) \$(( (\$1 >> 16) & 255 )) \$(( (\$1 >> 24) & 255 )); }
  printf \"\\\\x00\\\\xfe\\\\xff\\\\xff\\\\x0c\\\\xfe\\\\xff\\\\xff\$(le32 \"\$start\")\$(le32 \"\$size\")\" \
    | dd of=stick.img bs=1 seek=\$((0x1CE)) conv=notrunc status=none
  echo '   (sfdisk refused; MBR entry written directly)'
fi

echo '--- partition table:'
sfdisk -d stick.img | grep -E '^stick' | sed 's/^/   /'
echo '--- config partition contents:'
mdir -i stick.img@@\$(( start * 512 )) ::/ | sed 's/^/   /'
"

echo "==> Streaming image -> $out"
# .part + rename: never leave a truncated file under the last good image's name.
guest "cat '$work/stick.img'" > "$out.part"
[ -s "$out.part" ] || { rm -f "$out.part"; echo "no image streamed back (see errors above)" >&2; exit 1; }
mv -f "$out.part" "$out"

# The kernel reads the MBR entry above; macOS reads only the (valid) GPT and
# would not see the partition. Mirror it into the GPT so both agree - this
# also grows the image by 1 MiB for a relocated backup header.
echo "==> Mirroring the config partition into the GPT"
python3 "$repo/scripts/gpt-add-partition.py" "$out" 3 PHYLACTERY
# The stick image and the VM copy are both done with; free the ~1.4 GB now
# rather than at the next run (the VM disk is finite: an ISO build needs room).
guest "rm -rf '$work'"

echo "==> Done: $(ls -lh "$out" | awk '{print $5, $NF}')"
