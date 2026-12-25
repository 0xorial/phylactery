# The installer joins the Wi-Fi of the config volume, and says why when it does not (#31).
# mac80211_hwsim gives the machine two Wi-Fi cards that hear each other. One goes into a
# network namespace of its own with an access point and a DHCP server: the router. The other
# is the machine's, with the unit and the module of the ISO (bootstrap/config-network.nix)
# and a FAT disk as the config volume.
{ pkgs }:

let
  # Quotes, a comment sign, a backslash and a space: what a file format can trip over.
  name = ''Home "5G" #1'';
  password = ''a#b "c"\d$(e)'';
  hostapdConf = pkgs.writeText "hostapd.conf" ''
    interface=wlan0
    driver=nl80211
    ssid2="${name}"
    hw_mode=g
    channel=6
    wpa=2
    wpa_key_mgmt=WPA-PSK SAE
    rsn_pairwise=CCMP
    ieee80211w=1
    wpa_passphrase=${password}
    sae_password=${password}
    bss=wlan0_1
    ssid=Old router
    wpa=2
    wpa_key_mgmt=WPA-PSK
    rsn_pairwise=CCMP
    wpa_passphrase=${password}
  '';
in
pkgs.testers.nixosTest {
  name = "phylactery-wifi";

  nodes.machine = { lib, ... }: {
    imports = [ ../bootstrap/config-network.nix ];
    networking.wireless.enable = lib.mkOverride 0 true;   # qemu-vm.nix switches it off
    networking.useDHCP = lib.mkOverride 0 true;           # as on the ISO
    networking.firewall.enable = false;
    boot.kernelModules = [ "mac80211_hwsim" ];
    virtualisation.emptyDiskImages = [ 64 ];
    environment.systemPackages = [ (import ../bootstrap/config-volume.nix pkgs) pkgs.dosfstools pkgs.mtools ];

    systemd.services.router = {
      description = "Access point and DHCP server in a network namespace";
      wantedBy = [ "multi-user.target" ];
      before = [ "phylactery-config-network.service" ];
      after = [ "systemd-modules-load.service" ];
      path = with pkgs; [ iproute2 iw hostapd dnsmasq ];
      script = ''
        ip netns add router
        iw phy "$(cat /sys/class/net/wlan0/phy80211/name)" set netns name router
        ip -n router addr add 192.168.77.1/24 dev wlan0
        ip netns exec router dnsmasq --interface=wlan0 --bind-dynamic --dhcp-range=192.168.77.10,192.168.77.99 --port=0 --no-resolv --dhcp-leasefile=/run/router.leases
        exec ip netns exec router hostapd ${hostapdConf}
      '';
    };
  };

  testScript = ''
    import shlex

    name = ${builtins.toJSON name}
    password = ${builtins.toJSON password}

    def volume(text):
        """The config volume with this phylactery.conf, read as at the start of the stick."""
        machine.succeed(
            "if mountpoint -q /run/phylactery-config; then umount /run/phylactery-config; fi",
            "mkfs.vfat --mbr=n -F 32 -n PHYLACTERY /dev/vdb",
            f"printf %s {shlex.quote(text)} > /tmp/phylactery.conf",
            "mcopy -o -i /dev/vdb /tmp/phylactery.conf ::/",
            "udevadm trigger --settle /dev/vdb",
        )

    def report():
        """What the installer says when it has no network."""
        return machine.succeed("source $(command -v config-volume) && cv_wifi && cv_wifi_report")

    machine.start()
    machine.wait_until_succeeds("journalctl -u router.service | grep AP-ENABLED", timeout=30)
    machine.wait_for_unit("phylactery-config-network.service")

    with subtest("no config volume: no Wi-Fi is started"):
        machine.succeed("journalctl -u phylactery-config-network | grep 'none found, leaving DHCP in charge'")
        machine.fail("systemctl is-active wpa_supplicant.service")

    with subtest("settings that cannot work: the unit fails and does not show the password"):
        volume("wifi_name=x\nwifi_password=sevenxx\n")
        machine.fail("systemctl restart phylactery-config-network.service")
        machine.succeed("journalctl -u phylactery-config-network | grep 'wifi_password has 7 characters'")
        machine.fail("journalctl -b | grep -v backdoor | grep sevenxx")

    with subtest("unknown name: the installer says so and lists what is there"):
        volume(f"wifi_name={name.lower()}\nwifi_password={password}\n")
        machine.succeed("systemctl restart phylactery-config-network.service")
        machine.wait_until_succeeds("wpa_cli -i wlan1 scan_results | grep -q 02:00", timeout=30)
        said = report()
        assert "no network named" in said and "Home" in said, said

    # name has WPA2 and WPA3, "Old router" WPA2 alone: a wrong password looks different there.
    for network in [name, "Old router"]:
        with subtest(f"wrong password for {network}: the installer says so"):
            volume(f"wifi_name={network}\nwifi_password=not the password\n")
            machine.succeed("systemctl restart phylactery-config-network.service")
            machine.wait_until_succeeds(
                "source $(command -v config-volume) && cv_wifi && cv_wifi_report | grep 'refuses the password'", timeout=40)

    with subtest("WPA2 alone: joined, no address there, and the installer says that"):
        volume(f"wifi_name=Old router\nwifi_password={password}\n")
        machine.succeed("systemctl restart phylactery-config-network.service")
        machine.wait_until_succeeds("wpa_cli -i wlan1 status | grep wpa_state=COMPLETED", timeout=30)
        said = report()
        assert "without an address" in said, said

    with subtest("WPA2 and WPA3: joined, with an address from the router"):
        volume(f"wifi_name={name}\nwifi_password={password}\n")
        machine.succeed("systemctl restart phylactery-config-network.service")
        machine.wait_until_succeeds("wpa_cli -i wlan1 status | grep wpa_state=COMPLETED", timeout=30)
        machine.wait_until_succeeds("ip -4 addr show dev wlan1 | grep 192.168.77.", timeout=30)

    with subtest("the password: for root only, and in no log"):
        assert machine.succeed("stat -c '%U %a' /etc/phylactery/wifi.conf").split() == ["root", "600"]
        machine.fail("journalctl -b -u wpa_supplicant -u phylactery-config-network | grep -F 'a#b'")

    with subtest("the installed system: the file is missing, the unit fails"):
        machine.succeed("systemctl stop wpa_supplicant.service", "rm /etc/phylactery/wifi.conf")
        machine.fail("systemctl start wpa_supplicant.service")
        said = report()
        assert "does not answer" in said, said
  '';
}
