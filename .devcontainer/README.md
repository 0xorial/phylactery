# Dev harness: devcontainer on colima

Linux dev environment for this repo — nix builds, the NixOS integration tests,
and QEMU boot-testing of the installer ISO (with emulated TPM) all run inside
one container. Replaces the hand-managed Lima VM for day-to-day work.

```
Mac (Apple Silicon, M3+)
└── colima VM (Lima under the hood, vz + nested virtualization)
    └── devcontainer  ← nix, qemu, swtpm, Claude Code
        └── QEMU VMs  ← boot the installer ISO, terra/luna test machines
```

Everything here targets **aarch64-linux natively**. x86_64 artifacts for real
hardware are built on x86 hardware when needed (the flake builds every host
for both arches).

## Host setup

**Works as-is with Docker Desktop** (no KVM: nix builds run at full native
speed; QEMU VM boots fall back to TCG emulation — slower, fine for smoke
tests). The `devcontainer` CLI comes from `npm install -g @devcontainers/cli`,
or use VS Code's Dev Containers extension.

**Optional — fast VM boots via KVM** (Docker Desktop's VM has no nested
virtualization as of 4.41): switch the backend to colima.

```bash
brew install colima

# vz + nested virtualization needs an M3+ Mac and recent macOS
colima start --vm-type vz --nested-virtualization --cpu 6 --memory 12 --disk 80
docker context use colima

# Verify KVM is available inside the colima VM:
colima ssh -- ls /dev/kvm
```

Then uncomment the `"runArgs": ["--device=/dev/kvm"]` line in
`devcontainer.json` and rebuild the container. If `--nested-virtualization`
isn't recognized, update colima; as a fallback, `colima start --edit` and set
`nestedVirtualization: true` under the vz config.

## Starting the container

From the repo root:

```bash
devcontainer up --workspace-folder .
devcontainer exec --workspace-folder . bash
```

(or VS Code → "Reopen in Container".)

Inside, run `claude` and authenticate once with `/login` — credentials persist
in a named volume across rebuilds.

## What runs inside

```bash
# Build the installer ISO (native aarch64)
nix build .#packages.aarch64-linux.installerIso

# Boot it headless in QEMU with an emulated TPM 2.0 + terra's two-disk layout
nix develop -c scripts/boot-iso-qemu.sh result/iso/*.iso

# NixOS integration tests (terra + luna VMs, requires KVM for sane speed)
nix build .#checks.aarch64-linux.integration

# Secure Boot: signed-boot enforcement + PCR7 TPM unlock, and tamper rejection
nix build .#checks.aarch64-linux.secureboot
nix build .#checks.aarch64-linux.secureboot-tamper
```

The QEMU serial console is on stdio (quit with `Ctrl-A X`). For scripted /
agent-driven sessions, expose it as telnet instead:

```bash
SERIAL_PORT=4444 nix develop -c scripts/boot-iso-qemu.sh result/iso/*.iso
# then: nc 127.0.0.1 4444
```

Machine state (disks, TPM state, EFI vars) lives in `.qemu-state/`; delete it
to get a factory-fresh machine.

## Known gaps

- **Secure Boot emulation**: `boot-iso-qemu.sh` uses plain OVMF, which does not
  enforce Secure Boot — that path is for installer/boot smoke tests only. SB is
  instead covered by the `checks.secureboot{,-tamper}` NixOS tests, which run
  SB-enforcing OVMF (`OVMFFull`) with auto-enrolled keys (see `test/secure-boot.nix`).
  The one thing still needing UTM or real hardware is the full SB-enable →
  TPM-enroll flow against the *real disko layout* (LUKS-on-ZFS, multi-disk).
- **UTM**: stays on the host as the manual, "real Apple virtualization" smoke
  test (`scripts/rebuild-and-boot.sh`). The container cannot reach it.
