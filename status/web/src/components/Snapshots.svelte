<script lang="ts">
  import type { Doc } from '../lib/view';
  import { ago, fmtTs } from '../lib/format';
  import { text, worst } from '../lib/texts';
  import Next from './Next.svelte';
  import NotRead from './NotRead.svelte';
  import StateLine from './StateLine.svelte';

  let { snapshots, now }: { snapshots: Doc['snapshots']; now: Date } = $props();
  const g = $derived(worst(snapshots.items.map((i) => text('age', i.age).glyph)));
</script>

{#if !snapshots.read.ok}
  <NotRead title="Snapshots" error={snapshots.read.error} />
{:else if snapshots.items.length === 0}
  <section class="card none"><h2>Snapshots</h2>
    <StateLine glyph="none" word="None" text="This host takes no snapshots of its own (prune-only); received history is under Replication." /></section>
{:else}
  <section class="card {g}">
    <h2>Snapshots <span class="n">sanoid</span></h2>
    <StateLine glyph={g} text={g === 'ok' ? 'Every dataset has a snapshot within its interval.' : 'A dataset is behind its interval or has none.'} />
    {#if g !== 'ok'}<Next text="sanoid runs from a timer; its journal:" commands="journalctl -u sanoid" />{/if}
    <table>
      <thead><tr><th>Dataset</th><th>Expected</th><th>Latest</th><th>Age</th><th class="num">Kept</th></tr></thead>
      <tbody>
        {#each snapshots.items as it (it.dataset)}
          {@const t = text('age', it.age)}
          <tr><td><code>{it.dataset}</code></td><td>{it.expected_every}</td>
            <td>{fmtTs(it.latest_at)} <span class="sub">{ago(it.latest_at, now)}</span></td>
            <td><StateLine glyph={t.glyph ?? 'none'} word={t.text} text="" /></td><td class="num">{it.count}</td></tr>
        {/each}
      </tbody>
    </table>
  </section>
{/if}
