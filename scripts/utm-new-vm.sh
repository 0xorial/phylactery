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
# We deliberately DON'T ship efi_vars.fd / tpmdata: UTM creates them empty on
# first boot, which is the setup-mode state. (Enabling UTM's "Secure Boot"
# toggle instead enrolls Microsoft keys = user mode = unsigned ISO rejected ->
# the UEFI shell you kept hitting.)
#
# Usage:
#   scripts/utm-new-vm.sh [name] [path-to-installer.iso]
#   scripts/utm-new-vm.sh --reset-uefi <name>   # wipe enrolled keys -> setup mode
#
# Reinstalling onto an existing VM? Its firmware still holds the keys the last
# install enrolled (user mode, enforcing), so the unsigned ISO gets rejected AND
# the installer refuses. Run --reset-uefi first to drop back to setup mode.
#
# Env overrides: MEM_MB=8192  DISK_SIZE=40g  DISK_COUNT=2  CPU_COUNT=0  NO_OPEN=1
#   (DISK_SIZE uses mkfile units: b/k/m/g. CPU_COUNT=0 -> UTM default.)
set -euo pipefail

docs="$HOME/Library/Containers/com.utmapp.UTM/Data/Documents"
[ -d "$docs" ] || { echo "UTM Documents dir not found: $docs (is UTM installed?)" >&2; exit 1; }

# --reset-uefi <name>: stop the VM and delete its EFI varstore so the next boot
# starts in Secure Boot setup mode again (UTM recreates an empty store).
if [ "${1:-}" = "--reset-uefi" ]; then
  name="${2:?usage: utm-new-vm.sh --reset-uefi <name>}"
  bundle="$docs/$name.utm"
  [ -d "$bundle" ] || { echo "No such VM: $bundle" >&2; exit 1; }
  /Applications/UTM.app/Contents/MacOS/utmctl stop "$name" 2>/dev/null || true
  if [ -f "$bundle/Data/efi_vars.fd" ]; then
    rm -f "$bundle/Data/efi_vars.fd"
    echo "Reset '$name' UEFI variables -> next boot is Secure Boot SETUP MODE."
  else
    echo "'$name' has no efi_vars.fd yet -> already in setup mode."
  fi
  exit 0
fi

name="${1:-terra-luna-test}"
iso="${2:-}"
mem_mb="${MEM_MB:-8192}"
disk_size="${DISK_SIZE:-40g}"
disk_count="${DISK_COUNT:-2}"
cpu_count="${CPU_COUNT:-0}"

bundle="$docs/$name.utm"
[ -e "$bundle" ] && { echo "A VM named '$name' already exists: $bundle" >&2; exit 1; }
[ -n "$iso" ] && [ ! -f "$iso" ] && { echo "ISO not found: $iso" >&2; exit 1; }

data="$bundle/Data"
mkdir -p "$data"
trap 'rm -rf "$bundle"' ERR   # never leave a half-written bundle behind

mac=$(printf '52:54:00:%02X:%02X:%02X' $((RANDOM % 256)) $((RANDOM % 256)) $((RANDOM % 256)))  # 52:54:00 = QEMU OUI

# --- Drive array: a removable CD (install medium) + N VirtIO system disks ---
emit_cd() {
  local id; id=$(uuidgen)
  local img_xml=""
  if [ -n "$iso" ]; then
    cp "$iso" "$data/$id.iso"
    img_xml=$'\t\t\t<key>ImageName</key>\n\t\t\t<string>'"$id"$'.iso</string>\n'
  fi
  printf '\t\t<dict>\n\t\t\t<key>Identifier</key>\n\t\t\t<string>%s</string>\n%s\t\t\t<key>ImageType</key>\n\t\t\t<string>CD</string>\n\t\t\t<key>Interface</key>\n\t\t\t<string>USB</string>\n\t\t\t<key>InterfaceVersion</key>\n\t\t\t<integer>1</integer>\n\t\t\t<key>ReadOnly</key>\n\t\t\t<true/>\n\t\t</dict>\n' "$id" "$img_xml"
}
emit_disk() {
  local id; id=$(uuidgen)
  mkfile -n "$disk_size" "$data/$id.img"
  printf '\t\t<dict>\n\t\t\t<key>Identifier</key>\n\t\t\t<string>%s</string>\n\t\t\t<key>ImageName</key>\n\t\t\t<string>%s.img</string>\n\t\t\t<key>ImageType</key>\n\t\t\t<string>Disk</string>\n\t\t\t<key>Interface</key>\n\t\t\t<string>VirtIO</string>\n\t\t\t<key>InterfaceVersion</key>\n\t\t\t<integer>1</integer>\n\t\t\t<key>ReadOnly</key>\n\t\t\t<false/>\n\t\t</dict>\n' "$id" "$id"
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
[ -n "$iso" ] && echo "  install medium: $iso" || echo "  no ISO attached (build with scripts/build-iso.sh, then attach the CD in UTM)"

if [ "${NO_OPEN:-0}" != "1" ]; then
  open "$bundle"   # register the VM in UTM's library
fi
