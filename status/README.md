# status/ — the state document and the UIs that render it

Ticket timur.seitosmanov/phylactery#11; decisions in `decisions/2026-11-03-*.md`.

One document, written by a probe, is everything a Phylactery UI shows. Every
enum is defined once in `schema/status.schema.json`; `texts.json` carries one
text per enum value; the two renderers (Python console, Svelte page) read both.
A state that is not in the document is not shown anywhere. A document that does
not validate is never published; a valid "probe failed" document carrying the
failing paths is published instead, and the failure is logged.

| Path | What |
| ---- | ---- |
| `schema/status.schema.json` | The document. JSON Schema 2020-12, the source of truth. |
| `texts.json` | One text per enum value, the console menus per volume state. Both renderers read it. |
| `phylactery_status/` | Python: `run.py` (bounded commands), `config.py` (`/etc/phylactery/probe.json`), `unlock.py`, `zfs.py`, `systemd.py`, `system.py` (fact readers), `probe.py` (assembly), `document.py` (validate, publish), `console.py` (text renderer), `stick.py` (the stick's operator loop), `verify.py` (Verify backups), `cli.py`. |
| `web/` | Svelte + Vite page (read-only) and the state gallery. Types come from the schema at build (`npm run types`), not committed. |
| `tests/` | pytest: schema/texts/fixture contract, readers on real command output (`tests/samples/`, captured on terra), the console over every fixture. |
| `../test/fixtures/status/` | One document per state, `captured` or `synthetic`. Every schema enum value needs a fixture or a stated reason (`tests/test_schema_and_texts.py`, `NOT_IN_FIXTURES`). |
| `../modules/status.nix` | Installed host: writes `probe.json` from the host's options, runs the probe on a timer, installs `phylactery`. |
| `../bootstrap/iso.nix` | The stick: `phylactery --stick` as the login program of every console (tty1, ttyS0, ttyAMA0), nginx serving the page and `/status.json`. The e2e drives the console over serial by its menu texts. |

## Commands

```bash
# Python tests (also the flake check `status-tests`)
nix build .#checks.x86_64-linux.status-tests -L

# The probe and console package; render a fixture as the console would
nix build .#phylactery-status && ./result/bin/phylactery --fixture test/fixtures/status/stick-opened.json

# The page and the gallery (result/gallery.html shows every fixture, light and dark)
nix build .#status-page

# Iterate on the page without nix (node >= 22)
cd status/web && npm install && npm run build && open dist/gallery.html
```

On an installed host: `phylactery` prints the current document; `phylactery-status`
rewrites it (the timer does so every minute). On the stick: `phylactery --stick`.

## Adding a state

1. Add the enum value to `schema/status.schema.json` (`$defs/enum_<name>`).
2. Add its text to `texts.json`. Without it, `test_every_enum_has_texts_and_no_text_is_dead` fails and the page's TypeScript build fails (`src/lib/texts.ts`).
3. Add a fixture under `test/fixtures/status/` that carries the value, or a reason in `NOT_IN_FIXTURES`.
4. Make the probe emit it. Run the tests, build the gallery, review the new state there.

## Not yet done (slice one)

- Fixtures captured from the e2e at each boot (`scripts/installer_e2e.py`); every fixture is hand-written today.
- The installed box's page over nginx: waits on the LAN-access decision.
- The console banner in `modules/tpm-unlock.nix` still computes its own five states; it becomes a renderer of the document in a later slice.
- `npmDepsHash` in `web/package.nix` must be refreshed when `package-lock.json` changes.
