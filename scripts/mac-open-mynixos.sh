#!/usr/bin/env bash
# RUN THIS ON THE MAC (not inside a container), from the repo directory that is
# shared into the dev container as /workspace.
#
# Opens a narrow, temporary path from the container to the `mynixos` build VM:
# one forwarded TCP port to that VM's sshd, plus Lima's client key copied into
# the shared tree. The container gets a shell in the VM and nothing else - no
# macOS command execution, unlike the hive `host` daemon.
#
# Ctrl-C closes it; nothing persists except the copied key (delete it after).
#
# Env: MYNIXOS_FWD_PORT (default 2223), MYNIXOS_FWD_BIND (default 0.0.0.0),
#      LIMA_VM (default mynixos).
set -euo pipefail

port="${MYNIXOS_FWD_PORT:-2223}"
bind="${MYNIXOS_FWD_BIND:-0.0.0.0}"
vm="${LIMA_VM:-mynixos}"
repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

command -v limactl >/dev/null || { echo "limactl not found (brew install lima)"; exit 1; }

if [ "$(limactl list "$vm" --format '{{.Status}}' 2>/dev/null)" != "Running" ]; then
  echo "==> starting $vm (it is usually stopped)"
  limactl start "$vm"
fi

sshport="$(limactl list "$vm" --format '{{.SSHLocalPort}}')"
[ -n "$sshport" ] || { echo "could not read SSH port for $vm"; exit 1; }

# What the VM can see of the Mac. Whoever holds the key inherits this reach, so
# read it BEFORE handing the key over - if your home is mounted here, the
# isolation is nominal rather than real.
echo "==> Mac paths mounted into $vm:"
awk '/^mounts:/{f=1} f&&/^[^ -]/&&!/^mounts:/{f=0} f' "$HOME/.lima/$vm/lima.yaml" 2>/dev/null \
  | sed 's/^/    /' | grep . || echo "    (none declared in lima.yaml)"

install -m 600 "$HOME/.lima/_config/user" "$repo/.mynixos-key"
echo "==> key  -> $repo/.mynixos-key  (gitignored; delete when done)"
echo "==> user -> $(id -un)"
echo ""
echo "    Tell the container to run:"
echo "      MYNIXOS_SSH_HOST=host.docker.internal MYNIXOS_SSH_PORT=$port \\"
echo "      MYNIXOS_SSH_USER=$(id -un) FIRMWARE=1 E2E_ARCH=x86_64-linux \\"
echo "      ./scripts/build-iso.sh ./result-x86.iso"
echo ""
[ "$bind" = "0.0.0.0" ] && echo "    NOTE: bound to all interfaces (LAN-visible while this runs)."
echo "==> forwarding $bind:$port -> 127.0.0.1:$sshport   (Ctrl-C to close)"

exec python3 - "$bind" "$port" "$sshport" <<'PY'
import socket, socketserver, sys, threading

bind, port, target = sys.argv[1], int(sys.argv[2]), int(sys.argv[3])

def pump(a, b):
    try:
        while True:
            d = a.recv(65536)
            if not d:
                break
            b.sendall(d)
    except OSError:
        pass
    finally:
        for s in (a, b):
            try:
                s.shutdown(socket.SHUT_RDWR)
            except OSError:
                pass

class Handler(socketserver.BaseRequestHandler):
    def handle(self):
        try:
            up = socket.create_connection(("127.0.0.1", target))
        except OSError:
            return
        t = threading.Thread(target=pump, args=(self.request, up), daemon=True)
        t.start()
        pump(up, self.request)
        t.join()

class Server(socketserver.ThreadingTCPServer):
    allow_reuse_address = True
    daemon_threads = True

Server((bind, port), Handler).serve_forever()
PY
