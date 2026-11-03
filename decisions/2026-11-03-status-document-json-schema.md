# 2026-11-03: the status page renders one state document; JSON Schema is the source

Ticket: timur.seitosmanov/phylactery#11

## Timur's words

"what is missing for phylactery to try to pitch it to some foundations is the
UI. propose a way to build it. but not slop that will frustrate me but fast
iterative process that will improve over time."

On the schema: "json schema is better for this since we dont have TS
everywhere." Go: "Build".

## Chosen

- One state document, `/run/phylactery/status.json`, written by a probe on the
  box on a systemd timer. Every fact a UI shows is in it with its value, where
  it was read, and the error that prevented reading it. Every enum is defined
  once in `status.schema.json`.
- JSON Schema is the source of truth for the document. The probe (Python)
  validates its output against the file before the atomic rename and never
  publishes an invalid document; the TypeScript renderer gets its types
  generated from the file at build time; nothing generated is committed; the
  page validates the fetched document at runtime against the same file and
  refuses a `schema_version` it does not know.
- Every surface renders the document and nothing else: the web page, a
  `phylactery status` command, the e2e assertions, later the console banner.
- Fixtures under `test/fixtures/status/`, one document per state, captured by
  the e2e at each boot or hand-written from a journal, marked as such. The
  gallery build renders every fixture into one page, validates each against the
  schema, and fails when a schema enum value has no fixture or a fixture carries
  a value the schema lacks. The renderer's loop needs neither nix nor a VM.
- Order: the status page first, the installer prompts later; the mockup
  (`docs/mockups/status-page.html`) before any code, corrected by Timur, then a
  go.

## Rejected

- Zod as the source with the JSON Schema generated for the Python side: a
  generation step and a staleness check for a type system only one side has.
- Renderers with their own notion of state (today's console banner computes
  its five states from efivars and cryptsetup itself): a state the UI shows that
  is not in the document cannot be fixture-tested or reviewed in the gallery.

## Open (Timur's call, not yet taken)

- The installed box's page readable on the LAN without login, or over an SSH
  forward only.

## Superseded in part

The order (installed box's page first) and the renderer choices: see
`2026-11-03-stick-operator-console.md` (stick console first; Svelte page and
Python console renderer sharing one texts file keyed by enum value).
