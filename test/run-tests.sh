#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."

UTMCTL="/Applications/UTM.app/Contents/MacOS/utmctl"
VM_NAME="nixos-test-runner"
VM_DIR="test/.vm"
SSH_KEY="$VM_DIR/id_ed25519"
SSH_PORT=2222

NIX="nix --extra-experimental-features nix-command --extra-experimental-features flakes"

echo "=== NixOS VM Integration Tests ==="

# Check UTM installed
if [ ! -f "$UTMCTL" ]; then
    echo "UTM not found. Install: brew install --cask utm"
    exit 1
fi

# First-time setup
if ! $UTMCTL list 2>/dev/null | grep -q "$VM_NAME"; then
    echo ""
    echo "=== First-time setup ==="
    echo ""
    echo "Creating NixOS test runner VM..."
    mkdir -p "$VM_DIR"
    
    # Generate SSH key if not exists
    if [ ! -f "$SSH_KEY" ]; then
        ssh-keygen -t ed25519 -f "$SSH_KEY" -N "" -q
        echo "Generated SSH key: $SSH_KEY"
    fi
    
    SSH_PUBKEY=$(cat "${SSH_KEY}.pub")
    
    echo ""
    echo "Please create a NixOS VM in UTM manually:"
    echo ""
    echo "1. Download NixOS ISO: https://nixos.org/download#nixos-iso"
    echo "2. UTM -> Create New VM -> Virtualize -> Linux"
    echo "3. Settings:"
    echo "   - Boot ISO: the downloaded NixOS ISO"
    echo "   - Memory: 8192 MB"
    echo "   - CPU: 4 cores"  
    echo "   - Disk: 64 GB"
    echo "4. Network -> Port Forward: Host $SSH_PORT -> Guest 22"
    echo "5. Name it: $VM_NAME"
    echo "6. Boot and run in the installer:"
    echo ""
    echo "   curl -sL https://raw.githubusercontent.com/YOUR_USER/nix-terra-luna/main/test/install-vm.sh | bash"
    echo ""
    echo "   Or manually partition and install NixOS with:"
    echo "   - SSH enabled"
    echo "   - User 'nixos' with this SSH key:"
    echo "   $SSH_PUBKEY"
    echo ""
    exit 0
fi

# Start VM if not running
if ! $UTMCTL status "$VM_NAME" 2>/dev/null | grep -q "started"; then
    echo "Starting VM..."
    $UTMCTL start "$VM_NAME"
    echo "Waiting for boot (30s)..."
    sleep 30
fi

# Wait for SSH
echo "Waiting for SSH..."
for i in {1..30}; do
    if ssh -p $SSH_PORT -i "$SSH_KEY" -o ConnectTimeout=2 -o StrictHostKeyChecking=no nixos@localhost true 2>/dev/null; then
        break
    fi
    sleep 2
done

# Sync and run tests
echo "Syncing code..."
rsync -avz --delete -e "ssh -p $SSH_PORT -i $SSH_KEY -o StrictHostKeyChecking=no" \
    --exclude='.git' --exclude='result' --exclude='test/.vm' \
    ./ nixos@localhost:~/nix-terra-luna/

echo ""
echo "Running tests..."
ssh -p $SSH_PORT -i "$SSH_KEY" -o StrictHostKeyChecking=no nixos@localhost \
    "cd ~/nix-terra-luna && nix build .#checks.x86_64-linux.integration --print-build-logs"

echo ""
echo "=== Tests passed! ==="
