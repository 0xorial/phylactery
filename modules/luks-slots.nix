# Which key slots a LUKS2 volume holds, by role (ticket #13). The one shell
# implementation, used by tpm-auto-enroll, tpm-unlock-status and the console
# banner; status/phylactery_status/unlock.py classifies the same way.
# Usage: phylactery-luks-slots DEVICE
#   prints "<class> <TPM slots> <other slots>", e.g. "recovery_and_tpm 2 1";
#   slots are comma-separated numbers, "-" = none.
#   recovery_and_tpm  one slot of each kind, no more: the finished state
#   not_in_order      the same, but the TPM slot is not bound to PCR 15, the volumes
#                     opened before this one (#12): bound before that existed
#   extra_slot        more than one TPM slot or more than one other slot, or the one
#                     other slot belongs to a token (a FIDO2 or PKCS#11 key)
#   no_recovery       TPM slots only: a TPM or board failure loses the volume
#   no_tpm            no slot the TPM opens
# The header does not say what a slot's key is. A TPM slot is one that a
# systemd-tpm2 token points to; "the recovery slot" is the one that is left. While the
# first-boot key's file is on the ESP that slot can be this key's: only trying the file
# tells (tpm-auto-enroll does).
# A header that cannot be read is an error (cryptsetup's message and exit code).
# cryptsetup comes from the caller's PATH, so a test can put a stub there.
{ pkgs }:

pkgs.writeShellApplication {
  name = "phylactery-luks-slots";
  runtimeInputs = [ pkgs.jq ];
  text = ''
    if [ "$#" -ne 1 ]; then
      echo "usage: phylactery-luks-slots DEVICE" >&2
      exit 2
    fi
    # A token whose slot was killed stays in the header with an empty or stale
    # slot list; only slots that exist count.
    cryptsetup luksDump --dump-json-metadata "$1" | jq -er '
      def list: if length == 0 then "-" else sort_by(tonumber) | join(",") end;
      (.keyslots | keys) as $slots
      | ([(.tokens // {})[] | select(.type == "systemd-tpm2") | .keyslots[]] | unique) as $tokens
      | ($slots - ($slots - $tokens)) as $tpm
      | ($slots - $tpm) as $other
      | ([(.tokens // {})[] | select(.type != "systemd-tpm2" and .type != "systemd-recovery") | .keyslots[]] | unique) as $keyed
      | ([(.tokens // {})[] | select(.type == "systemd-tpm2" and (.keyslots | length) > 0)
          | (."tpm2-pcrs" // []) | index(15) != null] | all) as $placed
      | (if ($tpm | length) == 0 then "no_tpm"
         elif ($other | length) == 0 then "no_recovery"
         elif ($tpm | length) == 1 and ($other | length) == 1 and ($other - $keyed) == $other
           then (if $placed then "recovery_and_tpm" else "not_in_order" end)
         else "extra_slot" end) as $class
      | "\($class) \($tpm | list) \($other | list)"'
  '';
}
