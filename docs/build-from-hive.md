# Building the installer ISO from a hive container

For an agent running inside the `hive-phylactery` container, where this repo is
`/workspace`. The container has no `nix`. Builds run in the `mynixos` Lima VM on
the Mac. The container reaches that VM's sshd and nothing else: no macOS command
execution, and `hive hostd` is deliberately not running.

## The command

```bash
MYNIXOS_SSH_HOST=host.docker.internal MYNIXOS_SSH_PORT=2222 \
MYNIXOS_SSH_USER=timurseitosmanov FIRMWARE=1 E2E_ARCH=x86_64-linux \
./scripts/build-iso.sh ./result-x86.iso
```

`scripts/build-iso.sh` tars the working tree (minus `.git` and `result*`) into
`/tmp/phylactery` inside the VM, runs `nix build .#packages.<arch>.installerIso`
(`installerIsoFirmware` with `FIRMWARE=1`) there, and streams the finished ISO
back over the same SSH connection into the output path. Nothing is mounted
between the container and the VM. The ISO lands in `/workspace`; `result-*.iso`
is gitignored.

Variants: drop `FIRMWARE=1` for the lean ISO the e2e uses; `E2E_ARCH=aarch64-linux`
for the arm image.

## What is behind it (measured 2026-09-17)

| Item | Value |
| ---- | ----- |
| VM | Lima `mynixos`: aarch64, vz, 8 CPU, 24 GB RAM, 60 GB disk |
| SSH target | `host.docker.internal:2222`. That is 192.168.5.2, which Lima's user-mode network NATs to the Mac's `127.0.0.1:2222`. No forwarder process is needed, so `scripts/mac-open-mynixos.sh` and its port 2223 are not required on colima |
| User, key | `timurseitosmanov`, `/workspace/.mynixos-key` (Lima's client key, mode 600, gitignored) |
| nix | 2.31.2 with `extra-platforms = x86_64-linux`, sandbox on |
| x86_64 | Rosetta binfmt at `/run/binfmt/rosetta` (flags OCF); `/run/binfmt` and `/run/rosetta` are in `sandbox-paths`. An `x86_64-linux` `runCommand` ran inside the sandbox on 2026-09-16 |
| Flake inputs | already in the VM's store; both ISO derivations evaluate in seconds from the synced tree |

Transport check that passed from the container: `bash -lc 'nix --version'` over
SSH, the tar sync, and `nix eval .#packages.{x86_64,aarch64}-linux.installerIso*.drvPath`.

## Before building

- Free space. Check with
  `ssh -i /workspace/.mynixos-key -p 2222 timurseitosmanov@host.docker.internal 'df -h /'`.
  It was 17 GB on 2026-09-17; the firmware ISO closure needs several GB. If it is
  short, ask the user. Do not garbage-collect or delete anything in the VM yourself.
- Connection refused means the VM is stopped. Only the Mac can start it
  (`limactl start mynixos`, about 20 s since the 2026-09-17 fix). Ask the user.

## Rules for the agent

- The key is for builds in this VM only. Do not copy it anywhere, and do not use
  the channel to probe other Mac services. The same gateway NAT exposes every
  `127.0.0.1`-bound port on the Mac to the container; that is pre-existing
  colima behaviour, not part of this grant.
- Do not run or request `hive hostd`. The point of this channel is that the
  container never gets macOS command execution.
- The VM's NixOS config is not in any repo (see
  [technical-challenges](technical-challenges.md#the-x86_64-iso-build-depends-on-undocumented-mynixos-vm-state)).
  Do not `nixos-rebuild`, change `nix.conf`, or garbage-collect there.
- The Mac home share is attached to the VM as a virtio-fs device but its boot
  mount fails, so `/Users/timurseitosmanov` in the VM is empty. Do not mount it.
  The build does not need it; the tree arrives by tar.
