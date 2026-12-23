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

As root. One start waits at the console for the recovery passphrase, so somebody has to be there by then: also when
the commands are typed from elsewhere, and when a power cut makes that start.

```bash
systemctl status tpm-unlock-status     # `secured`; if not, first docs/key-slots.md, "States"
phylactery-sb-rekey                    # shows what it deletes; type yes; asks for the recovery passphrase
systemctl reboot                       # this start asks for the recovery passphrase
phylactery-sb-rekey                    # tpm-enroll --force (asks for the passphrase), deletes the old private keys
systemctl reboot                       # unattended
systemctl status tpm-unlock-status     # `secured`
```

The first run makes the keys, signs the generation that runs with the new and the old one, and replaces the keys in the firmware: it deletes the
platform key by a write that is signed with it, which puts the firmware into setup mode, and `secureboot-enroll` writes the new ones, with
Microsoft's when the configuration has them (`secure-boot.enrollMicrosoftKeys`). From then on there is no way back to the old keys.
The second run is refused in the same boot: the TPM would bind the volumes to the keys that this boot started with.

`phylactery-sb-rekey` run at any time goes on where it stands, or says what is next.

### When the firmware refuses

The first run then ends with `the firmware keeps its platform key`, its answer, and the step below. Until somebody takes that step the machine starts
unattended as before; a firmware that looks at the first of the two signatures only does not start it (the end of this section). Run again, the tool
tries it from the running system once more. The way through the firmware setup has two starts that ask:

```bash
systemctl reboot --firmware-setup
```

In the firmware setup, under Secure Boot, delete the keys. The entry is called "Reset to Setup
Mode", "Clear Secure Boot keys", "Delete all Secure Boot variables" or "Delete PK". Not "Restore
factory keys". If there is a "Factory Key Provision" or "Provision Factory Default Keys", disable it
first: at the next start it would put in the maker's keys, and the machine would not start.
Secure Boot itself has to be on. Save and exit.

```bash
                                       # this start asks; secureboot-enroll puts the new keys into the firmware
systemctl reboot
                                       # this start asks too: the first one with the new keys
phylactery-sb-rekey                    # the second run, as above
systemctl reboot                       # unattended
```

A firmware that refused may say "Security Violation" in place of the next start: it looks at the first
of the two signatures only. Go into its setup and delete the keys as above. Where it offers no way to delete
them: switch Secure Boot off, start with the recovery passphrase, `phylactery-sb-rekey --undo`, switch it on again.

**Volumes that are not in `tpm-unlock.devices`** and that the TPM opens, by a line in `/etc/crypttab` say, lose their TPM
slot with the old keys, and `tpm-enroll` does not bind them. The first run looks for them. One that only
the TPM opens would be lost: it refuses and names the command that adds a passphrase. The others are named before
the question, and with the command that binds them (`systemd-cryptenroll`) at the end of the second run. A disk that is not
attached is not seen.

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

A snapshot or a backup of the root from before the re-key has the old keys. After a rollback or a restore the
next section applies.

## The keys on the disk are not the firmware's

The root was rolled back, or `/var/lib/sbctl` restored, to before the re-key: the old set is on the
disk again, the firmware holds the new one. The machine starts as before, since its images have the new
signature. A switch would sign all of them with the old key, and none would start: `nixos-rebuild switch` and
`boot` refuse, and `phylactery-sb-rekey` does too. Either put `/var/lib/sbctl` back from a snapshot or a backup
made after the re-key, or put the set of the disk into the firmware again:

```bash
systemctl reboot --firmware-setup      # delete the keys, as in "When the firmware refuses"
                                       # this start asks; secureboot-enroll puts the set of the disk into the firmware
nixos-rebuild boot --flake <the configuration>    # before the next reboot: signs the images with this set
systemctl reboot                       # asks
tpm-enroll --force                     # asks
systemctl reboot                       # unattended
phylactery-sb-rekey                    # the whole procedure once more
```

The last line belongs to it: with the old set back in the firmware every image that the re-key had shut out starts here again.

## Interrupted

No state needs more than the recovery passphrase and the firmware setup.

| It ended | The machine | Go on with |
|---|---|---|
| before `yes`, or refused | as before | `phylactery-sb-rekey` |
| in the first run, the firmware not written to yet | starts unattended, as before; the older generations may be gone. "Security Violation" on a firmware that looks at the first signature only: the last row | `phylactery-sb-rekey` |
| the firmware refused the new keys | starts unattended, but for the same exception; `nixos-rebuild switch` and `boot` refuse | the firmware setup, or `phylactery-sb-rekey` again, or back: `phylactery-sb-rekey --undo` |
| a switch was refused | as before; the refused system is the profile's current generation and not on the ESP | the same: `--undo` takes the profile back; before a first run the tool names the `nix-env` command that does |
| the machine does not start after the firmware setup, or after a power cut while the first run wrote to the firmware ("Security Violation") | the firmware holds the maker's keys, put in by "Factory Key Provision" or by "Restore factory keys" | in the firmware setup: disable "Factory Key Provision", delete the keys again |
| the platform key is deleted, the new keys are not in | asks at every start; Secure Boot is off | `phylactery-sb-rekey`, which tries it again and shows the cause, or says that this firmware takes keys at a start only; each start tries it too, unless "Factory Key Provision" is on: then the row above |
| the new keys are in, the second run is still to come | asks at every start; `nixos-rebuild` works | `phylactery-sb-rekey`; it says when a reboot has to come first |
| the same, and a disk is dead | asks at every start | replace the disk, or take it out of the configuration and switch ([add-mirror-disk.md](add-mirror-disk.md)); then `phylactery-sb-rekey` |
| in the second run | asks, or starts unattended when `tpm-enroll` was through | `phylactery-sb-rekey` |
| in the first run, and the firmware, which looks at the first signature of an image only, says "Security Violation" | the firmware holds the old keys still, and the images have the new signature first | switch Secure Boot off, start with the recovery passphrase, `phylactery-sb-rekey --undo`, switch it on again |

`--undo` signs the generation that runs with the old keys alone, makes it the profile's current one again
and deletes the new keys. It works while the firmware's db holds the old keys, with Secure Boot on or off: after the firmware
refused the new ones, or when the platform key is deleted and none of the new keys is in. When Secure Boot is off, switch it on
afterwards; when the platform key is deleted, the tool says how the old keys go in again. Interrupted: run it again.

`THE OLD KEYS ARE NOT GONE`: the firmware holds old and new keys. The old images still start.
Nothing was bound and the old private keys are kept: delete the keys in the firmware setup.

## Lab and production

A lab configuration has an open root shell in the initrd: `phylactery.lab` (the `<host>-<system>-lab` ones), or
`boot.initrd.systemd.emergencyAccess = true`, also in a specialisation. Signed with
the keys of a production machine, it opens that machine's disks. `/etc/phylactery/lab` marks a machine
whose keys sign lab images; `PHYLACTERY_LAB=1 installer` writes it. Checked before a switch signs or activates anything:

| | without the marker | with the marker |
|---|---|---|
| production configuration | passes | refused |
| lab configuration | refused | passes |

A refused configuration stays in the system profile. A lab one there is refused at the next switch as
well, with the command that deletes it.

From lab to production, with new keys as the last step. On the machine itself: `nixos-rebuild --target-host` and
`scripts/deploy.sh` do not pass `NIXOS_NO_CHECK` on, and the switch is refused again.

```bash
NIXOS_NO_CHECK=1 nixos-rebuild boot --flake <the production configuration>
systemctl reboot
phylactery-sb-rekey                    # the procedure above; its second run removes the marker
```

`NIXOS_NO_CHECK=1` leaves out NixOS's other checks before a switch too, and with them the one that keeps an image off the
ESP that would not start: not while a re-key is under way.

The marker stays when the second run finds a lab generation in the profile or a lab image on the ESP: that one has the
new signature. The run names them. With a production generation running, `phylactery-sb-rekey` from the start shuts them out.
