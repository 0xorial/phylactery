#!/usr/bin/env bash
# Config volume: per-site settings on removable media, so changing who can log
# in or how the box is addressed does not mean rebuilding the ISO.
#
# Any filesystem (a FAT32 stick or partition is the intended shape) carrying,
# at its root:
#   admin.pub        SSH public key(s); replaces keys/admin.pub at install time
#   phylactery.conf  key=value settings, see cv_key_pattern for the whitelist:
#                      ip=192.168.1.10/24        static address (omit -> DHCP)
#                      gateway=192.168.1.1
#                      dns=192.168.1.1 1.1.1.1
#                      interface=enp3s0          optional; default: first NIC
#                      enroll_microsoft_keys=yes secure-boot.enrollMicrosoftKeys
#                      wifi_name=My network      Wi-Fi (WPA2 or WPA3) for the installer and the
#                      wifi_password=secret#1    installed system. The value is the rest of the
#                        line: a `#` or a space in it belongs to it. In plain text on this
#                        volume; on the installed system in /etc/phylactery/wifi.conf
#                        (modules/wifi.nix), not in the nix store.
#                      cache=192.168.1.50:15959  local nix cache for the INSTALL
#                        (scripts/serve-cache.sh on the Mac); host:port, no scheme.
#                        Install-time only - the installed system never sees it.
# A volume labelled PHYLACTERY is tried first; otherwise the first filesystem
# holding either file wins.
#
# Two consumers:
#   * installer.sh sources this and applies the overrides to its working copy
#     of the flake before evaluating (admin.pub, hosts/<host>/site.nix), and writes the
#     Wi-Fi settings to the installed system.
#   * the ISO's phylactery-config-network unit (config-network.nix) runs
#     `config-volume installer-network` at boot, so a headless
#     install is reachable on a static address where there is no DHCP, or over Wi-Fi.
#
# Everything read here is untrusted data from removable media. Nothing is
# sourced or eval'd; every value is matched against a whitelist regex.

CV_MNT="${CV_MNT:-/run/phylactery-config}"
CV_LABEL="${CV_LABEL:-PHYLACTERY}"
CV_WIFI_CONF=etc/phylactery/wifi.conf   # below / here, below /mnt on the installed system; modules/wifi.nix
SYS_NET_DIR="${SYS_NET_DIR:-/sys/class/net}"   # overridable for test/config-volume-test.sh

cv_key_pattern() {
  case "$1" in
    ip)        echo '^[0-9]{1,3}(\.[0-9]{1,3}){3}/[0-9]{1,2}$' ;;
    gateway)   echo '^[0-9]{1,3}(\.[0-9]{1,3}){3}$' ;;
    dns)       echo '^[0-9]{1,3}(\.[0-9]{1,3}){3}( +[0-9]{1,3}(\.[0-9]{1,3}){3})*$' ;;
    interface) echo '^[A-Za-z0-9._-]{1,15}$' ;;
    enroll_microsoft_keys) echo '^(yes|no|true|false)$' ;;
    cache)     echo '^[A-Za-z0-9.-]+:[0-9]{1,5}$' ;;
    *) return 1 ;;
  esac
}

# Mount the config volume read-only at $CV_MNT. Prints the device on success;
# returns 1 quietly when there is none (the common case).
cv_mount() {
  if mountpoint -q "$CV_MNT" 2>/dev/null; then
    findmnt -no SOURCE "$CV_MNT"
    return 0
  fi
  mkdir -p "$CV_MNT"
  local dev candidates opts
  local rc=0
  candidates="$(blkid -L "$CV_LABEL")" || rc=$?
  # blkid -L exits 2, silently, when no device carries the label (the common case).
  if [ "$rc" != 0 ] && [ "$rc" != 2 ]; then
    echo "config volume: blkid -L $CV_LABEL failed with exit $rc" >&2
  fi
  # The ISO's own iso9660 root is not in this list, so the live medium is never
  # a candidate; its vfat ESP is, gets checked, and is released again.
  candidates="$candidates $(lsblk -rno PATH,FSTYPE 2>/dev/null | awk '$2 ~ /^(vfat|exfat|ext[234])$/ {print $1}')"
  for dev in $candidates; do
    [ -b "$dev" ] || continue
    # It may be a partition of somebody else that an install leaves alone (#29), and a read-only
    # mount writes to it: ext3 and ext4 replay their journal, unless told not to (mount(8), ro).
    case "$(blkid -o value -s TYPE "$dev")" in
      ext3|ext4) opts=ro,noload ;;
      *) opts=ro ;;
    esac
    mount -o "$opts" "$dev" "$CV_MNT" 2>/dev/null || continue
    if [ -f "$CV_MNT/phylactery.conf" ] || [ -f "$CV_MNT/admin.pub" ]; then
      echo "$dev"
      return 0
    fi
    umount "$CV_MNT" || echo "config volume: umount $CV_MNT ($dev) failed; later candidates mount over it" >&2
  done
  return 1
}

# cv_get KEY: print the validated value of KEY from phylactery.conf. Returns 1
# when the key is absent, unknown, or fails validation (reported on stderr).
cv_get() {
  local key="$1" f="$CV_MNT/phylactery.conf" pat line k v
  [ -f "$f" ] || return 1
  pat="$(cv_key_pattern "$key")" || return 1
  while IFS= read -r line || [ -n "$line" ]; do
    line="${line%%#*}"
    line="${line#"${line%%[![:space:]]*}"}"
    line="${line%"${line##*[![:space:]]}"}"
    [ -z "$line" ] && continue
    case "$line" in *=*) ;; *) continue ;; esac
    k="${line%%=*}"; v="${line#*=}"
    k="${k%"${k##*[![:space:]]}"}"
    v="${v#"${v%%[![:space:]]*}"}"
    v="${v%\"}"; v="${v#\"}"
    [ "$k" = "$key" ] || continue
    if printf '%s' "$v" | grep -Eq "$pat"; then
      printf '%s\n' "$v"
      return 0
    fi
    echo "config volume: ignoring invalid $key=$v" >&2
    return 1
  done < "$f"
  return 1
}

# cv_text KEY: the value of a key that may hold any character, `#` included: only a line
# that begins with `#` is a comment. One pair of quotes around it is taken off, so a value
# can begin or end with a space. Returns 1 when the key is not there.
cv_text() {
  local key="$1" f="$CV_MNT/phylactery.conf" line k v
  [ -f "$f" ] || return 1
  while IFS= read -r line || [ -n "$line" ]; do
    line="${line#"${line%%[![:space:]]*}"}"
    line="${line%"${line##*[![:space:]]}"}"
    case "$line" in '#'*) continue ;; *=*) ;; *) continue ;; esac
    k="${line%%=*}"; v="${line#*=}"
    k="${k%"${k##*[![:space:]]}"}"
    v="${v#"${v%%[![:space:]]*}"}"
    [ "$k" = "$key" ] || continue
    case "$v" in '"'*'"') v="${v#\"}"; v="${v%\"}" ;; esac
    printf '%s\n' "$v"
    return 0
  done < "$f"
  return 1
}

# cv_wifi: the Wi-Fi of the volume, into CV_WIFI_NAME and CV_WIFI_PASSWORD.
# Returns 0 = both there, 1 = the volume names no Wi-Fi, 2 = these settings cannot work
# (said on stderr, without the password).
cv_wifi() {
  local name password bytes
  CV_WIFI_NAME="" CV_WIFI_PASSWORD=""
  name="$(cv_text wifi_name)" || name=""
  password="$(cv_text wifi_password)" || password=""
  [ -n "$name$password" ] || return 1
  if [ -z "$name" ]; then
    echo "config volume: wifi_password is there, wifi_name is missing" >&2
    return 2
  fi
  bytes="$(printf '%s' "$name" | wc -c)"
  if [ "$bytes" -gt 32 ]; then
    echo "config volume: wifi_name has $((bytes)) bytes, a Wi-Fi name has at most 32" >&2
    return 2
  fi
  if [ -z "$password" ]; then
    echo "config volume: wifi_password is missing for $name; a Wi-Fi without a password is not supported" >&2
    return 2
  fi
  if ! printf '%s' "$password" | LC_ALL=C grep -Eqx '[ -~]{8,63}'; then
    echo "config volume: wifi_password has ${#password} characters; 8 to 63 are possible, letters without accents, digits and signs" >&2
    return 2
  fi
  CV_WIFI_NAME="$name" CV_WIFI_PASSWORD="$password"
}

# cv_write_wifi_conf FILE: the network of cv_wifi for wpa_supplicant (modules/wifi.nix).
# The name in hex, so nothing in it needs quoting. A password ends at the last quote of its
# line, whatever is in between. Twice, as nixpkgs' fallbackToWPA2 does it: a card that fails
# at WPA3 with a router that offers both gets WPA2.
cv_write_wifi_conf() {
  local hex
  hex="$(printf '%s' "$CV_WIFI_NAME" | od -An -v -tx1 | tr -d ' \n')" || return
  install -d -m755 "$(dirname "$1")" || return
  ( umask 077
    cat > "$1" <<EOF
# Written by the phylactery installer from wifi_name and wifi_password of the config volume.
network={
  ssid=$hex
  scan_ssid=1
  key_mgmt=SAE FT-SAE WPA-PSK WPA-PSK-SHA256 FT-PSK
  psk="$CV_WIFI_PASSWORD"
  priority=1
}
network={
  ssid=$hex
  scan_ssid=1
  key_mgmt=WPA-PSK WPA-PSK-SHA256 FT-PSK
  psk="$CV_WIFI_PASSWORD"
  priority=0
}
EOF
  )
}

# The first Wi-Fi card that Linux has a driver for.
cv_wifi_iface() {
  local l
  for l in "$SYS_NET_DIR"/*; do
    [ -e "$l/phy80211" ] || continue
    echo "${l##*/}"
    return 0
  done
  return 1
}

# The names that wpa_cli's scan has, one per line, and the one of cv_wifi as wpa_cli prints it.
cv_wifi_names_seen() { wpa_cli -i "$1" scan_results | awk -F'\t' 'NR > 1 && $5 != "" { print $5 }' | sort -u; }
cv_wifi_name_shown() {
  local b out=""
  for b in $(printf '%s' "$CV_WIFI_NAME" | od -An -v -tx1); do
    case "$b" in
      22) out+='\"' ;;
      5c) out+='\\' ;;
      [2-6]?|7[0-9a-e]) out+="$(printf "\\x$b")" ;;
      *) out+="\\x$b" ;;
    esac
  done
  printf '%s\n' "$out"
}

# cv_wifi_report: one line on the Wi-Fi of cv_wifi, for an installer without a network.
cv_wifi_report() {
  local iface status state log seen
  iface="$(cv_wifi_iface)" || { echo "Wi-Fi: Linux finds no Wi-Fi card in this machine."; return 0; }
  status="$(wpa_cli -i "$iface" status)" || {
    echo "Wi-Fi: wpa_supplicant does not answer for $iface; its log: journalctl -u wpa_supplicant"; return 0; }
  state="$(sed -n 's/^wpa_state=//p' <<<"$status")"
  log="$(journalctl -o cat --no-pager "_SYSTEMD_INVOCATION_ID=$(systemctl show -P InvocationID wpa_supplicant.service)")" || log=""
  if [ "$state" = COMPLETED ]; then
    echo "Wi-Fi: connected to $CV_WIFI_NAME, without an address from its router so far."
  # WPA2 names the wrong key; at WPA3 (auth_type=3) the router rejects the proof of the
  # password (status 15), and wpa_supplicant calls it a failed connection.
  elif grep -Eq 'reason=WRONG_KEY|AUTH-REJECT .*auth_type=3 .*status_code=15' <<<"$log"; then
    echo "Wi-Fi: $CV_WIFI_NAME refuses the password (wifi_password in phylactery.conf)."
  elif seen="$(cv_wifi_names_seen "$iface")" && ! grep -Fxq -- "$(cv_wifi_name_shown)" <<<"$seen"; then
    echo "Wi-Fi: no network named $CV_WIFI_NAME in range (wifi_name in phylactery.conf; capitals count)."
    if [ -z "$seen" ]; then
      echo "  The card sees no network at all."
    else
      echo "  In range ($(head -n 8 <<<"$seen" | wc -l) of $(wc -l <<<"$seen") shown):"
      head -n 8 <<<"$seen" | sed 's/^/    /'
    fi
  else
    echo "Wi-Fi: not connected to $CV_WIFI_NAME (wpa_supplicant says ${state:-nothing}); its log: journalctl -u wpa_supplicant"
  fi
}

# Every non-blank, non-comment line must be an OpenSSH public key, and there
# must be at least one. A bad key here would install a box nobody can enter.
cv_validate_pubkey() {
  local f="$1" n=0 line
  [ -f "$f" ] || return 1
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in ''|'#'*) continue ;; esac
    printf '%s' "$line" | grep -Eq \
      '^(ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp(256|384|521)|sk-ssh-ed25519@openssh\.com|sk-ecdsa-sha2-nistp256@openssh\.com) AAAA[0-9A-Za-z+/]+=*( [^[:cntrl:]]*)?$' \
      || return 1
    n=$((n + 1))
  done < "$f"
  [ "$n" -ge 1 ]
}

# First physical, non-loopback interface. Predictable names are stable across
# the ISO and the installed system on the same hardware, so the name that
# carried the install is the right default for site.nix.
cv_default_iface() {
  local l
  for l in "$SYS_NET_DIR"/*; do
    l="${l##*/}"
    case "$l" in lo|docker*|veth*|virbr*|br-*) continue ;; esac
    [ -e "$SYS_NET_DIR/$l/device" ] || continue
    echo "$l"
    return 0
  done
  return 1
}

# The interface that a static address goes to: the one the volume names, else the Wi-Fi card
# when the volume names a Wi-Fi, else the first one. A Wi-Fi card is there some seconds after
# the start, when its firmware is loaded: up to 15 s.
cv_site_iface() {
  local i rc=0
  cv_get interface && return 0
  cv_wifi || rc=$?
  [ "$rc" = 0 ] || { cv_default_iface; return; }
  for i in {1..15}; do
    cv_wifi_iface && return 0
    sleep 1
  done
  echo "config volume: no Wi-Fi card found in ${i} s" >&2
  return 1
}

# Join the Wi-Fi of the volume, when it names one. DHCP on it is dhcpcd's, as on a cable.
cv_start_wifi() {
  local rc=0
  cv_wifi || rc=$?
  case "$rc" in
    0) ;;
    1) echo "config volume: no wifi_name="; return 0 ;;
    *) return "$rc" ;;
  esac
  cv_write_wifi_conf "/$CV_WIFI_CONF" || return
  echo "config volume: joining the Wi-Fi $CV_WIFI_NAME"
  systemctl restart --no-block wpa_supplicant.service
}

# Bring up the ISO's own network from the volume. Without `ip=`
# DHCP stays in charge; with it, the address is applied on top
# (`replace`, so a DHCP lease on the same link does not conflict).
# Wi-Fi settings that cannot work do not stop the rest; the unit then fails at the end.
cv_installer_network() {
  local rc=0
  cv_start_wifi || rc=$?
  cv_static_address || rc=$?
  return "$rc"
}

cv_static_address() {
  local ip gw dns iface d
  ip="$(cv_get ip)" || { echo "config volume: no ip=, leaving DHCP in charge"; return 0; }
  iface="$(cv_site_iface)" || {
    echo "config volume: ip=$ip given but no network interface found" >&2
    return 1
  }
  echo "config volume: static $ip on $iface"
  ip link set "$iface" up
  ip addr replace "$ip" dev "$iface"
  if gw="$(cv_get gateway)"; then
    ip route replace default via "$gw" dev "$iface"
  fi
  if dns="$(cv_get dns)"; then
    { for d in $dns; do echo "nameserver $d"; done; } > /etc/resolv.conf \
      || echo "config volume: could not write /etc/resolv.conf" >&2
  fi
}

# Write hosts/<host>/site.nix into the flake working copy from phylactery.conf.
# In git that file is `{ }`; the installer replaces it, and the generated copy
# is saved on the installed system (see installer.sh) since, like disks.json,
# a rebuild from a fresh clone needs it back.
cv_write_site_nix() {
  local host="$1" flake_dir="$2"
  local out="$flake_dir/hosts/$host/site.nix"
  local ip gw dns iface ms addr prefix wifi=0
  {
    echo "# Generated at install time from the config volume (phylactery.conf)."
    echo "# Not in git: keep a copy next to disks.json for later rebuilds."
    echo "{ ... }:"
    echo "{"
    cv_wifi || wifi=$?   # 2 has stopped the installer before
    [ "$wifi" = 0 ] && echo "  phylactery.wifi.enable = true;   # the network: /$CV_WIFI_CONF"
    if ip="$(cv_get ip)"; then
      if iface="$(cv_site_iface)"; then
        addr="${ip%/*}"; prefix="${ip#*/}"
        echo "  networking.useDHCP = false;"
        echo "  networking.interfaces.\"$iface\".ipv4.addresses = [ { address = \"$addr\"; prefixLength = $prefix; } ];"
        if gw="$(cv_get gateway)"; then
          echo "  networking.defaultGateway = { address = \"$gw\"; interface = \"$iface\"; };"
        fi
        if dns="$(cv_get dns)"; then
          # shellcheck disable=SC2086
          echo "  networking.nameservers = [ $(printf '"%s" ' $dns)];"
        fi
      else
        echo "config volume: ip= given but no interface found; installed system keeps DHCP" >&2
      fi
    fi
    if ms="$(cv_get enroll_microsoft_keys)"; then
      case "$ms" in yes|true) echo "  secure-boot.enrollMicrosoftKeys = true;" ;; esac
    fi
    echo "}"
  } > "$out"
}

# Entry point for the ISO boot unit. Skipped when sourced (installer.sh).
if [ "${BASH_SOURCE[0]}" = "${0}" ]; then
  set -euo pipefail
  case "${1:-}" in
    installer-network)
      # The stick is usually the boot medium, so it is there already; allow a
      # couple of seconds for a separate one udev is still enumerating.
      for _ in 1 2 3; do
        if dev="$(cv_mount)"; then
          echo "config volume: $dev"
          cv_installer_network
          exit $?
        fi
        sleep 1
      done
      echo "config volume: none found, leaving DHCP in charge"
      ;;
    *)
      echo "usage: config-volume installer-network" >&2
      exit 2
      ;;
  esac
fi
