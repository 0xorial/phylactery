#!/usr/bin/env python3
# Mac-side TCP forwarder: listens on 127.0.0.1:<PORT> and bridges each
# connection into the dev container's cache via `docker exec`, so a qemu+hvf
# guest on the Mac (reaching 10.0.2.2:<PORT> = Mac localhost) pulls from the
# container's nix cache. No container changes, no published ports, no socat.
import socket, subprocess, sys, threading

LISTEN_PORT = int(sys.argv[1]) if len(sys.argv) > 1 else 15959
CONTAINER   = sys.argv[2] if len(sys.argv) > 2 else "focused_tesla"
TARGET_PORT = int(sys.argv[3]) if len(sys.argv) > 3 else 15959

def bridge(client):
    # connect to the container's cache port via a python one-liner over docker exec
    remote = f"import socket,sys,os;s=socket.create_connection(('127.0.0.1',{TARGET_PORT}));" \
             "import threading;" \
             "t=threading.Thread(target=lambda:[os.write(1,d) for d in iter(lambda:s.recv(65536),b'')]);" \
             "t.start();" \
             "[s.sendall(d) for d in iter(lambda:os.read(0,65536),b'')];s.close()"
    p = subprocess.Popen(["docker", "exec", "-i", CONTAINER, "python3", "-c", remote],
                         stdin=subprocess.PIPE, stdout=subprocess.PIPE)
    def c2r():
        try:
            for d in iter(lambda: client.recv(65536), b""):
                p.stdin.write(d); p.stdin.flush()
        except Exception: pass
        try: p.stdin.close()
        except Exception: pass
    def r2c():
        try:
            for d in iter(lambda: p.stdout.read1(65536), b""):
                client.sendall(d)
        except Exception: pass
        try: client.close()
        except Exception: pass
    threading.Thread(target=c2r, daemon=True).start()
    r2c()
    p.wait()

srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
srv.bind(("127.0.0.1", LISTEN_PORT))
srv.listen(64)
print(f"forwarding Mac 127.0.0.1:{LISTEN_PORT} -> {CONTAINER}:{TARGET_PORT}", flush=True)
while True:
    cli, _ = srv.accept()
    threading.Thread(target=bridge, args=(cli,), daemon=True).start()
