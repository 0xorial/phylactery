# Minimal NixOS ISO for nixos-anywhere

A stripped-down NixOS ISO optimized for running `nixos-anywhere` on Apple Silicon Macs via UTM.

## Building

Requires a Linux environment (Lima VM on macOS):

```bash
limactl shell mynixos -- bash -c 'cd /Users/timurseitosmanov/repos/nix-terra-luna && nix build .#packages.aarch64-linux.minimalIso && cp result/iso/*.iso /Users/timurseitosmanov/Downloads/nixos-minimal.iso && echo "Done: ~/Downloads/nixos-minimal.iso"'

nix build .#packages.aarch64-linux.minimalIso

cp result/iso/*.iso /Users/timurseitosmanov/Downloads/nixos-minimal.iso


```

## Usage

1. Create a new VM in UTM with the ISO
2. Boot the VM - it will auto-login and display the SSH IP
3. Run nixos-anywhere from your Mac:
   ```bash
   nixos-anywhere --flake .#terra root@<ip>
   ```

---

## Development History

### Iteration 1: Initial Minimal ISO

**Goal:** Create smallest possible ISO that just exposes SSH.

**Config:**

```nix
imports = [ "${modulesPath}/installer/cd-dvd/installation-cd-minimal.nix" ];
documentation.enable = false;
boot.supportedFilesystems = lib.mkForce [ "vfat" "ext4" ];
hardware.enableRedistributableFirmware = lib.mkForce false;
boot.initrd.includeDefaultModules = lib.mkForce false;
boot.initrd.availableKernelModules = lib.mkForce [
  "virtio_pci" "virtio_blk" "virtio_scsi" "virtio_net" "virtio_mmio"
  "ext4" "vfat" "iso9660" "squashfs" "overlay"
];
```

**Error:**

```
/dev/mapper/control: open failed: No such device
Failure to communicate with kernel device-mapper driver.
Incompatible libdevmapper 1.02.209 (2025-09-09) and kernel driver (unknown version).
```

**Fix:** Added `dm_mod` and `loop` to kernel modules (device-mapper needed for live ISO squashfs overlay).

---

### Iteration 2: Device-mapper modules added

**Config change:**

```nix
boot.initrd.availableKernelModules = lib.mkForce [
  ...
  "dm_mod" "loop"
];
```

**Error:** Still hanging on "waiting for device /dev/root to appear"

**Analysis:** Modules were in `availableKernelModules` (loaded on-demand) but needed to be in `kernelModules` (loaded at boot).

**Fix:** Moved `dm_mod` and `loop` to `boot.initrd.kernelModules`.

---

### Iteration 3: Modules loaded early

**Config change:**

```nix
boot.initrd.kernelModules = lib.mkForce [ "dm_mod" "loop" ];
```

**Error:** Still hanging - `/dev/root` not appearing.

**Analysis:** UTM presents ISO as USB mass storage device. Need USB and SCSI modules.

**Fix:** Added USB and SCSI modules:

```nix
boot.initrd.availableKernelModules = lib.mkForce [
  ...
  "usb_storage" "uas" "xhci_pci" "xhci_hcd" "ehci_pci" "ohci_pci"
  "sr_mod" "sd_mod" "cdrom"
];
boot.initrd.kernelModules = lib.mkForce [ "dm_mod" "loop" "usb_storage" "sr_mod" ];
```

---

### Iteration 4: USB/SCSI modules added

**Result:** ISO boots successfully!

**Error:**

```
nixos login: nixos (automatic login)
Cannot execute /run/current-system/sw/bin/bash: No such file or directory
```

**Analysis:** Stripped too much - bash not included.

**Fix:** Added `bashInteractive` to packages:

```nix
environment.systemPackages = lib.mkForce (with pkgs; [ bashInteractive disko rsync ]);
```

---

### Iteration 5: Bash added

**Result:** Login works!

**Feedback:**

- Missing basic commands (`ls`, `cat`)
- Locale warnings: `cannot change locale (en_US.UTF-8)`
- Want IP address printed on boot

**Fix:**

- Added `busybox` for basic utilities
- Added `show-ip` systemd service
- Set locale to `C.UTF-8`

---

### Iteration 6: Busybox and show-ip service

**Config change:**

```nix
environment.systemPackages = lib.mkForce (with pkgs; [ bashInteractive busybox disko rsync ]);

systemd.services.show-ip = {
  description = "Show IP address on console";
  wantedBy = [ "multi-user.target" ];
  after = [ "network-online.target" ];
  wants = [ "network-online.target" ];
  serviceConfig.Type = "oneshot";
  script = ''
    echo "SSH ready! Connect with:"
    ...
  '';
};
```

**Error:**

- Locale warnings still appearing
- `show-ip` output not visible (went to journal, not console)

**Analysis:**

- `i18n.supportedLocales` alone doesn't work - need to use built-in `C.UTF-8`
- Service output goes to journal by default, need to redirect to TTY

**Fix:**

```nix
i18n.defaultLocale = lib.mkForce "C.UTF-8";
i18n.supportedLocales = lib.mkForce [ "C.UTF-8/UTF-8" ];

systemd.services.show-ip = {
  ...
  serviceConfig = {
    Type = "oneshot";
    StandardOutput = "tty";
    TTYPath = "/dev/ttyAMA0";
  };
  script = ''
    sleep 2  # Wait for DHCP
    ...
  '';
};
```

Also switched from busybox `ip`/`grep` to `iproute2`/`gnugrep` (busybox versions don't support `-oP` regex).

---

### Iteration 7: Console output and locale fixed

**Result:** Working! IP displayed on boot.

**Feedback:** Is this enough for nixos-anywhere?

**Analysis:** nixos-anywhere needs additional tools for disk partitioning and system installation.

**Fix:** Added nixos-anywhere requirements:

```nix
environment.systemPackages = lib.mkForce (with pkgs; [
  bashInteractive busybox iproute2 gnugrep
  # nixos-anywhere requirements
  disko rsync gnutar gzip coreutils util-linux
  parted e2fsprogs dosfstools cryptsetup lvm2 zfs
]);

nix.settings.experimental-features = [ "nix-command" "flakes" ];
```

---

### Iteration 8: show-ip service failures

**Error:** `show-ip.service` failing with exit code 1, but no error in journal.

**Analysis:**

- Script worked when run manually
- `StandardOutput = "tty"` and `TTYPath = "/dev/ttyAMA0"` caused systemd to fail acquiring the TTY

**Fix:** Removed systemd TTY handling, script writes directly to TTYs:

```nix
serviceConfig = {
  Type = "oneshot";
  # Removed StandardOutput/TTYPath
};
script = ''
  ...
  } | tee /dev/ttyAMA0 /dev/tty1 2>/dev/null || true
'';
```

---

### Iteration 9: Script interpreter issues

**Error:** Script failing silently - POSIX shell incompatibilities.

**Analysis:**

- NixOS systemd `script` uses `/bin/sh` by default
- `grep -oP` (Perl regex) not available
- Variable name `ip` conflicted with `ip` command

**Fix:** Used `pkgs.writeShellScript` for proper bash, switched to `awk`, renamed variable:

```nix
script = let
  showIpScript = pkgs.writeShellScript "show-ip" ''
    myip=$(ip -4 addr show "$name" | awk '/inet / {split($2,a,"/"); print a[1]}')
  '';
in "${showIpScript}";
```

---

### Iteration 10: Build improvements

**Changes:**

- Fixed root password warning by using `initialPassword = lib.mkForce "root"` and `initialHashedPassword = lib.mkForce null`
- Switched from deprecated `nixos-generators` to native flake build: `nix build .#packages.aarch64-linux.minimalIso`
- Reduced compression level from 22 to 1 for faster builds (`isoImage.squashfsCompression = "zstd -Xcompression-level 1"`) size increased roughly from 450MB to 650MB

---

## Final Configuration Summary

Key settings for a bootable minimal NixOS ISO on UTM/QEMU (aarch64):

| Setting                              | Value                                     | Why                                      |
| ------------------------------------ | ----------------------------------------- | ---------------------------------------- |
| `boot.initrd.kernelModules`          | `dm_mod`, `loop`, `usb_storage`, `sr_mod` | Required for live ISO mounting           |
| `boot.initrd.availableKernelModules` | virtio\_\*, USB, SCSI modules             | Hardware support                         |
| `boot.loader.timeout`                | `0`                                       | Skip boot menu                           |
| `i18n.defaultLocale`                 | `C.UTF-8`                                 | Avoid locale warnings without extra data |
| `isoImage.squashfsCompression`       | `zstd -Xcompression-level 3`              | Fast builds (use 22 for smallest size)   |
| Script output                        | `tee /dev/ttyAMA0 /dev/tty1`              | Write to console directly from script    |

## Size

- Minimal (SSH only): ~450MB
- With nixos-anywhere tools: ~600-800MB
