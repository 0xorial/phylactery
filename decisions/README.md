# Decisions

One file per decision, named by date and subject: the date, Timur's words, what
was chosen, what was rejected, the ticket. A superseded decision says
"superseded by <file>" and moves to the list at the end.

## Status page and UI

- [2026-11-03 status document, JSON Schema as the source](2026-11-03-status-document-json-schema.md) — one state document every surface renders; fixtures and a state gallery; #11
- [2026-11-03 the stick is the operator console](2026-11-03-stick-operator-console.md) — boot states, operations on the console only, Verify backups by checksum, Svelte page + Python console; #11

## Install

- [2026-12-25 an install goes beside partitions that hold data](2026-12-25-install-beside-data.md) — the installer makes the partitions in the free space, disko never gets the disk; only partitions with phylactery's UUID mark are replaced; #29
- [2026-12-25 Wi-Fi from the config volume, the password not in the nix store](2026-12-25-wifi-from-the-config-volume.md) — two keys in `phylactery.conf` for the installer and the installed system, a file for root on the machine; #31

## Disk unlock

- [2026-12-22 the first-boot key is not the recovery passphrase](2026-12-22-first-boot-key-apart-from-recovery-passphrase.md) — two secrets, the first-boot key's slot removed on boot 2, `secured` needs exactly recovery + TPM; #13
- [2026-12-22 the initrd checks every volume against a signed list on the ESP](2026-12-22-volume-list-signed-on-the-esp.md) — fixed order, TPM slots under PCR 7+12+13+15, power off on a foreign volume, one pass per boot, `-firstboot` entry for a dead disk, TPM off in the firmware setup for a dead TPM; #12
- [2026-12-22 the Secure Boot keys are replaced by a tool](2026-12-22-secure-boot-keys-replaced.md) — `phylactery-sb-rekey`, from the running system, the firmware screen when that is refused; images with both signatures in between, older generations deleted, lab and production never share keys; #17

## Superseded

(none)
