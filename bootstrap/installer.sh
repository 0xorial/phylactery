#!/usr/bin/env bash
set -euo pipefail

export PATH="/run/current-system/sw/bin:$PATH"

# Must run as root
if [ "$(id -u)" -ne 0 ]; then
  echo "This installer must be run as root. Use: sudo installer"
  exit 1
fi

LUKS_PASSWORD="nixos-temp-password"
PASS_FILE="/tmp/luks-password"

# Colors
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m'

echo_info() { echo -e "${GREEN}==>${NC} $1"; }
echo_warn() { echo -e "${YELLOW}==>${NC} $1"; }
echo_err() { echo -e "${RED}==>${NC} $1"; }

get_disks() {
  for id in /dev/disk/by-id/*; do
    case "$id" in
      *-part*|*wwn*) continue ;;
    esac
    [ -e "$id" ] || continue
    target=$(readlink -f "$id" 2>/dev/null)
    case "$target" in
      /dev/sd[a-z]|/dev/vd[a-z]|/dev/nvme[0-9]n[0-9]|/dev/hd[a-z])
        basename "$id"
        ;;
    esac
  done
}

show_disks() {
  echo ""
  echo "=========================================="
  echo "  DISK INFORMATION"
  echo "=========================================="
  echo ""
  lsblk -o NAME,SIZE,TYPE,FSTYPE,LABEL,MOUNTPOINT 2>/dev/null || true
  echo ""
  echo "Disk IDs:"
  echo "---------"
  for id in /dev/disk/by-id/*; do
    case "$id" in
      *-part*|*wwn*) continue ;;
    esac
    [ -e "$id" ] || continue
    target=$(readlink -f "$id" 2>/dev/null)
    case "$target" in
      /dev/sd[a-z]|/dev/vd[a-z]|/dev/nvme[0-9]n[0-9]|/dev/hd[a-z])
        name=$(basename "$id")
        size=$(lsblk -dno SIZE "$target" 2>/dev/null || echo "?")
        dev_name=$(basename "$target")
        echo "  $dev_name -> $name ($size)"
        ;;
    esac
  done
  echo ""
}

select_disk() {
  local prompt="$1"
  local exclude="$2"
  local disks=()
  
  while IFS= read -r disk; do
    [ "$disk" != "$exclude" ] && disks+=("$disk")
  done < <(get_disks)
  
  echo "$prompt" >&2
  local i=1
  for disk in "${disks[@]}"; do
    echo "  $i) $disk" >&2
    ((i++))
  done
  echo "" >&2
  
  local selection
  read -p "Select (1-${#disks[@]}): " selection
  
  if ! [[ "$selection" =~ ^[0-9]+$ ]] || [ "$selection" -lt 1 ] || [ "$selection" -gt ${#disks[@]} ]; then
    echo_err "Invalid selection (must be 1-${#disks[@]})" >&2
    select_disk "$prompt" "$exclude"
    return
  fi
  
  echo "${disks[$((selection-1))]}"
}

detect_host() {
  local disk_count=$(get_disks | wc -l)
  if [ "$disk_count" -ge 2 ]; then
    echo "terra"
  else
    echo "luna"
  fi
}

do_install() {
  local host="$1"
  local disk1="$2"
  local disk2="${3:-}"
  
  echo_info "Installing $host..."
  echo "  Primary disk: $disk1"
  [ -n "$disk2" ] && echo "  Secondary disk: $disk2"
  echo ""
  
  # Write disk config
  rm -rf /tmp/config
  mkdir -p /tmp/config
  if [ "$host" = "terra" ]; then
    cat > /tmp/config/disks.json << EOF
{
  "disk1": "$disk1",
  "disk2": "$disk2"
}
EOF
  else
    cat > /tmp/config/disks.json << EOF
{
  "disk1": "$disk1"
}
EOF
  fi
  
  # Create LUKS password file
  rm -f "$PASS_FILE"
  printf '%s' "$LUKS_PASSWORD" > "$PASS_FILE"
  chmod 600 "$PASS_FILE"
  
  # Create a working copy of the flake (dereference symlinks to get actual files)
  FLAKE_DIR="/tmp/nixos-flake"
  rm -rf "$FLAKE_DIR"
  cp -rL /etc/nixos-installer "$FLAKE_DIR"
  chmod -R u+w "$FLAKE_DIR"
  
  # Copy disk config to flake
  cp /tmp/config/disks.json "$FLAKE_DIR/hosts/$host/disks.json"
  
  # Determine architecture
  ARCH="$(uname -m)-linux"
  
  # Run disko via flake (disko finds config under nixosConfigurations)
  echo_info "Partitioning disks..."
  nix run github:nix-community/disko -- --mode destroy,format,mount --yes-wipe-all-disks --flake "$FLAKE_DIR#$host-$ARCH"
  
  # Install NixOS
  echo_info "Installing NixOS..."
  nixos-install --flake "$FLAKE_DIR#$host-$ARCH" --no-root-passwd
  
  # Copy password file for first-boot TPM enrollment
  echo_info "Preparing first-boot TPM enrollment..."
  cp "$PASS_FILE" /mnt/boot/.luks-firstboot-pass
  chmod 600 /mnt/boot/.luks-firstboot-pass
  
  echo ""
  echo_info "Installation complete!"
  echo ""
  echo "On first boot:"
  echo "  1. Enter password '$LUKS_PASSWORD' when prompted"
  echo "  2. System will auto-enroll Secure Boot keys"
  echo "  3. System will auto-enroll TPM keys"
  echo "  4. Enable Secure Boot in BIOS"
  echo "  5. Reboot - TPM will auto-unlock"
  echo ""
  read -p "Press Enter to reboot..."
  reboot
}

main_menu() {
  echo ""
  echo ""
  echo "========================================"
  echo "  NixOS Terra/Luna Installer"
  echo "========================================"
  echo ""
  
  show_disks
  
  local suggested=$(detect_host)
  echo "Detected: $suggested (based on disk count)"
  echo ""
  echo "Select host to install:"
  echo "  1) terra (2 disks, ZFS mirror)"
  echo "  2) luna (1 disk, backup server)"
  echo "  3) Shell (exit to command line)"
  echo ""
  
  read -p "Choice [1-3]: " choice
  
  case "$choice" in
    1)
      echo ""
      disk1=$(select_disk "Select PRIMARY disk (boot + sys + data):" "")
      [ -z "$disk1" ] && return 1
      echo "Selected: $disk1"
      echo ""
      disk2=$(select_disk "Select SECONDARY disk (data mirror):" "$disk1")
      [ -z "$disk2" ] && return 1
      echo "Selected: $disk2"
      echo ""
      echo "WARNING: This will ERASE all data on both disks!"
      read -p "Continue? (yes/no): " confirm
      [ "$confirm" = "yes" ] && do_install "terra" "$disk1" "$disk2"
      ;;
    2)
      echo ""
      disk1=$(select_disk "Select disk (boot + sys + store):" "")
      [ -z "$disk1" ] && return 1
      echo "Selected: $disk1"
      echo ""
      echo "WARNING: This will ERASE all data on the disk!"
      read -p "Continue? (yes/no): " confirm
      [ "$confirm" = "yes" ] && do_install "luna" "$disk1"
      ;;
    3)
      echo ""
      echo "Exiting to shell. Run 'installer' to restart."
      exit 0
      ;;
    *)
      echo_err "Invalid choice"
      sleep 1
      main_menu
      ;;
  esac
}

main_menu
