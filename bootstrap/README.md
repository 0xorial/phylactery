# Installer ISO

Live NixOS image with the Phylactery installer baked in. Flake attribute:
`.#packages.<system>.installerIso` (`aarch64-linux`, `x86_64-linux`).

## Build

```bash
./scripts/build-iso.sh              # -> result.iso
./scripts/build-iso.sh ~/path/out.iso
```

On macOS, `build-iso.sh` uses a Lima VM.

## Install

1. Boot the ISO (UEFI, Secure Boot in setup mode).
2. Pick `terra` or `luna` in the installer menu.

See [docs/install-enrollment-flow.md](../docs/install-enrollment-flow.md).
