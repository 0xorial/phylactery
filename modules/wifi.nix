# Wi-Fi whose name and password are not in the nix store, where every user can read them and
# a cache would copy them: they are in a file on the machine (#31). The installer writes it
# from the config volume (wifi_name, wifi_password; cv_write_wifi_conf in
# bootstrap/config-volume.sh), on its own running system and on the one it installs. On the
# installed system it lies on the encrypted system volume.
{ config, lib, ... }:

let
  cfg = config.phylactery.wifi;
  credential = "wifi.conf";
in
{
  options.phylactery.wifi = {
    enable = lib.mkEnableOption "Wi-Fi with the networks in {option}`phylactery.wifi.file`";
    file = lib.mkOption {
      type = lib.types.str;
      default = "/etc/phylactery/wifi.conf";
      description = ''
        A wpa_supplicant configuration file with the networks to join, on the machine and
        not in the nix store. wpa_supplicant does not start without it.
      '';
    };
  };

  config = lib.mkIf cfg.enable {
    networking.wireless = {
      enable = true;
      userControlled = true;   # wpa_cli, for root: why is there no connection
      dbusControlled = false;
      extraConfigFiles = [ "/run/credentials/wpa_supplicant.service/${credential}" ];
    };
    systemd.services.wpa_supplicant = {
      # Assert and not Condition: a missing file is a failed unit, not a skipped one.
      unitConfig.AssertPathExists = cfg.file;
      # The daemon does not run as root, and the file is root's alone: systemd hands it a copy
      # in memory. A chown before the start fails, the unit sees /etc read-only.
      serviceConfig.LoadCredential = "${credential}:${cfg.file}";
    };
  };
}
