<script lang="ts">
  import type { Doc } from '../lib/view';
  import { plural } from '../lib/format';
  import Next from './Next.svelte';
  import NotRead from './NotRead.svelte';
  import StateLine from './StateLine.svelte';

  let { system }: { system: Doc['system'] } = $props();
  const failed = $derived(system.failed_units ?? []);
</script>

{#if !system.read.ok}
  <NotRead title="System" error={system.read.error} />
{:else}
  <section class="card {failed.length ? 'bad' : 'ok'}">
    <h2>System</h2>
    <StateLine glyph={failed.length ? 'bad' : 'ok'} text={failed.length ? `${failed.length} failed ${plural(failed.length, 'unit', 'units')}.` : 'No failed units.'} />
    {#if failed.length}
      <ul class="units">{#each failed as u (u)}<li><code>{u}</code></li>{/each}</ul>
      <Next commands={'systemctl --failed\njournalctl -b -u <unit>'} />
    {/if}
    {#if system.root_used_pct != null}
      <table><thead><tr><th>Root filesystem</th><th>ESP</th></tr></thead>
        <tbody><tr><td>{system.root_used_pct} % used</td><td>{system.boot_used_pct ?? '—'} % used</td></tr></tbody></table>
    {/if}
  </section>
{/if}
