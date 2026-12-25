// The state gallery: every fixture under test/fixtures/status/, light and dark,
// plus the page's own whole-page states, on one static HTML page. Fails when a
// fixture does not validate, when the page shows a state no fixture covers
// cannot be told here (that is tests/test_schema_and_texts.py), when a
// rendering is empty or contains an unrendered placeholder, when the stage's next
// step is left out, and when "Not read" stands on a page where all was read.
import { readdirSync, readFileSync, writeFileSync, mkdirSync } from 'node:fs';
import { resolve, dirname } from 'node:path';
import { fileURLToPath } from 'node:url';

const here = dirname(fileURLToPath(import.meta.url));
const web = resolve(here, '..');
const fixturesDir = resolve(web, '../../test/fixtures/status');
const { renderView, validate } = await import(resolve(web, 'dist-ssr/gallery-entry.js'));

const css = readdirSync(resolve(web, 'dist/assets')).filter((f) => f.endsWith('.css'))
  .map((f) => readFileSync(resolve(web, 'dist/assets', f), 'utf8')).join('\n');

const esc = (s) => String(s).replace(/[&<>"]/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;' })[c]);
const texts = JSON.parse(readFileSync(resolve(web, '../texts.json'), 'utf8'));
const entries = [];
const problems = [];

for (const file of readdirSync(fixturesDir).filter((f) => f.endsWith('.json')).sort()) {
  const fx = JSON.parse(readFileSync(resolve(fixturesDir, file), 'utf8'));
  const r = validate(fx.document);
  if (!r.ok) {
    problems.push(`${file}: does not validate: ${JSON.stringify(r.view)}`);
    continue;
  }
  const now = new Date(fx.fixture.now);
  const html = renderView({ kind: 'document', doc: r.doc, fetchedAt: now }, now);
  // Before a disk is opened the stick's page has no card for the disk unlock.
  const { stage } = fx.document.unlock;
  const shown = stage && html.includes('>Disk unlock<');
  const next = shown && texts.enums.stage[stage].next;
  if (next && !html.includes(next.replace(/&/g, '&amp;').replace(/</g, '&lt;'))) problems.push(`${file}: the next step of ${stage} is not on the page: ${next}`);
  const { secure_boot, secure_boot_keys: keys } = fx.document.unlock;
  const keysNext = shown && secure_boot === 'enforcing' && texts.enums.secure_boot_keys[keys.state].next;
  if (keysNext && !html.includes(keysNext)) problems.push(`${file}: the next step of ${keys.state} is not on the page: ${keysNext}`);
  const unread = Object.values(fx.document).some((s) => s?.read?.ok === false) || stage === 'not_read';
  if (!unread && /class="word[^"]*">Not read</.test(html)) problems.push(`${file}: the page says "Not read", and every section was read`);
  entries.push({ id: fx.fixture.id, title: fx.fixture.title, note: `${fx.fixture.origin}: ${fx.fixture.source_note}; now = ${fx.fixture.now}`,
    html });
}

// Whole-page states and the stale banner, which no fixture document can carry.
const secured = JSON.parse(readFileSync(resolve(fixturesDir, 'installed-secured.json'), 'utf8'));
const late = new Date(new Date(secured.fixture.now).getTime() + 26 * 60 * 1000);
entries.push({ id: 'page-stale', title: 'page: document older than three probe intervals', note: 'installed-secured drawn 26 min later',
  html: renderView({ kind: 'document', doc: secured.document, fetchedAt: late }, late) });
for (const [id, title, view] of [
  ['page-no-document', 'page: no document', { kind: 'http_error', url: './status.json', status: 404 }],
  ['page-unreachable', 'page: server unreachable', { kind: 'unreachable', url: './status.json', message: 'Failed to fetch' }],
  ['page-invalid', 'page: document does not match the schema', { kind: 'invalid', failures: [{ path: '/pools/items/0/state', message: 'must be equal to one of the allowed values' }] }],
  ['page-version', 'page: document is a newer schema', { kind: 'version', page: 1, doc: 2 }],
]) {
  entries.push({ id, title, note: 'synthetic view', html: renderView(view, new Date()) });
}

for (const e of entries) {
  if (!e.html.trim()) problems.push(`${e.id}: empty rendering`);
  if (/\[object Object\]|undefined|NaN/.test(e.html)) problems.push(`${e.id}: rendering contains an unrendered value`);
  if (/-[\d.]+ (s|min|h|d) ago/.test(e.html)) problems.push(`${e.id}: rendering contains a negative age`);
}
if (problems.length) {
  console.error('gallery: ' + problems.length + ' problem(s):\n  ' + problems.join('\n  '));
  process.exit(1);
}

const nav = entries.map((e) => `<a href="#${esc(e.id)}">${esc(e.title)}</a>`).join('');
const body = entries.map((e) => `
<div class="fixture" id="${esc(e.id)}">
  <h2>${esc(e.title)} <span class="src">&middot; ${esc(e.note)}</span></h2>
  <div class="pair">
    <div class="theme-light frame">${e.html}</div>
    <div class="theme-dark frame">${e.html}</div>
  </div>
</div>`).join('\n');

const page = `<!doctype html>
<html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">
<title>Phylactery status page, state gallery</title>
<style>${css}
body { background: #e9e9e4; color: #1b1b1b; }
.gallery-bar { position: sticky; top: 0; z-index: 2; background: #fff; border-bottom: 1px solid #ccc; padding: 8px 16px; display: flex; gap: 12px; flex-wrap: wrap; font-size: 13px; }
.fixture { max-width: 1900px; margin: 28px auto; padding: 0 16px; }
.fixture > h2 { font-size: 14px; font-weight: 600; color: #555; margin: 0 0 8px; } .fixture .src { font-weight: 400; }
.pair { display: grid; grid-template-columns: 1fr 1fr; gap: 14px; } @media (max-width: 1200px) { .pair { grid-template-columns: 1fr; } }
.frame { border: 1px solid #bbb; border-radius: 10px; overflow: hidden; background: var(--bg); color: var(--fg); }
</style></head><body>
<div class="gallery-bar"><b>${entries.length} states</b>${nav}</div>
${body}
</body></html>`;

mkdirSync(resolve(web, 'dist'), { recursive: true });
writeFileSync(resolve(web, 'dist/gallery.html'), page);
console.log(`gallery: ${entries.length} states -> dist/gallery.html`);
