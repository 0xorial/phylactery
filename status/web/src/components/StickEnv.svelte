<script lang="ts">
  // The stick's own state: what it found and what it did with the volumes.
  import type { EnvStick } from '../lib/schema';
  import { fmtTs, gb, plural } from '../lib/format';
  import { text } from '../lib/texts';
  import StateLine from './StateLine.svelte';

  let { env, hostGuessText }: { env: EnvStick; hostGuessText: string | null } = $props();
  const t = $derived(text('volumes', env.volumes));
  const detail = $derived(
    env.volumes === 'none_found' ? t.next ?? ''
    : env.volumes === 'locked' ? `Install of ${hostGuessText ?? 'an unknown host'} found (partition labels). ${t.next ?? ''}`
    : env.volumes === 'passphrase_refused' ? `${env.passphrase_attempts} ${plural(env.passphrase_attempts, 'attempt', 'attempts')}. ${env.passphrase_error ?? ''} ${t.next ?? ''}`
    : env.volumes === 'opened_readonly' ? `Opened ${fmtTs(env.opened_at)} after ${env.passphrase_attempts} ${plural(env.passphrase_attempts, 'attempt', 'attempts')}: the recovery passphrase opens every volume. ${t.next ?? ''}`
    : t.next ?? '',
  );
</script>

<div class="banner {t.glyph === 'ok' ? 'none' : t.glyph ?? 'none'}">
  <StateLine glyph={t.glyph ?? 'none'} word={t.text} text={detail} />
</div>

{#if env.volumes !== 'opened_readonly'}
  <section class="card">
    <h2>Disks seen by the stick</h2>
    <table>
      <thead><tr><th>Device</th><th>Model</th><th class="num">Size</th><th>Partition labels</th></tr></thead>
      <tbody>
        {#each env.disks as d (d.dev)}
          <tr><td><code>{d.dev}</code></td><td>{d.model}</td><td class="num">{gb(d.size_b)}</td>
            <td>{#if d.partlabels.length}{#each d.partlabels as p (p)}<code>{p}</code>{' '}{/each}{:else}<span class="muted">no partitions</span>{/if}
              {#if d.is_boot_medium}<span class="sub">(boot medium)</span>{/if}</td></tr>
        {/each}
      </tbody>
    </table>
    {#if env.volumes_found.length}
      <table>
        <thead><tr><th>Volume</th><th>Device</th><th>LUKS UUID</th></tr></thead>
        <tbody>{#each env.volumes_found as v (v.name)}<tr><td><code>{v.name}</code></td><td><code>{v.device}</code></td><td><code>{v.luks_uuid ?? '?'}</code></td></tr>{/each}</tbody>
      </table>
    {/if}
  </section>
{/if}
