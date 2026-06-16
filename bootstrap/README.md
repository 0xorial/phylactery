# Installer ISO

Minimal NixOS live ISO for unattended installs on UTM/QEMU (aarch64).

## Build

Requires a Linux builder (Lima VM on macOS):

```bash
./scripts/build-iso.sh              # writes result.iso in repo root
./scripts/build-iso.sh ~/Downloads/nixos-installer.iso
```

## Install

1. Create a UTM VM (`./scripts/utm-new-vm.sh terra`) and attach the ISO.
2. Boot with firmware in **Secure Boot setup mode** (no PK enrolled).
3. Run `bootstrap/installer.sh terra` (or `luna`) from the live environment.

See [docs/install-enrollment-flow.md](../docs/install-enrollment-flow.md) for the
full boot-by-boot lifecycle (ESP key → SB enroll → TPM bind → steady state).

## Local cache (optional)

To avoid downloading the full closure from cache.nixos.org during install:

```bash
./scripts/serve-cache.sh terra   # leave running, then boot the installer
```

Build the ISO from the same tree so store paths match.
