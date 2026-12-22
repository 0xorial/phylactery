# The first-boot key is not the recovery passphrase

2026-12-22, ticket #13 (finding 2 of the security review the user asked for on
2026-11-14). The user on 2026-12-22, on #27, #13, #12 and #17: "Fix all four".

## Chosen

- The installer makes two secrets: a binary 32-byte first-boot key, the only one that
  goes to the ESP, and the recovery passphrase, generated and printed once.
- `tpm-auto-enroll` removes the first-boot key's slot from every volume, after every
  volume is seen to hold a TPM slot and one that the key does not open, and after the boot default is
  switched to the TPM-only profile. Wiping the file is the last step and not what
  protects the volumes.
- `secured` means exactly two slots on every volume. A third slot and a missing recovery
  slot are states of their own, on the banner, in `tpm-unlock-status` and in the document.
- An install from before #13 has a recovery passphrase that lay on the ESP, and its slots
  look like any other's. So the installer leaves a record on the encrypted root
  (`/etc/phylactery/recovery-passphrase-never-on-esp`), the replacement of the passphrase
  writes the same one, and without it nothing says `secured`. A key file of 32 characters
  0-9a-f is such a passphrase: `tpm-auto-enroll` removes nothing while it opens a volume.
- Slots are told apart by elimination (the systemd-tpm2 token names the TPM's, the rest
  is recovery), with no marker of our own in the header.

## Rejected

- One secret, wiped more thoroughly (overwrite and trim): for two boots the file on the
  ESP would still be the permanent passphrase.
- Removing the slot before switching the boot default: a power loss between the two
  leaves a boot that asks for the passphrase.
- Testing that the TPM slot unseals before removing the first-boot slot: under #12's
  policy on PCR 15 it cannot unseal once the system is up.

## Open

- The ticket's option, a passphrase typed by the operator instead of a generated one, is
  not decided; the generated one stays as it was.
