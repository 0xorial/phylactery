#!/usr/bin/env bash
# Installer e2e — VM on the Mac (qemu + hvf, L1), fed by the dev container.
#
#   Test VM:   qemu-system-aarch64 -accel hvf on THIS Mac (fast, like UTM).
#   Build+cache: the nix dev container (has nix); serves the nix cache.
#   Plumbing:  a Mac-side TCP forward bridges Mac 127.0.0.1:15959 -> container,
#              so the guest reaches the container's cache at 10.0.2.2:15959.
#
# Nothing runs the VM inside the container; nothing big is copied (only the
# ~570MB ISO + firmware). Requires: qemu + swtpm on the Mac (brew), the dev
# container running with nix.
set -euo pipefail

repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CID="${E2E_CONTAINER:-focused_tesla}"       # dev container with nix
cstate="/tmp/phylactery"                    # repo copy inside the container
cstatedir="$cstate-e2e-state"               # container's e2e state dir
mstate="$repo-e2e-state"                    # Mac's e2e state dir
host="${E2E_HOST:-luna}"
stop="${E2E_STOP_AFTER:-}"
port=15959
fwd_pid=""

cleanup() {
  [ -n "$fwd_pid" ] && kill "$fwd_pid" 2>/dev/null || true
  # [h] bracket so the pattern doesn't match pkill's own shell command line
  docker exec "$CID" sh -c "pkill -f '[h]ttp.server $port' 2>/dev/null" 2>/dev/null || true
}
trap cleanup EXIT

for c in qemu-system-aarch64 swtpm; do
  command -v "$c" >/dev/null || { echo "$c not found (brew install qemu swtpm)"; exit 1; }
done
docker inspect "$CID" >/dev/null 2>&1 || { echo "dev container '$CID' not running"; exit 1; }
mkdir -p "$mstate"

echo "==> [1/6] sync repo into container"
COPYFILE_DISABLE=1 tar --no-xattrs --no-fflags --no-mac-metadata -czf - -C "$repo" \
  --exclude=.git --exclude='result*' --exclude=test/.vm . \
| docker exec -i -u vscode "$CID" bash -c "rm -rf '$cstate' && mkdir -p '$cstate' && tar --warning=no-unknown-keyword -xzf - -C '$cstate'"

echo "==> [2/6] build in container (ISO + closures + cache + firmware export)"
docker exec -u vscode -w "$cstate" "$CID" bash -lc \
  "export NIX_PATH=\"\${NIX_PATH:-nixpkgs=flake:nixpkgs}\"; E2E_HOST='$host' E2E_STATE='$cstatedir' E2E_EXPORT_ARTIFACTS=1 scripts/e2e-prefetch.sh"

echo "==> [3/6] mark cache hermetic + start cache server in container"
docker exec "$CID" sh -c "printf '1\n' > '$cstatedir/cache/hermetic'"
# [h] bracket so the pattern doesn't match pkill's own shell command line
docker exec "$CID" sh -c "pkill -f '[h]ttp.server $port' 2>/dev/null || true"
docker exec -d "$CID" sh -c "cd '$cstatedir/cache' && python3 -m http.server $port --bind 0.0.0.0"
sleep 1
docker exec "$CID" sh -c "wget -qO- http://127.0.0.1:$port/nix-cache-info >/dev/null && echo '    container cache OK'"

echo "==> [4/6] copy ISO + firmware to the Mac ($mstate)"
docker cp "$CID:$cstatedir/installer.iso" "$mstate/installer.iso"
mkdir -p "$mstate/firmware"
docker cp "$CID:$cstatedir/firmware/AAVMF_CODE.fd" "$mstate/firmware/AAVMF_CODE.fd"
docker cp "$CID:$cstatedir/firmware/AAVMF_VARS.fd" "$mstate/firmware/AAVMF_VARS.fd"

echo "==> [5/6] start Mac->container cache forwarder (127.0.0.1:$port)"
python3 "$repo/scripts/mac-cache-forward.py" "$port" "$CID" "$port" >"$mstate/forward.log" 2>&1 &
fwd_pid=$!
sleep 1
curl -sf --max-time 8 "http://127.0.0.1:$port/nix-cache-info" >/dev/null && echo "    forward OK (Mac reaches container cache)"

# driver deps on the Mac (pexpect only)
venv="$mstate/venv"
[ -x "$venv/bin/python3" ] || python3 -m venv "$venv"
"$venv/bin/python3" -c 'import pexpect' 2>/dev/null || "$venv/bin/pip" -q install pexpect

# firmware: UTM's edk2 (secure-boot fidelity) if present, else the exported AAVMF
utm_code="/Applications/UTM.app/Contents/Resources/qemu/edk2-aarch64-secure-code.fd"
code="$mstate/firmware/AAVMF_CODE.fd"
[ "${E2E_FIRMWARE:-utm}" = utm ] && [ -f "$utm_code" ] && code="$utm_code"

# free guest-ssh forward port on the Mac (2222 is usually taken by colima/lima)
ssh_port="${E2E_SSH_PORT:-}"
if [ -z "$ssh_port" ]; then
  for p in 2222 18222 18223 18224; do
    lsof -nP -iTCP:"$p" -sTCP:LISTEN >/dev/null 2>&1 || { ssh_port=$p; break; }
  done
  : "${ssh_port:=18222}"
fi

echo "==> [6/6] run the VM on the Mac (accel=hvf, ssh_port=$ssh_port, host=$host)"
cd "$repo"
exec env \
  E2E_ACCEL=hvf \
  E2E_CACHE_REMOTE=1 \
  E2E_HERMETIC=1 \
  E2E_STATE="$mstate" \
  E2E_CODE="$code" \
  E2E_VARS="$mstate/firmware/AAVMF_VARS.fd" \
  E2E_HOST="$host" \
  E2E_STOP_AFTER="$stop" \
  E2E_SSH_PORT="$ssh_port" \
  "$venv/bin/python3" scripts/installer_e2e.py
