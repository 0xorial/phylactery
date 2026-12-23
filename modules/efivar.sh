# Shell functions shared by the console banner, tpm-unlock-status and their test.
# efivar NAME: prints the value byte; "absent" when the variable is not there (BIOS
# boot, or efivarfs not mounted); "not_read" when it is there and gave no value. The
# cause of the last two goes to stderr. EFIVARS_DIR: another directory, for the tests.
efivar() {
  local f="${EFIVARS_DIR:-/sys/firmware/efi/efivars}/$1-8be4df61-93ca-11d2-aa0d-00e098032b8c" v
  if [ ! -e "$f" ]; then
    echo "efivar $f: not there" >&2
    printf absent
  elif v=$(od -An -tu1 -j4 -N1 "$f") && [ -n "${v//[[:space:]]/}" ]; then
    printf '%s' "${v//[[:space:]]/}"
  else
    echo "efivar $f: read failed" >&2
    printf not_read
  fi
}
# setup_mode: prints 1 when the firmware takes new keys, now or from the next start on: it has no platform key. 0: it
# has one. Else the name of the variable that gave no value; the cause goes to stderr. SetupMode alone does not tell: a
# firmware may change it at the next start only (setup_mode in sb-rekey.py). SecureBoot goes on reading 1 until then.
setup_mode() {
  local f="${EFIVARS_DIR:-/sys/firmware/efi/efivars}/PK-8be4df61-93ca-11d2-aa0d-00e098032b8c" v bytes
  case "$(efivar SetupMode)" in 0|1) ;; *) printf SetupMode; return ;; esac
  if [ ! -e "$f" ]; then
    printf 1
  elif v=$(od -An -tu1 -N5 "$f"); then
    read -ra bytes <<<"$v"   # 4 bytes of attributes come first
    if [ "${#bytes[@]}" -gt 4 ]; then printf 0; else printf 1; fi
  else
    echo "efivar $f: read failed" >&2
    printf PK
  fi
}
