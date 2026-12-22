# The initrd checks every volume against a signed list on the ESP

2026-12-22, ticket #12 (finding 1 of the security review the user asked for on
2026-11-14; the user on this finding: "oh fuck what is the fix for that ?"). The user on
2026-12-22, on #27, #13, #12 and #17: "Fix all four".

## The finding

PCR 7 says which boot chain runs, not whose disk it reads. The signed system started
with a volume of somebody else's in the place of a real one (its header is not
authenticated), and the TPM gave the keys of the others to what ran then.

## Chosen

- A fixed order of the unlocks (`tpm-unlock.order`), root volumes first. PCR 15 is
  extended after each with its volume key (systemd's `tpm2-measure-pcr=yes`) and with
  what the kernel maps (`phylactery-volume-check`).
- Each TPM slot is bound to PCR 7, to PCR 12 and 13 being zero, and to the value of
  PCR 15 at its place in the order.
- The values stand in a list on the ESP, signed with the Secure Boot `db` key. The initrd
  checks the signature against the firmware's `db`, then each volume after its unlock and
  before the next unlock and any mount. On a mismatch: the cause on the console, power off
  after a minute.
- A boot that is not checked (no list, a refused one, a disk that is not there, the
  firstboot profile) extends PCR 15 first: no slot opens from the TPM in it, it needs the
  recovery passphrase, and it compares nothing.
- Such a boot goes on only when PCR 15 was read back with the extended value; else it
  stops, in every profile. The one exception is a machine whose firmware lists no TPM.
  Only the SHA-256 bank is extended, by name: asked for all active banks, systemd extends
  none when the firmware runs one that it does not know.
- **The way in with a dead TPM is no longer the `-firstboot` entry.** The first version let
  that entry go on when the TPM did not take the extension, so that a dead TPM does not
  lock out the recovery passphrase. A TPM can refuse the extension and still hand out
  keys, and whoever holds the machine can bring that about: with volumes of their own
  behind that entry they got the key of the real root volume. Now the owner switches the TPM off in
  the firmware setup, and every entry asks for the passphrase, or takes the installer stick.
- One pass through the initrd: a boot reaches the root, or the machine powers off.
  Emergency and rescue mode in the initrd print what failed and power off. systemd's own
  prompt, with a locked root account, starts the initrd again on Enter: the checks of the first
  pass counted for the second, and a foreign root ran beside the real data volumes. Each
  check is also bound to its volume (`PartOf=`), so a volume that closes takes the later ones
  along. Only the lab build has a shell; a shell behind a password is refused at
  evaluation, since leaving its prompt starts the initrd again too.
- The passphrase prompt has no time limit: the link in `/dev/disk/by-vdev/` that the root is
  mounted from gets `JobTimeoutSec=infinity`, as systemd gives `/dev/mapper/`. With the
  limit of 90 seconds the prompt went away while the owner fetched the passphrase, and with a
  dead disk the moment it appeared.
- A missing disk is looked for before the first unlock. At its turn, with the volumes
  before it already opened from the TPM, a foreign one after it would be mounted beside
  them. The price: a machine with a dead disk does not start unattended.
- One unit per volume and not one for all: each stops the next unlock through systemd's
  dependencies, and the journal and the console name the volume.
- What else the signed system would take from whoever holds the machine is shut:
  - the root is mounted from `/dev/disk/by-vdev/`, a link that only an opened LUKS volume
    gets, and neither the initrd nor the running system activates an LVM volume by itself:
    one named `mapper/sys-crypt`, on a disk plugged in after the check, took the link
    `/dev/mapper/sys-crypt`;
  - ZFS imports pools from the opened volumes only (`boot.zfs.devNodes`);
  - `systemd.gpt_auto=no`: systemd swapped to a partition of type swap and mounted one of
    type home that somebody added to the root's disk;
  - `systemd.import_credentials=no`: systemd takes units from credentials on the ESP and
    in the board's SMBIOS strings. The first are in PCR 12, the second in none of the PCRs
    of the policy;
  - a boot with PCR 12 or 13 not zero stops before a passphrase prompt;
  - `sysctl.kernel.sysrq=0`: a keyboard could kill processes of the initrd.

## Rejected

- The length of the mapping in what is measured, against a stick that carries only the real
  header: a partition of the same size gives the same length.
- Another try from emergency mode for the owner, with everything closed first: one more state
  that the checks have to hold in, and a reset does the same.
- The ticket's 1a, the values in the signed initrd: the same trust anchor, the `db` key,
  but it costs a rebuild on the machine during the enrollment and after every disk change,
  and an older generation carries the older values.
- The expected end value on the encrypted root, compared before the data pools are
  mounted: with a mirrored root, the real first half opened by the TPM and made unreadable
  and a foreign second half in the clear, the root comes from the foreign half together
  with its own "expected value".
- systemd's measurement alone: a header whose data cipher is rewritten to `cipher_null`
  keeps its real key slots, opens, and measures like the real volume. And systemd skips
  the measurement, with a debug message only, when the boot stub did not say that it
  measures; `tpm-enroll` wants one boot that measured, and the initrd names that cause.
- PCR 7 and 15 without 12 and 13: lanzaboote's stub loads credentials from the ESP
  unsigned, and systemd takes units from them. They are in PCR 12. PCR 13 (system
  extensions) is a precaution: nothing in the present initrd reads them.
- Binding to PCR 11 (the signed image): its literal values change with every image. A
  signed policy or systemd-pcrlock would follow the updates; lanzaboote at the pinned
  revision supports neither, and pcrlock's policy on the ESP is a credential, which
  makes PCR 12 not zero. It would also shut out the images of #17.
- The ticket's option 3, a TPM PIN: the boot would not be unattended.

## Consequences

- An install from before needs one boot of the updated system, then `tpm-enroll` by hand
  with the recovery passphrase (docs/key-slots.md). Until then it boots unattended as
  before, without the check, and reports that.
- No TPM slot opens in the running system any more.
- A changed order, name or set of volumes: the next boot asks for the passphrase, unless
  `tpm-enroll` ran before it. A new Secure Boot key: the first boot with it always asks;
  `tpm-enroll` binds to the PCR 7 of the running boot, so it runs in that one.
- After `tpm-enroll` the generations from before this change ask for the passphrase at the
  second volume.
- A TPM that the firmware lists and Linux cannot use in the initrd (no driver, no SHA-256
  PCRs) stops every entry, on a new install too: switch it off in the firmware setup.
- A root that does not mount powers the machine off after a minute; what is left is an
  older entry of the boot menu or the installer stick.

## Not covered

- A passphrase typed into a boot that is not checked: with a foreign root in it, whoever
  put it there has the passphrase. The console and docs/key-slots.md say when to type it.
- A system signed before this change checks nothing and starts from any volume as long as
  its signature is good (#17).
- A TPM that the firmware hides and leaves usable: it holds no measurement of the boot then,
  and any system started on that machine can make them up. That is so without this one's
  initrd; derived, not tried.
- PCR 12 being zero rests on systemd-boot measuring the command line it passes: it ignores
  a failed measurement, and the stub does not measure it itself (read in the source).
- An older copy of the real volumes (they carry the same keys), and changed blocks inside a
  real volume (dm-crypt does not authenticate; ZFS checksums inside it do not stop somebody
  without the key from garbling, only show it).
