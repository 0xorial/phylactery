<script lang="ts">
  import type { Doc } from '../lib/view';
  import { gb } from '../lib/format';
  import { text } from '../lib/texts';
  import Next from './Next.svelte';
  import StateLine from './StateLine.svelte';

  let { verify }: { verify: NonNullable<Doc['verify_backups']> } = $props();
  const t = $derived(text('verify_result', verify.result));
</script>

<section class="card {t.glyph ?? 'none'}">
  <h2>Verify backups <span class="n">run on the stick, {verify.seconds.toFixed(0)} s</span></h2>
  <StateLine glyph={t.glyph ?? 'none'} word={t.text}
    text={`${verify.snapshot}: ${verify.files.toLocaleString('en')} files, ${gb(verify.snapshot_b)} restored into a ${gb(verify.ram_pool_b)} RAM pool, ${verify.equal.toLocaleString('en')} equal, ${verify.differ} differ.`} />
  {#if verify.differing.length}
    <ul class="units">{#each verify.differing as f (f)}<li><code>{f}</code></li>{/each}</ul>
  {/if}
  {#if verify.error}<div class="sub">Error: {verify.error}</div>{/if}
  {#if t.next}<Next text={t.next} />{/if}
</section>
