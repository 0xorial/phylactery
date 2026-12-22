<script lang="ts">
  import { ageSeconds, ago, dur, fmtTs } from '../lib/format';
  import { text } from '../lib/texts';
  import { PROBE_EVERY_S, type Doc } from '../lib/view';
  import Pools from './Pools.svelte';
  import Replication from './Replication.svelte';
  import Snapshots from './Snapshots.svelte';
  import StateLine from './StateLine.svelte';
  import StickEnv from './StickEnv.svelte';
  import SystemSection from './SystemSection.svelte';
  import Unlock from './Unlock.svelte';
  import Verify from './Verify.svelte';

  let { doc, now }: { doc: Doc; now: Date } = $props();

  const isStick = $derived(doc.env.kind === 'stick');
  const stale = $derived(ageSeconds(doc.generated_at, now) > 3 * PROBE_EVERY_S);
  const g = $derived(doc.host.generation);
  const probe = $derived(text('probe_state', doc.probe.state));
  const locked = $derived(doc.env.kind === 'stick' && doc.env.volumes !== 'opened_readonly');
  const hostGuessText = $derived(doc.env.kind === 'stick' && doc.env.host_guess ? text('role', doc.env.host_guess).text : null);
</script>

<div class="page">
  <div class="head">
    <h1>{doc.host.name ?? 'No Phylactery install'}</h1>
    {#if doc.host.role}<span class="role">Phylactery {text('role', doc.host.role).text}</span>{/if}
  </div>
  <div class="meta">
    {#if doc.env.kind === 'stick'}
      <span>{text('env_kind', 'stick').text} at {doc.env.ip ?? 'no address'}</span>
    {/if}
    <span>Probed {fmtTs(doc.generated_at)} <span class="muted">({ago(doc.generated_at, now)})</span></span>
    {#if g}
      <span>{isStick ? 'Installed generation' : 'Generation'} <code>{g.label}</code>
        {#if g.commit}commit <code>{g.commit.slice(0, 7)}</code>{:else}<span class="notread">no commit recorded</span>{/if}, created {fmtTs(g.built)}</span>
    {/if}
    {#if !isStick}<span>Up {dur(doc.host.uptime_s)}</span><span>{doc.host.ip ?? 'no address'}</span>{/if}
  </div>

  {#if doc.env.kind === 'stick'}<StickEnv env={doc.env} {hostGuessText} />{/if}
  {#if stale}
    <div class="banner warn">
      <StateLine glyph="warn" word="Stale" text={`This document was written ${ago(doc.generated_at, now)}; the probe runs every ${dur(PROBE_EVERY_S)}. The timer phylactery-status.timer may have stopped. The sections below show the last state written.`} />
    </div>
  {/if}
  {#if doc.probe.state !== 'ok'}
    <div class="banner {probe.glyph ?? 'warn'}">
      <StateLine glyph={probe.glyph ?? 'warn'} word="Probe" text={`${probe.text}: ${doc.probe.errors.map((e) => `${e.section}: ${e.operation}: ${e.message}`).join('; ')}`} />
    </div>
  {/if}

  {#if !locked}
    {#if doc.verify_backups}<Verify verify={doc.verify_backups} />{/if}
    <Unlock unlock={doc.unlock} profile={!isStick && g ? g.profile : null} onStick={isStick} />
    <Pools pools={doc.pools} />
    <Snapshots snapshots={doc.snapshots} {now} />
    <Replication replication={doc.replication} {now} />
    <SystemSection system={doc.system} />
  {/if}

  <div class="foot">
    <a href="./status.json">raw document</a>
    <span>schema {doc.schema_version}</span>
    <span>{isStick ? 'Read-only page. Operations run on the console at the machine.' : 'Console login is disabled; SSH as root, key only.'}</span>
  </div>
</div>
