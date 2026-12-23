# The Secure Boot keys are replaced by a tool, from the running system

2026-12-22, ticket #17 (from the security review the user asked for on 2026-11-14; the user on
2026-12-22, on #27, #13, #12 and #17: "Fix all four"). Changed on 2026-12-23 after a review of the tool; what moved is marked with that date.
Changed once more on 2026-12-23: the keys in the firmware are replaced from the running system, and the firmware screen is the way when that is
refused. The user on the step at that screen: "oh yes write code to make it easier".

## The finding

The TPM slots are bound to the Secure Boot keys, not to an image. Every image ever signed still opened the
disks: those from before the volumes were checked, and lab images with an open shell in the initrd.

## Chosen

- `phylactery-sb-rekey` ([docs/sb-rekey.md](../docs/sb-rekey.md)), run on events: once on every install from before #12, and after an
  image was signed that must not stay valid. The TPM policy stays that of #12.
- Two runs with a reboot between them. The first makes the keys and the images and replaces the keys in the firmware, the second binds the
  volumes and deletes the old keys.
- 2026-12-23: the first run deletes the platform key with a write signed by the old one (`sbctl reset`), which puts the firmware into setup mode at
  once, and restarts `secureboot-enroll`, the service of the install, which writes db, KEK and PK whole. So there is one way in which keys go
  into the firmware, and what the tool adds is the deletion. Before, the owner did that at the firmware screen in every case.
- 2026-12-23: a firmware that refuses that write is as before, and the tool ends with the step at its screen. What was built for that way stays: after the
  deletion, by whichever hand, a start in setup mode enrolls the keys by itself. That is also what a power cut in the middle leads to.
- 2026-12-23: the second run is refused in the boot that wrote to the firmware, by the boot id that the first run notes before it. PCR 7 is measured when the
  machine starts: bound in that boot, the slots would fit, the old keys be deleted, and the next start ask.
- 2026-12-23: the plan before the question says that the next start waits at the console for the passphrase. Whoever types the command from elsewhere learns it there.
- Until the firmware has the new keys the images carry both signatures, the new one and the old one. The machine starts
  unattended until then, also when the firmware refused and the owner is at its screen on another day.
  The new signature is the first one: a firmware that reads only one refuses the image before the keys are replaced,
  and the step at its screen is the way on. The other way round it would refuse after it, with no way on but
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

- Signing with the new key alone: the machine would not start when the firmware refuses the keys, or when the power goes before they are in.
- `sbctl rotate-keys`: it makes keys of its own, does not sign lanzaboote's images, and a second run after a cut can leave the old
  certificate in the firmware (read in sbctl 0.18). Until 2026-12-23 this entry rejected every rotation from the running system, as a second way into the
  firmware that would have to be tested. The user asked for it on that day; it is taken in the form above, which uses the existing enrollment.
- An option that chooses the firmware screen: the tool tries, and the firmware's answer chooses.
- Binding to PCR 11 so that each update shuts out the one before: see
  [the volume list](2026-12-22-volume-list-signed-on-the-esp.md).
- Entries in the firmware's `dbx` for each old image: needs a list of all that were ever signed.

## Consequences

- One start asks for the recovery passphrase, the first with the new keys. Through the firmware screen two do: the one in setup mode as well.
- No older generation to go back to until the next update.
- An old LUKS header has the old TPM slot: new backups, and the old ones destroyed (#6).
- An install from before this change has no marker and counts as production; a lab VM from before it refuses its next switch
  until it is installed again.
- The status document says when the keys were made and how many signed images are on the ESP. It does not know
  whether an image elsewhere is still valid.
