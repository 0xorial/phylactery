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
#                      cache=192.168.1.50:15959  local nix cache for the INSTALL
#                        (scripts/serve-cache.sh on the Mac); host:port, no scheme.
#                        Install-time only - the installed system never sees it.
# A volume labelled PHYLACTERY is tried first; otherwise the first filesystem
# holding either file wins.
#
# Two consumers:
#   * installer.sh sources this and applies the overrides to its working copy
#     of the flake before evaluating (admin.pub, hosts/<host>/site.nix).
#   * the ISO's phylactery-config-network unit runs
#     `config-volume installer-network` at boot, before sshd, so a headless
#     install is reachable on a static address where there is no DHCP.
#
# Everything read here is untrusted data from removable media. Nothing is
# sourced or eval'd; every value is matched against a whitelist regex.

CV_MNT="${CV_MNT:-/run/phylactery-config}"
CV_LABEL="${CV_LABEL:-PHYLACTERY}"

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
  for l in /sys/class/net/*; do
    l="${l##*/}"
    case "$l" in lo|docker*|veth*|virbr*|br-*) continue ;; esac
    [ -e "/sys/class/net/$l/device" ] || continue
    echo "$l"
    return 0
  done
  return 1
}

# Bring up the ISO's own network from the volume. Without `ip=` this is a
# no-op and DHCP stays in charge; with it, the address is applied on top
# (`replace`, so a DHCP lease on the same link does not conflict).
cv_installer_network() {
  local ip gw dns iface d
  ip="$(cv_get ip)" || { echo "config volume: no ip=, leaving DHCP in charge"; return 0; }
  iface="$(cv_get interface)" || iface="$(cv_default_iface)" || {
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
  local ip gw dns iface ms addr prefix
  {
    echo "# Generated at install time from the config volume (phylactery.conf)."
    echo "# Not in git: keep a copy next to disks.json for later rebuilds."
    echo "{ ... }:"
    echo "{"
    if ip="$(cv_get ip)"; then
      if iface="$(cv_get interface)" || iface="$(cv_default_iface)"; then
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
