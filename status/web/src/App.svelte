<script lang="ts">
  import Document from './components/Document.svelte';
  import WholePage from './components/WholePage.svelte';
  import { assertNever, type View } from './lib/view';

  let { view, now }: { view: View; now: Date } = $props();
</script>

{#if view.kind === 'loading'}
  <div class="whole"><p class="muted">Loading the status document…</p></div>
{:else if view.kind === 'document'}
  <Document doc={view.doc} {now} />
{:else if view.kind === 'http_error' || view.kind === 'unreachable' || view.kind === 'invalid' || view.kind === 'version'}
  <WholePage {view} />
{:else}
  {assertNever(view)}
{/if}
