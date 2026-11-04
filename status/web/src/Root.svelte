<script lang="ts">
  // The browser's root: fetches ./status.json on a timer and hands the view to
  // the pure App (which the gallery renders server-side with fixed props).
  import { onMount } from 'svelte';
  import App from './App.svelte';
  import { fetchView, type View } from './lib/view';

  const DOCUMENT_URL = './status.json';
  const REFRESH_MS = 30_000;

  let view = $state<View>({ kind: 'loading' });
  let now = $state(new Date());

  async function refresh(): Promise<void> {
    view = await fetchView(DOCUMENT_URL);
    now = new Date();
  }

  onMount(() => {
    refresh();
    const a = setInterval(refresh, REFRESH_MS);
    const b = setInterval(() => { now = new Date(); }, 10_000);
    return () => { clearInterval(a); clearInterval(b); };
  });
</script>

<App {view} {now} />
