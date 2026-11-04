<script lang="ts">
  // The page when there is no document to draw: each kind says what is known
  // and where the cause is, nothing more.
  import { dur } from '../lib/format';
  import { assertNever, PROBE_EVERY_S, type View } from '../lib/view';
  import StateLine from './StateLine.svelte';

  type Whole = Extract<View, { kind: 'http_error' | 'unreachable' | 'invalid' | 'version' }>;
  let { view }: { view: Whole } = $props();
</script>

<div class="whole">
  {#if view.kind === 'http_error'}
    <StateLine glyph="bad" word="No document" text={`No status document at ${view.url} (HTTP ${view.status}).`} />
    <p>The probe writes it on a timer after boot; if this persists for more than {dur(3 * PROBE_EVERY_S)}:</p>
    <pre>systemctl status phylactery-status.timer phylactery-status.service
journalctl -u phylactery-status</pre>
  {:else if view.kind === 'unreachable'}
    <StateLine glyph="bad" word="Unreachable" text={`${view.url} could not be fetched: ${view.message}.`} />
    <p>The web server on the machine is not answering, or the network path to it is gone.</p>
  {:else if view.kind === 'invalid'}
    <StateLine glyph="bad" word="Invalid" text="The document does not match the schema this page reads." />
    <ul class="units">{#each view.failures as f, i (i)}<li><code>{f.path}</code>: {f.message}</li>{/each}</ul>
    <p>Nothing on this page can be trusted until the probe writes a valid document; its journal names the failing check.</p>
    <pre>journalctl -u phylactery-status</pre>
    <a href="./status.json">raw document</a>
  {:else if view.kind === 'version'}
    <StateLine glyph="warn" word="Reload" text={`This page reads schema ${view.page}; the document is schema ${view.doc}.`} />
    <p>The machine was updated after this page was loaded. Reload the page.</p>
  {:else}
    {assertNever(view)}
  {/if}
</div>
