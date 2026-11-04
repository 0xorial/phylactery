// Uncaught errors and unhandled rejections are shown on the page itself (a
// banner the operator sees) and posted to a collector when the page names one
// (<meta name="phylactery-collector" content="https://.../collect">, the Faro
// route of the site that serves the page; the stick names none). The reporter
// must not fail on the browsers that fail, so it is plain DOM and fetch.
export function installErrorReporting(): void {
  const collector = document.querySelector<HTMLMetaElement>('meta[name="phylactery-collector"]')?.content ?? null;
  const show = (title: string, detail: string) => {
    let box = document.getElementById('page-error');
    if (!box) {
      box = document.createElement('div');
      box.id = 'page-error';
      box.className = 'banner bad page-error';
      box.setAttribute('role', 'alert');
      document.body.prepend(box);
    }
    box.textContent = `${title}: ${detail}`;
    console.error(title, detail);
    if (collector) {
      const payload = { meta: { app: { name: 'phylactery' } }, exceptions: [{ type: title, value: detail, timestamp: new Date().toISOString() }] };
      fetch(collector, { method: 'POST', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify(payload), keepalive: true })
        .catch((e) => console.error('error report not delivered to', collector, e));
    }
  };
  window.addEventListener('error', (ev) => show('Page error', `${ev.message} (${ev.filename}:${ev.lineno})${ev.error?.stack ? '\n' + ev.error.stack : ''}`));
  window.addEventListener('unhandledrejection', (ev) => {
    const r = ev.reason;
    show('Unhandled rejection', r instanceof Error ? `${r.message}${r.stack ? '\n' + r.stack : ''}` : String(r));
  });
}
