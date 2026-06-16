#!/usr/bin/env bash
# Create a UTM (QEMU/aarch64) VM preconfigured for the nix-terra-luna installer,
# so you stop hand-building them. It writes a .utm bundle directly:
#
#   - Hardware virtualization (Apple Hypervisor / HVF)   [QEMU.Hypervisor]
#   - 8 GiB RAM, 2 VirtIO disks, TPM 2.0                  [QEMU.TPMDevice]
#   - UEFI boot with a FRESH (empty) variable store -> Secure Boot in SETUP
#     MODE (no keys enrolled). That is exactly what the installer hard-requires:
#     it enrolls its own keys on first boot and flips SB to enforcing.
#
# We SEED efi_vars.fd from UTM's stock aarch64 template (edk2-arm-vars.fd) - the
# SB-capable firmware's EMPTY varstore = setup mode (no PK/MS keys). UTM only
# attaches a *writable* NVRAM when this file exists; without it OVMF can't persist
# the CD's boot entry and falls through to the UEFI shell (the reason you had to
# hit "Reset UEFI Variables" by hand - that just creates this same file). tpmdata
# is still left out; UTM makes it on first boot.
#
# Usage:
#   scripts/utm-new-vm.sh <name> <path-to-installer.iso>   (both required)
#
# Env overrides: MEM_MB=8192  DISK_SIZE=40g  DISK_COUNT=2  CPU_COUNT=0  NO_OPEN=1
#   (DISK_SIZE units: b/k/m/g/t. CPU_COUNT=0 -> UTM default.)
set -euo pipefail

name="${1:-terra-luna-test}"
iso="${2:-}"
mem_mb="${MEM_MB:-8192}"
disk_size="${DISK_SIZE:-40g}"
disk_count="${DISK_COUNT:-2}"
cpu_count="${CPU_COUNT:-0}"

docs="$HOME/Library/Containers/com.utmapp.UTM/Data/Documents"
[ -d "$docs" ] || { echo "UTM Documents dir not found: $docs (is UTM installed?)" >&2; exit 1; }

bundle="$docs/$name.utm"
[ -n "$iso" ] || { echo "usage: scripts/utm-new-vm.sh <name> <path-to-installer.iso>" >&2; exit 1; }
[ -f "$iso" ] || { echo "ISO not found: $iso" >&2; exit 1; }
[ -e "$bundle" ] && { echo "A VM named '$name' already exists: $bundle" >&2; exit 1; }

data="$bundle/Data"
mkdir -p "$data"
trap 'rm -rf "$bundle"' ERR   # never leave a half-written bundle behind

# Seed a writable, setup-mode UEFI varstore so the VM boots the ISO immediately
# instead of dropping to the UEFI shell (see header note). Byte-identical to what
# UTM's "Reset UEFI Variables" produces.
efi_template="${UTM_EFI_VARS_TEMPLATE:-/Applications/UTM.app/Contents/Resources/qemu/edk2-arm-vars.fd}"
if [ -f "$efi_template" ]; then
  cp "$efi_template" "$data/efi_vars.fd"
else
  echo "WARN: UEFI varstore template not found ($efi_template)." >&2
  echo "      If the VM drops to the UEFI shell, click 'Reset UEFI Variables' in UTM once," >&2
  echo "      or set UTM_EFI_VARS_TEMPLATE to your edk2 ARM vars file." >&2
fi

mac=$(printf '52:54:00:%02X:%02X:%02X' $((RANDOM % 256)) $((RANDOM % 256)) $((RANDOM % 256)))  # 52:54:00 = QEMU OUI

# Create an empty qcow2 disk image. We use qcow2 (not a raw sparse .img) because
# UTM attaches disks with `discard=unmap,detect-zeroes=unmap`; on a raw file QEMU
# turns a guest TRIM/zero-write into an APFS hole-punch, and unaligned ranges make
# the host return EINVAL -> a "QEMU error: ... Invalid argument" BLOCK_IO_ERROR
# dialog (cryptsetup's allowDiscards triggers it during luksFormat). qcow2 aligns
# discards to its 64K clusters, so the punch always succeeds. No qemu-img on the
# host, so we write a minimal valid empty qcow2 header ourselves.
make_qcow2() {
  python3 - "$1" "$2" <<'PY'
import sys, struct
path, size_str = sys.argv[1], sys.argv[2]
u = {'b':1,'k':1024,'m':1024**2,'g':1024**3,'t':1024**4}
s = size_str.strip().lower()
size = int(float(s[:-1]) * u[s[-1]]) if s and s[-1] in u else int(s)
cb = 16; cl = 1 << cb; l2 = cl // 8                 # 64K clusters
total = (size + cl - 1) // cl
l1 = (total + l2 - 1) // l2
rct, rcb, l1off, end = cl*1, cl*2, cl*3, cl*4        # header|rc-table|rc-block|L1
b = bytearray(end)
def p(fmt, off, *v): struct.pack_into(fmt, b, off, *v)
p('>I',0,0x514649fb); p('>I',4,3); p('>Q',8,0); p('>I',16,0)
p('>I',20,cb); p('>Q',24,size); p('>I',32,0); p('>I',36,l1)
p('>Q',40,l1off); p('>Q',48,rct); p('>I',56,1); p('>I',60,0); p('>Q',64,0)
p('>Q',72,0); p('>Q',80,0); p('>Q',88,0); p('>I',96,4); p('>I',100,112)
p('>Q',rct,rcb)                                      # refcount table[0] -> block
for i in range(4): p('>H', rcb+i*2, 1)               # clusters 0..3 in use
open(path,'wb').write(b)                             # L1 left zero (unallocated)
PY
}

# --- Drive array: a removable CD (install medium) + N VirtIO system disks ---
emit_cd() {
  local id; id=$(uuidgen)
  # APFS clone => instant and uses no extra space; falls back to a real copy
  # across volumes. (A plain cp of the multi-hundred-MB ISO was the slow step.)
  cp -c "$iso" "$data/$id.iso" 2>/dev/null || cp "$iso" "$data/$id.iso"
  local img_xml=$'\t\t\t<key>ImageName</key>\n\t\t\t<string>'"$id"$'.iso</string>\n'
  printf '\t\t<dict>\n\t\t\t<key>Identifier</key>\n\t\t\t<string>%s</string>\n%s\t\t\t<key>ImageType</key>\n\t\t\t<string>CD</string>\n\t\t\t<key>Interface</key>\n\t\t\t<string>USB</string>\n\t\t\t<key>InterfaceVersion</key>\n\t\t\t<integer>1</integer>\n\t\t\t<key>ReadOnly</key>\n\t\t\t<true/>\n\t\t</dict>\n' "$id" "$img_xml"
}
emit_disk() {
  local id; id=$(uuidgen)
  make_qcow2 "$data/$id.qcow2" "$disk_size"
  printf '\t\t<dict>\n\t\t\t<key>Identifier</key>\n\t\t\t<string>%s</string>\n\t\t\t<key>ImageName</key>\n\t\t\t<string>%s.qcow2</string>\n\t\t\t<key>ImageType</key>\n\t\t\t<string>Disk</string>\n\t\t\t<key>Interface</key>\n\t\t\t<string>VirtIO</string>\n\t\t\t<key>InterfaceVersion</key>\n\t\t\t<integer>1</integer>\n\t\t\t<key>ReadOnly</key>\n\t\t\t<false/>\n\t\t</dict>\n' "$id" "$id"
}

drives="$(emit_cd)"
for _ in $(seq 1 "$disk_count"); do drives+=$'\n'"$(emit_disk)"; done

cat > "$bundle/config.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>Backend</key>
	<string>QEMU</string>
	<key>ConfigurationVersion</key>
	<integer>4</integer>
	<key>Display</key>
	<array>
		<dict>
			<key>DownscalingFilter</key>
			<string>Linear</string>
			<key>DynamicResolution</key>
			<true/>
			<key>Hardware</key>
			<string>virtio-ramfb</string>
			<key>NativeResolution</key>
			<false/>
			<key>UpscalingFilter</key>
			<string>Nearest</string>
		</dict>
	</array>
	<key>Drive</key>
	<array>
${drives}
	</array>
	<key>Information</key>
	<dict>
		<key>IconCustom</key>
		<false/>
		<key>Name</key>
		<string>${name}</string>
		<key>UUID</key>
		<string>$(uuidgen)</string>
	</dict>
	<key>Input</key>
	<dict>
		<key>MaximumUsbShare</key>
		<integer>3</integer>
		<key>UsbBusSupport</key>
		<string>3.0</string>
		<key>UsbSharing</key>
		<false/>
	</dict>
	<key>Network</key>
	<array>
		<dict>
			<key>Hardware</key>
			<string>virtio-net-pci</string>
			<key>IsolateFromHost</key>
			<false/>
			<key>MacAddress</key>
			<string>${mac}</string>
			<key>Mode</key>
			<string>Shared</string>
			<key>PortForward</key>
			<array/>
		</dict>
	</array>
	<key>QEMU</key>
	<dict>
		<key>AdditionalArguments</key>
		<array/>
		<key>BalloonDevice</key>
		<true/>
		<key>DebugLog</key>
		<true/>
		<key>Hypervisor</key>
		<true/>
		<key>PS2Controller</key>
		<false/>
		<key>RNGDevice</key>
		<true/>
		<key>RTCLocalTime</key>
		<false/>
		<key>TPMDevice</key>
		<true/>
		<key>TSO</key>
		<false/>
		<key>UEFIBoot</key>
		<true/>
	</dict>
	<key>Serial</key>
	<array>
		<dict>
			<key>Mode</key>
			<string>Terminal</string>
			<key>Target</key>
			<string>Auto</string>
			<key>Terminal</key>
			<dict>
				<key>BackgroundColor</key>
				<string>#000000</string>
				<key>CursorBlink</key>
				<true/>
				<key>Font</key>
				<string>Menlo</string>
				<key>FontSize</key>
				<integer>12</integer>
				<key>ForegroundColor</key>
				<string>#ffffff</string>
			</dict>
		</dict>
	</array>
	<key>Sharing</key>
	<dict>
		<key>ClipboardSharing</key>
		<true/>
		<key>DirectoryShareMode</key>
		<string>WebDAV</string>
		<key>DirectoryShareReadOnly</key>
		<false/>
	</dict>
	<key>Sound</key>
	<array>
		<dict>
			<key>Hardware</key>
			<string>intel-hda</string>
		</dict>
	</array>
	<key>System</key>
	<dict>
		<key>Architecture</key>
		<string>aarch64</string>
		<key>CPU</key>
		<string>default</string>
		<key>CPUCount</key>
		<integer>${cpu_count}</integer>
		<key>CPUFlagsAdd</key>
		<array/>
		<key>CPUFlagsRemove</key>
		<array/>
		<key>ForceMulticore</key>
		<false/>
		<key>JITCacheSize</key>
		<integer>0</integer>
		<key>MemorySize</key>
		<integer>${mem_mb}</integer>
		<key>Target</key>
		<string>virt</string>
	</dict>
</dict>
</plist>
PLIST

# Validate the plist parses before handing it to UTM.
plutil -lint "$bundle/config.plist" >/dev/null

trap - ERR
echo "Created $bundle"
echo "  RAM=${mem_mb}MiB  disks=${disk_count}x${disk_size}  TPM2=on  UEFI=on (Secure Boot: SETUP MODE)"
echo "  install medium: $iso"

if [ "${NO_OPEN:-0}" != "1" ]; then
  open "$bundle"   # register the VM in UTM's library
fi
