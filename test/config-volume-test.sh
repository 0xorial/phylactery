#!/usr/bin/env bash
# bootstrap/config-volume.sh: what it makes of the Wi-Fi keys of phylactery.conf (#31).
#   config-volume-test.sh CONFIG_VOLUME_SH      (the flake check config-volume)
set -euo pipefail

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
export CV_MNT="$work/volume" SYS_NET_DIR="$work/net"
mkdir -p "$CV_MNT" "$SYS_NET_DIR"
# shellcheck source=../bootstrap/config-volume.sh
source "$1"

fail() { echo "FAILED: $*" >&2; [ ! -e "$work/err" ] || sed 's/^/  stderr: /' "$work/err" >&2; exit 1; }
conf() { printf "$1" > "$CV_MNT/phylactery.conf"; }
# wifi RC NAME PASSWORD WHAT: what cv_wifi makes of the file
wifi() {
  local rc=0
  cv_wifi 2> "$work/err" || rc=$?
  [ "$rc" = "$1" ] || fail "$4: returned $rc, expected $1"
  [ "$CV_WIFI_NAME" = "$2" ] || fail "$4: name '$CV_WIFI_NAME', expected '$2'"
  [ "$CV_WIFI_PASSWORD" = "$3" ] || fail "$4: password '$CV_WIFI_PASSWORD', expected '$3'"
  if [ "$rc" = 2 ]; then [ -s "$work/err" ] || fail "$4: refused without a word"
  else [ ! -s "$work/err" ] || fail "$4: something on stderr"; fi
}
says() { grep -Fq -- "$1" "$work/err" || fail "no '$1'"; }

rm -f "$CV_MNT/phylactery.conf";                               wifi 1 "" "" "no file"
conf '# wifi_name=a\n#wifi_password=b\n\nip=10.0.0.5/24\n';    wifi 1 "" "" "only in comments"
conf 'wifi_name=\nwifi_password=\n';                           wifi 1 "" "" "both empty"
conf 'wifi_name=HOME\nwifi_password=longenough\n';             wifi 0 HOME longenough "plain"
conf '  wifi_name = My Home 5G \r\nwifi_password = long enough \r\n'; wifi 0 "My Home 5G" "long enough" "spaces, Windows line ends"
conf 'wifi_name=HOME\nwifi_password=longenough';               wifi 0 HOME longenough "no newline at the end"
conf 'wifi_name=A#1 # x\nwifi_password=a#b"c=d$(e)`f`\\g\n'; wifi 0 'A#1 # x' 'a#b"c=d$(e)`f`\g' "signs"
conf 'wifi_name=" HOME "\nwifi_password=""quoted""\n';         wifi 0 " HOME " '"quoted"' "one pair of quotes"
conf 'wifi_name=Caf\xc3\xa9\nwifi_password=longenough\n';      wifi 0 $'Caf\xc3\xa9' longenough "accent in the name"
conf 'wifi_password=longenough\n';                             wifi 2 "" "" "no name";      says "wifi_name is missing"
conf 'wifi_name=HOME\n';                                       wifi 2 "" "" "no password";  says "wifi_password is missing for HOME"
conf 'wifi_name=HOME\nwifi_password=sevenxx\n';                wifi 2 "" "" "7 characters"; says "has 7 characters"
if grep -q sevenxx "$work/err"; then fail "the refusal shows the password"; fi
conf 'wifi_name=HOME\nwifi_password=long\xc3\xa9nough\n';      wifi 2 "" "" "accent in the password"
conf "wifi_name=HOME\nwifi_password=$(printf 'x%.0s' {1..63})\n"; wifi 0 HOME "$(printf 'x%.0s' {1..63})" "63 characters"
conf "wifi_name=HOME\nwifi_password=$(printf 'x%.0s' {1..64})\n"; wifi 2 "" "" "64 characters"
conf "wifi_name=$(printf 'n%.0s' {1..32})\nwifi_password=longenough\n"; wifi 0 "$(printf 'n%.0s' {1..32})" longenough "name of 32 bytes"
conf "wifi_name=$(printf 'n%.0s' {1..33})\nwifi_password=longenough\n"; wifi 2 "" "" "name of 33 bytes"; says "33 bytes"

# The file for wpa_supplicant: the name in hex, the password as it is, for nobody else.
conf 'wifi_name=A "b" #\nwifi_password=a#b"c$(d)`e`\n'
cv_wifi
cv_write_wifi_conf "$work/new/dir/wifi.conf"
[ "$(stat -c %a "$work/new/dir/wifi.conf")" = 600 ] || fail "wifi.conf has mode $(stat -c %a "$work/new/dir/wifi.conf")"
[ "$(grep -c '^  ssid=41202262222023$' "$work/new/dir/wifi.conf")" = 2 ] || fail "ssid: $(grep ssid= "$work/new/dir/wifi.conf")"
[ "$(grep -Fxc '  psk="a#b"c$(d)`e`"' "$work/new/dir/wifi.conf")" = 2 ] || fail "psk: $(grep psk= "$work/new/dir/wifi.conf")"
[ "$(cv_wifi_name_shown)" = 'A \"b\" #' ] || fail "as wpa_cli shows it: $(cv_wifi_name_shown)"
CV_WIFI_NAME=$'Caf\xc3\xa9\\'
[ "$(cv_wifi_name_shown)" = 'Caf\xc3\xa9\\' ] || fail "as wpa_cli shows it: $(cv_wifi_name_shown)"

# site.nix of the installed system: Wi-Fi on, no name and no password in it; the static
# address goes to the Wi-Fi card, without a Wi-Fi to the first interface.
site() { mkdir -p "$work/flake/hosts/luna"; cv_write_site_nix luna "$work/flake" 2> "$work/err"; }
has() { grep -Fq -- "$1" "$work/flake/hosts/luna/site.nix" || fail "$2: no '$1' in $(cat "$work/flake/hosts/luna/site.nix")"; }
has_not() { if grep -Fq -- "$1" "$work/flake/hosts/luna/site.nix"; then fail "$2: '$1' in site.nix"; fi; }
mkdir -p "$SYS_NET_DIR"/{lo,enp0s1/device,wlp2s0/device,wlp2s0/phy80211}
conf 'wifi_name=HOMENET\nwifi_password=longenough\n'; site
has "phylactery.wifi.enable = true;" "Wi-Fi"; has_not HOMENET "Wi-Fi"; has_not longenough "Wi-Fi"; has_not useDHCP "Wi-Fi without ip="
conf 'wifi_name=HOMENET\nwifi_password=longenough\nip=10.0.0.5/24\n'; site
has 'interfaces."wlp2s0"' "Wi-Fi and ip="
conf 'wifi_name=HOMENET\nwifi_password=longenough\nip=10.0.0.5/24\ninterface=enp0s1\n'; site
has 'interfaces."enp0s1"' "Wi-Fi, ip= and interface="
conf 'ip=10.0.0.5/24\n'; site
has 'interfaces."enp0s1"' "ip= alone"; has_not wifi "ip= alone"
[ "$(cv_wifi_iface)" = wlp2s0 ] || fail "Wi-Fi card: $(cv_wifi_iface)"

echo "config-volume: all as expected"
