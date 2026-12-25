<script lang="ts">
  import type { Doc } from '../lib/view';
  import { ago, fmtTs } from '../lib/format';
  import { ageHeadline, text, worst } from '../lib/texts';
  import Next from './Next.svelte';
  import NotRead from './NotRead.svelte';
  import StateLine from './StateLine.svelte';

  let { replication, now }: { replication: Doc['replication']; now: Date } = $props();

  const failed = $derived(replication.jobs.filter((j) => j.last_result === 'failed'));
  const never = $derived(replication.jobs.filter((j) => j.last_result === 'never'));
  const ages = $derived([...replication.jobs, ...replication.received].map((i) => i.age));
  const g = $derived(worst([
    ...replication.jobs.map((j) => text('run_result', j.last_result).glyph),
    ...ages.map((a) => text('age', a).glyph),
  ]));
  const headline = $derived(
    replication.role === 'sender'
      ? failed.length ? `Last run failed for ${failed.map((j) => j.dataset).join(', ')}.`
        : never.length ? 'No run yet.'
        : ageHeadline(ages, {
          within: null,
          over: 'A run is behind its interval.',
          ahead: 'The last run of a job is later than this machine’s clock.',
          never: 'No run yet.',
          not_read: 'The last run of a job was not read.',
        }) || 'Every job ran within its interval and succeeded.'
      : ageHeadline(ages, {
        within: null,
        over: 'A received dataset is behind; the sender’s page has the run result.',
        ahead: 'The latest snapshot of a received dataset is later than this machine’s clock.',
        never: 'A dataset has not been received yet; the sender’s page has the run result.',
        not_read: 'The snapshots of a received dataset were not read.',
      }) || 'Every received dataset has a snapshot within its interval.',
  );
  const sources = $derived(new Set(replication.jobs.map((j) => j.source).filter((s): s is NonNullable<typeof s> => s != null)));
</script>

{#if !replication.read.ok}
  <NotRead title="Replication" error={replication.read.error} />
{:else if replication.role === 'none'}
  <section class="card none"><h2>Replication</h2><StateLine glyph="none" word="None" text={text('replication_role', 'none').text} /></section>
{:else}
  <section class="card {g}">
    <h2>Replication <span class="n">{text('replication_role', replication.role).text}</span></h2>
    <StateLine glyph={g} text={headline} />
    {#if failed.length && failed[0]}
      <Next text="Tail of the failed run:" commands={failed[0].error_tail ?? '(no journal tail)'}
        note={`Full journal: journalctl -u syncoid-${failed[0].dataset.replace('/', '-')}. The target is not reachable from this page; check its own page.`} />
    {:else if never.length}
      <Next text="syncoid runs on its timer. Before the first run: this host’s syncoid key must be in the target’s keys/syncoid.pub (README, post-install 4)." />
    {/if}
    {#if ages.includes('ahead')}<Next text={text('age', 'ahead').next} />{/if}
    {#if replication.jobs.length}
      <table>
        <thead><tr><th>Dataset</th><th>Expected</th><th>Last run</th><th>Result</th><th>Age</th></tr></thead>
        <tbody>
          {#each replication.jobs as j (j.dataset + j.target)}
            {@const rt = text('run_result', j.last_result)}
            {@const at = text('age', j.age)}
            <tr><td><code>{j.dataset}</code><div class="sub">to <code>{j.target}</code></div></td><td>{j.expected_every}</td>
              <td>{fmtTs(j.last_run_at)} <span class="sub">{ago(j.last_run_at, now)}</span></td>
              <td><StateLine glyph={rt.glyph ?? 'none'} word={rt.text} text="" /></td>
              <td><StateLine glyph={at.glyph ?? 'none'} word={at.text} text="" /></td></tr>
          {/each}
        </tbody>
      </table>
      {#each [...sources] as s (s)}<div class="sub">Run results {text('result_source', s).text}.</div>{/each}
    {/if}
    {#if replication.received.length}
      <table>
        <thead><tr><th>Dataset</th><th>Expected</th><th>Latest received</th><th>Age</th><th class="num">Kept</th></tr></thead>
        <tbody>
          {#each replication.received as r (r.dataset)}
            {@const at = text('age', r.age)}
            <tr><td><code>{r.dataset}</code><div class="sub">from {r.from}</div></td><td>{r.expected_every}</td>
              <td>{fmtTs(r.latest_at)} <span class="sub">{ago(r.latest_at, now)}</span></td>
              <td><StateLine glyph={at.glyph ?? 'none'} word={at.text} text="" /></td><td class="num">{r.count}</td></tr>
          {/each}
        </tbody>
      </table>
    {/if}
  </section>
{/if}
