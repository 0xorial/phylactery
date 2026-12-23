# Replacing the Secure Boot keys

An image (a boot entry: one signed file with the command line and the hashes of its kernel and initrd) starts on this
machine for as long as the firmware holds the key it was signed with, however old it is and
wherever it was kept. The TPM gives the disk keys by the Secure Boot keys, not by the image.
Deleting an image from the ESP does not end that: a copy can be put back. New Secure Boot keys do.

`phylactery-sb-rekey` replaces them. Somebody has to be at the machine for it, with the recovery passphrase.

**When:**

- once on every install made before the volumes were checked (#12), after the steps in
  [key-slots.md](key-slots.md#an-install-made-before-the-volumes-were-checked): the images signed
  before do not check the volumes;
- after an image was signed that must not start here any more: one with an open shell, a lab
  configuration, one with a hole that an update closed;
- after somebody else could read `/var/lib/sbctl/keys`.

## The procedure

As root. Two starts wait for the recovery passphrase; the comments say which.

```bash
systemctl status tpm-unlock-status     # `secured`; if not, first docs/key-slots.md, "States"
phylactery-sb-rekey                    # shows what it deletes; type yes; asks for the recovery passphrase
systemctl reboot --firmware-setup
```

In the firmware setup, under Secure Boot, delete the keys. The entry is called "Reset to Setup
Mode", "Clear Secure Boot keys", "Delete all Secure Boot variables" or "Delete PK". Not "Restore
factory keys". Leave Secure Boot itself on. Save and exit. Microsoft's keys go in again with the new ones when
the configuration has them (`secure-boot.enrollMicrosoftKeys`).

```bash
                                       # this start asks; secureboot-enroll puts the new keys into the firmware
systemctl reboot
                                       # this start asks too: the first one with the new keys
phylactery-sb-rekey                    # tpm-enroll --force (asks for the passphrase), deletes the old private keys
systemctl reboot                       # unattended
systemctl status tpm-unlock-status     # `secured`
```

A firmware may say "Security Violation" in place of the start after the first run: it looks at the first
of the two signatures only. Go into its setup and delete the keys as above. Where it offers no way to delete
them: switch Secure Boot off, start with the recovery passphrase, `phylactery-sb-rekey --undo`, switch it on again.

`phylactery-sb-rekey` run at any time in between says what is next and changes nothing until it can.

The first run deletes the other generations of the system, on the ESP and in the profile: there is
no older entry in the boot menu until the next update. A generation that stayed in the profile
would be signed with the new key by the next `nixos-rebuild`.

## After it

The volumes have new TPM slots. A backup of an old LUKS header still has the old one, and that opens
again when the old certificates, which are not secret, are put back into the firmware (derived, not
tried). So the replacement is complete only when the old headers are gone (#6). For every volume of `tpm-unlock.devices`:

```bash
cryptsetup luksHeaderBackup <device> --header-backup-file <file>
```

Keep them on another machine and destroy the old ones, also where a snapshot or a copy on the other host
still holds them.

## Interrupted

No state needs more than the recovery passphrase and the firmware setup.

| It ended | The machine | Go on with |
|---|---|---|
| before `yes`, or refused | as before | `phylactery-sb-rekey` |
| in the first run | starts unattended, as before; the older generations may be gone | `phylactery-sb-rekey` |
| after the first run, before the firmware setup | starts unattended; `nixos-rebuild switch` and `boot` refuse | the firmware setup, or back: `phylactery-sb-rekey --undo` |
| a switch was refused | as before; the refused system is the profile's current generation and not on the ESP | the same: `--undo` takes the profile back; before a first run the tool names the `nix-env` command that does |
| the firmware is in setup mode, the new keys did not go in | asks at every start; Secure Boot is off | `journalctl -b -u secureboot-enroll`, `systemctl restart secureboot-enroll`, reboot |
| the new keys are in, the second run is still to come | asks at every start | `phylactery-sb-rekey` |
| in the second run | asks, or starts unattended when `tpm-enroll` was through | `phylactery-sb-rekey` |

`--undo` signs the generation that runs with the old keys alone, makes it the profile's current one again
and deletes the new keys. It works while the firmware's db holds the old keys, with Secure Boot on or off: for
a firmware that offers no way to delete them. When it is off, switch it on afterwards.

`THE OLD KEYS ARE NOT GONE`: the firmware holds old and new keys. The old images still start.
Nothing was bound and the old private keys are kept: delete the keys in the firmware setup again.

## Lab and production

A lab configuration (`phylactery.lab`, the `<host>-<system>-lab` ones) has an open root shell in the initrd. Signed with
the keys of a production machine, it opens that machine's disks. `/etc/phylactery/lab` marks a machine
whose keys sign lab images; `PHYLACTERY_LAB=1 installer` writes it. Checked before a switch signs or activates anything:

| | without the marker | with the marker |
|---|---|---|
| production configuration | passes | refused |
| lab configuration | refused | passes |

A refused configuration stays in the system profile. A lab one there is refused at the next switch as
well, with the command that deletes it.

From lab to production, with new keys as the last step:

```bash
NIXOS_NO_CHECK=1 nixos-rebuild boot --flake <the production configuration>
systemctl reboot
phylactery-sb-rekey                    # the procedure above; its second run removes the marker
```

`NIXOS_NO_CHECK=1` leaves out NixOS's other checks before a switch too.
