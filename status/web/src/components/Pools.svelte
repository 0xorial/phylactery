<script lang="ts">
  import type { Doc } from '../lib/view';
  import { fmtTs, gb, plural } from '../lib/format';
  import { text } from '../lib/texts';
  import Next from './Next.svelte';
  import NotRead from './NotRead.svelte';
  import StateLine from './StateLine.svelte';

  let { pools }: { pools: Doc['pools'] } = $props();

  function scrubText(sc: Doc['pools']['items'][number]['scrub']): string {
    const t = text('scrub_state', sc.state).text;
    if (sc.state === 'completed') return `${t} ${fmtTs(sc.completed_at)}, ${sc.errors ?? 0} ${plural(sc.errors ?? 0, 'error', 'errors')}`;
    if (sc.state === 'in_progress' && sc.progress_pct != null) return `${t}, ${sc.progress_pct} %`;
    return t;
  }
</script>

{#if !pools.read.ok}
  <NotRead title="Pools" error={pools.read.error} />
{:else if pools.items.length === 0}
  <section class="card none"><h2>Pools</h2><StateLine glyph="none" word="None" text="No pool is configured on this host." /></section>
{:else}
  {#each pools.items as pool (pool.name)}
    {@const t = text('pool_state', pool.state)}
    {@const disks = pool.vdevs.filter((v) => v.kind === 'disk')}
    {@const faulted = disks.filter((v) => v.state !== 'ONLINE')}
    <section class="card {t.glyph ?? 'none'}">
      <h2>Pool <code>{pool.name}</code> <span class="n">{gb(pool.used_b)} of {gb(pool.size_b)}</span></h2>
      <StateLine glyph={t.glyph ?? 'none'} word={t.text} text={scrubText(pool.scrub)} />
      {#if pool.state !== 'ONLINE'}
        <Next
          text={faulted.length
            ? `${faulted.map((v) => v.name).join(', ')} ${plural(faulted.length, 'is', 'are')} ${text('vdev_state', faulted[0]!.state).text}; the pool runs on ${disks.length - faulted.length} of ${disks.length} disks. One copy of the data until the disk is back.`
            : t.text}
          commands={t.next?.replaceAll('<pool>', pool.name) ?? null}
          note={faulted.length ? 'docs/add-mirror-disk.md: replace a disk' : null} />
      {/if}
      <table>
        <thead><tr><th>vdev</th><th>State</th><th class="num">Read err</th><th class="num">Write err</th><th class="num">Cksum err</th></tr></thead>
        <tbody>
          {#each pool.vdevs as v, i (i)}
            {@const vt = text('vdev_state', v.state)}
            <tr><td>{v.kind === 'disk' ? '  ' : ''}<code>{v.name}</code></td>
              <td><StateLine glyph={vt.glyph ?? 'none'} word={vt.text} text="" /></td>
              <td class="num">{v.read_err}</td><td class="num">{v.write_err}</td><td class="num">{v.cksum_err}</td></tr>
          {/each}
        </tbody>
      </table>
    </section>
  {/each}
{/if}
