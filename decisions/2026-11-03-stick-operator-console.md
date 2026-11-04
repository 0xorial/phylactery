# 2026-11-03: the stick is the operator console; operations run there

Ticket: timur.seitosmanov/phylactery#11

## Timur's words

"So the idea is that booting the phylactery USB shows the status ui ? And from
it we can do various operations ? Like verify backups verify recovery code etc"
Then: "Install the system. Which then takes to a separate installer ui". On the
renderers: "Svelte+python". On verifying backups: "Yeah checksums".

## Chosen

- The stick boots into the operator console on every console (the screen and
  the serial lines; the e2e drives it over serial and reaches the installer
  through its Install entry). It scans the disks for
  Phylactery volumes and shows one of five volume states: none found; found,
  locked (host guessed from the partition labels); passphrase refused; opened
  read-only; a volume opened but its pool did not import. Each state has its
  operations menu, chosen by number.
- Operations run on the console only: the stick is root, and the page over
  the stick's IP is read-only, so nobody on the LAN can reach "Install". The
  operations: Unlock with the recovery passphrase (opens every volume
  read-only; this is the recovery-passphrase check), Install the system (opens
  the separate installer UI; a disk that carries an install is wiped only after
  its name is typed), Verify backups, Back up LUKS headers, Restore a LUKS
  header, Replace a disk, Shell, Reboot.
- Verify backups: restore the latest snapshot of a dataset into a RAM-backed
  pool, read every file back, compare each file's checksum with the same file in
  the source snapshot mounted read-only; report files, bytes, equal, differ,
  seconds, and the differing paths. A snapshot larger than the RAM pool is
  reported as not compared.
- With the volumes opened, the probe reads the installed system's state from
  its disks (LUKS tokens, pools, snapshots, and the installed journal for unit
  and replication results), so the page on the stick shows the same sections as
  the installed box's page.
- Two renderers of the one document and one texts file keyed by enum value:
  Python for the console (text) and Svelte+Vite for the page (static, served by
  nginx on the stick and on the installed box).
- Order: the stick console first (the pitch demo), the installed box's page
  second, the installer UI's own mockup third. The installer keeps the prompts
  of bootstrap/installer.sh until then.

## Rejected

- Operations over the web page: actions on a root machine reachable on the LAN
  need authentication the stick has no place for.
- Python-only renderers (static HTML from the probe's package): Timur chose
  Svelte for the page.
- Verify backups as a listing only: proves nothing about the restore path.

## Supersedes in part

`2026-11-03-status-document-json-schema.md`: its order (installed box's page
first) and two of its open items (renderer stack, texts file) are decided here.
Still open there: whether the installed box's page is readable on the LAN
without login or over an SSH forward only.
