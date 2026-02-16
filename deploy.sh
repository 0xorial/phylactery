#!/usr/bin/env nix-shell
#!nix-shell -i bash -p sshpass
set -euo pipefail

# Deploy NixOS to a target machine using nixos-anywhere
# Usage: ./deploy.sh <host>
# Example: ./deploy.sh luna

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
KEYS_DIR="$SCRIPT_DIR/keys"

# Validate host argument
if [ $# -lt 1 ]; then
  echo "Usage: $0 <host>"
  echo "  host: terra or luna"
  echo ""
  echo "Example: $0 luna"
  exit 1
fi

HOST="$1"

if [[ "$HOST" != "terra" && "$HOST" != "luna" ]]; then
  echo "Error: host must be 'terra' or 'luna'"
  exit 1
fi

# Copy SSH key
echo "==> Copying SSH public key to keys/admin.pub..."

if [ -f ~/.ssh/id_ed25519.pub ]; then
  cp ~/.ssh/id_ed25519.pub "$KEYS_DIR/admin.pub"
elif [ -f ~/.ssh/id_rsa.pub ]; then
  cp ~/.ssh/id_rsa.pub "$KEYS_DIR/admin.pub"
else
  echo "Error: No SSH public key found at ~/.ssh/id_ed25519.pub or ~/.ssh/id_rsa.pub"
  echo "Generate one with: ssh-keygen -t ed25519"
  exit 1
fi

echo "    Copied: $(cat "$KEYS_DIR/admin.pub" | cut -d' ' -f3)"

# Ask for target IP
echo ""
read -p "Enter target IP address: " IP

if [ -z "$IP" ]; then
  echo "Error: IP address is required"
  exit 1
fi

# SSH password (default: root, from ISO)
SSH_PASS="${SSH_PASS:-root}"

# Helper function for SSH with password (ignore host key changes since we're reinstalling)
ssh_target() {
  sshpass -p "$SSH_PASS" ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null "root@$IP" "$@" 2>/dev/null
}

echo ""
echo "==> Connecting to root@$IP..."

# Auto-detect target architecture
TARGET_ARCH=$(ssh_target 'uname -m')
case "$TARGET_ARCH" in
  x86_64)  ARCH="x86_64-linux" ;;
  aarch64) ARCH="aarch64-linux" ;;
  *)
    echo "Error: Unsupported architecture: $TARGET_ARCH"
    exit 1
    ;;
esac
echo "    Detected architecture: $ARCH"

echo ""
echo "==> Discovering disks..."
echo ""

# Get disk info from target
DISK_INFO=$(ssh_target 'bash -s' << 'ENDSSH'
echo "=== Available Disks ==="
lsblk -o NAME,SIZE,TYPE,MODEL,SERIAL -d 2>/dev/null | grep -v "loop\|sr\|rom\|NAME" || true
echo ""
echo "=== Disk IDs (for disko config) ==="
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
      echo "  $name -> $target ($size)"
      ;;
  esac
done
echo ""
echo "=== All Partitions ==="
lsblk -o NAME,SIZE,TYPE,FSTYPE,MOUNTPOINT 2>/dev/null | grep -v "loop\|sr\|rom" || true
ENDSSH
)

echo "$DISK_INFO"
echo ""

# Build list of disk IDs for selection
DISK_IDS=$(ssh_target 'bash -s' << 'ENDSSH'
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
ENDSSH
)

# Convert to array
IFS=$'\n' read -r -d '' -a DISKS <<< "$DISK_IDS" || true

if [ ${#DISKS[@]} -eq 0 ]; then
  echo "Error: No disks found on target"
  exit 1
fi

# Function to select a disk
select_disk() {
  local prompt="$1"
  local exclude="$2"
  
  echo "$prompt" >&2
  local i=1
  local valid_disks=()
  for disk in "${DISKS[@]}"; do
    if [ "$disk" != "$exclude" ]; then
      echo "  $i) $disk" >&2
      valid_disks+=("$disk")
      ((i++))
    fi
  done
  echo "" >&2
  
  local selection
  read -p "Select (1-${#valid_disks[@]}): " selection </dev/tty
  
  if ! [[ "$selection" =~ ^[0-9]+$ ]] || [ "$selection" -lt 1 ] || [ "$selection" -gt ${#valid_disks[@]} ]; then
    echo "Error: Invalid selection" >&2
    exit 1
  fi
  
  echo "${valid_disks[$((selection-1))]}"
}

# Select primary disk
echo ""
PRIMARY_DISK=$(select_disk "Select PRIMARY disk (boot + system + data):" "")
echo "Selected primary: $PRIMARY_DISK"

# For terra, also select secondary disk
SECONDARY_DISK=""
if [ "$HOST" = "terra" ]; then
  echo ""
  SECONDARY_DISK=$(select_disk "Select SECONDARY disk (data mirror):" "$PRIMARY_DISK")
  echo ""
  echo "Selected secondary: $SECONDARY_DISK"
fi

# Update disks.json with selected disks
echo ""
echo "==> Updating disk configuration..."

DISKS_FILE="$SCRIPT_DIR/hosts/$HOST/disks.json"

if [ "$HOST" = "terra" ]; then
  cat > "$DISKS_FILE" << EOF
{
  "disk1": "$PRIMARY_DISK",
  "disk2": "$SECONDARY_DISK"
}
EOF
else
  cat > "$DISKS_FILE" << EOF
{
  "disk1": "$PRIMARY_DISK"
}
EOF
fi

echo "    Updated: $DISKS_FILE"

# Confirm before deploying
echo ""
echo "=== Deployment Summary ==="
echo "  Host: $HOST"
echo "  Target: root@$IP"
echo "  Architecture: $ARCH"
echo "  Primary disk: $PRIMARY_DISK"
[ -n "$SECONDARY_DISK" ] && echo "  Secondary disk: $SECONDARY_DISK"
echo ""
echo "WARNING: This will ERASE all data on the selected disk(s)!"
echo ""
read -p "Continue with deployment? (yes/no): " CONFIRM

if [ "$CONFIRM" != "yes" ]; then
  echo "Aborted."
  exit 1
fi

LUKS_PASSWORD="nixos-temp-password"

echo ""
echo "==> Creating LUKS password file on target..."
ssh_target "printf '%s' '$LUKS_PASSWORD' > /tmp/luks-password && chmod 600 /tmp/luks-password"

echo ""
echo "==> Deploying $HOST to root@$IP (without reboot)..."
echo ""

# Run nixos-anywhere WITHOUT reboot phase - we'll enroll TPM first
export SSHPASS="$SSH_PASS"
nix run github:nix-community/nixos-anywhere -- \
  --env-password \
  --phases "kexec,disko,install" \
  --flake ".#${HOST}-${ARCH}" \
  "root@${IP}"

echo ""
echo "==> Enrolling TPM keys for LUKS devices..."
echo ""

# Get partition labels based on host
if [ "$HOST" = "terra" ]; then
  PARTITIONS="sys data1 data2"
elif [ "$HOST" = "luna" ]; then
  PARTITIONS="sys store"
else
  PARTITIONS="sys"
fi

# Enroll TPM keys - need to unmount and close LUKS first
echo "==> Closing LUKS devices for TPM enrollment..."

# Unmount and export ZFS first (it's on top of LUKS)
ssh_target "umount -R /mnt 2>/dev/null; zpool export -a 2>/dev/null; true"

# Close LUKS devices
if [ "$HOST" = "terra" ]; then
  ssh_target "cryptsetup close data2-crypt; cryptsetup close data1-crypt; cryptsetup close sys-crypt" 2>/dev/null || true
elif [ "$HOST" = "luna" ]; then
  ssh_target "cryptsetup close store-crypt; cryptsetup close sys-crypt" 2>/dev/null || true
fi

# Write password to temp file (no newline - disko uses raw file content)
TPM_SUCCESS=true
ssh_target "printf '%s' '$LUKS_PASSWORD' > /tmp/luks-enroll-pass && chmod 600 /tmp/luks-enroll-pass"

for part in $PARTITIONS; do
  echo "Enrolling TPM for /dev/disk/by-partlabel/$part..."
  if ! ssh_target "systemd-cryptenroll --tpm2-device=auto --tpm2-pcrs=0+7 --unlock-key-file=/tmp/luks-enroll-pass /dev/disk/by-partlabel/$part 2>&1"; then
    echo "  Warning: TPM enrollment failed for $part (TPM may not be available)"
    TPM_SUCCESS=false
  fi
done

ssh_target "rm -f /tmp/luks-enroll-pass"

echo ""
echo "==> Rebooting target..."
ssh_target "reboot" || true

echo ""
echo "==> Deployment complete!"
echo ""
if [ "$TPM_SUCCESS" = true ]; then
  echo "TPM enrollment succeeded - system should unlock automatically on boot."
else
  echo "TPM enrollment failed - use password on boot: $LUKS_PASSWORD"
fi
