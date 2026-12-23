# The Secure Boot keys are replaced by a tool, with one step at the firmware screen

2026-12-22, ticket #17 (from the security review the user asked for on 2026-11-14; the user on
2026-12-22, on #27, #13, #12 and #17: "Fix all four"). Changed on 2026-12-23 after a review of the tool; what moved is marked with that date.

## The finding

The TPM slots are bound to the Secure Boot keys, not to an image. Every image ever signed still opened the
disks: those from before the volumes were checked, and lab images with an open shell in the initrd.

## Chosen

- `phylactery-sb-rekey` ([docs/sb-rekey.md](../docs/sb-rekey.md)), run on events: once on every install from before #12, and after an
  image was signed that must not stay valid. The TPM policy stays that of #12.
- Two runs. The first makes the keys and the images, the second binds the volumes and deletes the old keys.
  Between them the owner deletes the firmware's keys, and `secureboot-enroll`, the service of the
  install, enrolls the new ones.
- In between the images carry both signatures, the new one and the old one. The machine starts
  unattended until the owner is at the firmware screen, on whichever day that is.
  The new signature is the first one: a firmware that reads only one refuses the image before the step,
  and the step is the way on. The other way round it would refuse after it, with no way on but
  switching Secure Boot off.
- The generation that runs only, when it checks its volumes. The others leave the profile as
  well: lanzaboote signs every generation it finds there at each switch.
  2026-12-23: a switch that is refused stays in the profile as its current generation, since nixos-rebuild changes the profile before the
  check. So `--undo` goes by the system of this boot and takes the profile back to it; before, it signed the current generation, and refused.
- The old private keys are kept until the firmware holds the new ones only and every volume is bound. A firmware that
  still has the old key beside the new one is a failure, not an end.
  2026-12-23: bound means one TPM slot, the one of the next start. An old one beside it opens with the old certificates, which are public.
- 2026-12-23: a switch passes when its images will start, and that is read from the firmware: its db holds the certificate that the switch signs
  with, or it is in setup mode. Before, every switch waited for the end of the second run, which needs every disk of the
  configuration; taking a dead one out of the configuration is a switch. The same test refuses a switch on a root that was rolled back to before the re-key.
- 2026-12-23: the directory `/var/lib/sbctl/rekey` says that a re-key is under way, to the tool, the banner, `tpm-unlock-status` and the status document
  alike. While it is there, they name `phylactery-sb-rekey` and no other step.
- 2026-12-23: volumes outside `tpm-unlock.devices` that the TPM opens are named, not bound: what bound them, and to what, is not known here. One that nothing else
  opens stops the first run.
- The order is such that each interruption leaves a machine that starts. The two key sets
  change places in one rename.
- Lab and production machines do not share keys: `/etc/phylactery/lab`, checked before each switch. A lab system is one with the open shell, by
  `phylactery.lab` or by NixOS's own option, also in a specialisation (2026-12-23). The marker goes at the end of a re-key
  when no lab system is left in the profile or on the ESP: one that is has the new signature.

## Rejected

- Signing with the new key alone: the machine would not start between the first run and the firmware
  screen.
- A rotation signed with the old keys from the running system (`sbctl rotate-keys`): no firmware screen, and one start
  with the passphrase in place of two. Not taken here: the enrollment in setup mode exists and is
  tested, a second way into the firmware would be a second thing to test. It rests on the old
  private keys being there. Open to a later decision.
- Binding to PCR 11 so that each update shuts out the one before: see
  [the volume list](2026-12-22-volume-list-signed-on-the-esp.md).
- Entries in the firmware's `dbx` for each old image: needs a list of all that were ever signed.

## Consequences

- Two starts ask for the recovery passphrase: the one in setup mode, and the first with the new keys.
- No older generation to go back to until the next update.
- An old LUKS header has the old TPM slot: new backups, and the old ones destroyed (#6).
- An install from before this change has no marker and counts as production; a lab VM from before it refuses its next switch
  until it is installed again.
- The status document says when the keys were made and how many signed images are on the ESP. It does not know
  whether an image elsewhere is still valid.
