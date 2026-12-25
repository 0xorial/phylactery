# 2026-12-25: Wi-Fi from the config volume, the password not in the nix store

Ticket: #31.

The user, while the stick for luna was made: "yeah put my network in it!", then to "the installer
has Wi-Fi switched off": "wtf", then "just do that fix first and then make the build".

## Before

`bootstrap/iso.nix` forced Wi-Fi off on the installer, without a reason written down, and the
installed hosts had none: both needed a cable.

## Chosen

- `wifi_name` and `wifi_password` in `phylactery.conf`. The installer joins at its start; the
  installed system gets the same network (`phylactery.wifi.enable` in the generated `site.nix`).
- The value of these two keys is the rest of the line. The other keys end at a `#`; a password
  can hold one.
- The password is in one file, `/etc/phylactery/wifi.conf`, for root only, on the encrypted system
  volume. `site.nix` says only that there is a Wi-Fi. systemd hands the file to wpa_supplicant.
- Settings that cannot work stop the installer before a disk is touched.
- wpa_supplicant through the module of nixpkgs: it is what the stock NixOS image has, and it needs
  no other daemon.

## Rejected

- `networking.wireless.networks.<name>.psk` in `site.nix`: the password lands in the nix store,
  where every user reads it.
- `pskRaw = "ext:..."` with nixpkgs' `secretsFile`: the network's name would then be in the nix
  store and in `site.nix`, and the password in a second file with a second syntax.
- The derived key instead of the password on the stick: it opens the same network, and WPA3 needs
  the password itself.
- NetworkManager: a second daemon and a state of its own, for one network.

## Not covered

A Wi-Fi without a password, one with a user name (WPA-Enterprise), one behind a login page.
