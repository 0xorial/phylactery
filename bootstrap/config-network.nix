# The installer's network from the config volume: a static address, a Wi-Fi (#31). In a file
# of its own because test/wifi.nix runs it too, without the rest of the ISO.
{ lib, pkgs, ... }:

let
  configVolume = import ./config-volume.nix pkgs;
in
{
  imports = [ ../modules/wifi.nix ];

  # The unit below starts wpa_supplicant when the volume names a network. By itself it does
  # not start: most sticks name none.
  phylactery.wifi.enable = true;
  systemd.services.wpa_supplicant.wantedBy = lib.mkForce [ ];

  # If removable media carries a phylactery.conf with `ip=`, bring that static address
  # up so a headless install is reachable where there is no DHCP; with `wifi_name=`, join
  # that network. No volume or neither key is a no-op. Not ordered before
  # sshd on purpose: sshd binds 0.0.0.0, so an address added afterwards is
  # served just the same - and holding sshd behind the volume scan made the
  # installer menu appear before sshd was listening (the e2e's shim injection
  # then found nothing to connect to). See bootstrap/config-volume.sh.
  systemd.services.phylactery-config-network = {
    description = "Network from the Phylactery config volume";
    wantedBy = [ "multi-user.target" ];
    after = [ "systemd-udevd.service" "local-fs.target" ];
    # The unit's PATH does not include the system profile.
    path = with pkgs; [ bash util-linux iproute2 coreutils gnugrep gnused gawk systemd ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
    };
    script = "exec ${configVolume}/bin/config-volume installer-network";
  };
}
