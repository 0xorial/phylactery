<script lang="ts">
  import type { Doc } from '../lib/view';
  import { text } from '../lib/texts';
  import { fmtTs } from '../lib/format';
  import Next from './Next.svelte';
  import NotRead from './NotRead.svelte';
  import StateLine from './StateLine.svelte';

  let { unlock, profile, onStick }: { unlock: Doc['unlock']; profile: 'default' | 'firstboot' | null; onStick: boolean } = $props();

  const stage = $derived(unlock.read.ok && unlock.stage ? text('stage', unlock.stage) : null);
  const failure = $derived(
    unlock.enroll_failure ? text('enroll_failure', unlock.enroll_failure)
    : unlock.bind_failure ? text('bind_failure', unlock.bind_failure)
    : null,
  );
  const failedUnit = $derived(unlock.enroll_failure ? 'secureboot-enroll' : unlock.bind_failure ? 'tpm-auto-enroll' : null);
  const check = $derived(unlock.volume_check ? text('volume_check', unlock.volume_check.state) : null);
  const nextStart = $derived(unlock.next_start ? text('next_start', unlock.next_start.state) : null);
  // Before Secure Boot is on, keys that are not in the firmware are what the stage is about.
  const keysNext = $derived(unlock.secure_boot === 'enforcing' && unlock.secure_boot_keys ? text('secure_boot_keys', unlock.secure_boot_keys.state).next : null);
  const list = (n: number[]) => (n.length ? n.join(', ') : 'none');
  const unbound = $derived((unlock.devices ?? []).filter((d) => d.tpm_bound !== 'bound').map((d) => d.name).join(', '));
</script>

{#if !unlock.read.ok}
  <NotRead title="Disk unlock" error={unlock.read.error} />
{:else if stage && unlock.stage && unlock.secure_boot && unlock.esp_key && unlock.passphrase_record && unlock.secure_boot_keys && unlock.signed_images !== undefined && unlock.volume_check && check && unlock.next_start && nextStart && unlock.devices && unlock.units}
  <section class="card {stage.glyph ?? 'none'}">
    <h2>Disk unlock</h2>
    <StateLine glyph={stage.glyph ?? 'none'} word={stage.word ?? ''} text={stage.text} />
    {#if stage.next}
      <Next text={stage.next} />
    {/if}
    {#if failure}
      <!-- On the stick the failed unit is the installed system's: the commands are for there. -->
      <Next label={onStick ? 'Then, in the installed system' : 'Next'} text={failure.text} commands={failure.next}
        note={`Last journal line of ${failedUnit}: ${unlock.units[failedUnit === 'secureboot-enroll' ? 'secureboot-enroll' : 'tpm-auto-enroll'].last_line ?? '(none)'}${unbound ? `. Not bound: ${unbound}` : ''}${unlock.esp_key !== 'present' ? '' : unbound ? '. The box still boots through the key on the ESP until this is fixed.' : '. Every volume is bound; the first-boot key is still on the ESP.'}`} />
    {/if}
    <table>
      <thead><tr><th>Secure Boot</th><th>First-boot key</th><th>Recovery passphrase</th><th>Boot profile</th><th>Volume check</th><th>Next start</th></tr></thead>
      <tbody><tr>
        <td>{text('secure_boot', unlock.secure_boot).text}</td>
        <td>{text('esp_key', unlock.esp_key).text}</td>
        <td>{text('passphrase_record', unlock.passphrase_record).text}</td>
        <td>{#if profile}{text('profile', profile).text}{:else}<span class="notread">not booted</span>{/if}</td>
        <td><StateLine glyph={check.glyph ?? 'none'} word={check.text} text={unlock.volume_check.reason ?? ''} /></td>
        <td><StateLine glyph={nextStart.glyph ?? 'none'} word={nextStart.text} text={unlock.next_start.volumes.join(', ')} /></td>
      </tr></tbody>
    </table>
    <table>
      <thead><tr><th>Secure Boot keys</th><th>Made</th><th>Signed images on the ESP</th></tr></thead>
      <tbody><tr>
        <td>{text('secure_boot_keys', unlock.secure_boot_keys.state).text}</td>
        <td>{#if unlock.secure_boot_keys.created}{fmtTs(unlock.secure_boot_keys.created)}{:else}<span class="notread">not read</span>{/if}</td>
        <td>{#if unlock.signed_images !== null}{unlock.signed_images}{:else}<span class="notread">not read</span>{/if}</td>
      </tr></tbody>
    </table>
    {#if keysNext}
      <Next text={keysNext} />
    {/if}
    <table>
      <thead><tr><th>Volume</th><th>Device</th><th>TPM</th><th>Key slots</th></tr></thead>
      <tbody>
        {#each unlock.devices as d (d.name)}
          {@const t = text('tpm_bound', d.tpm_bound)}
          {@const k = text('key_slots', d.key_slots)}
          <tr><td><code>{d.name}</code></td><td class="sub"><code>{d.device}</code></td>
            <td><StateLine glyph={t.glyph ?? 'none'} word={t.text} text="" /></td>
            <td><StateLine glyph={k.glyph ?? 'none'} word={k.text} text={d.slots ? `TPM ${list(d.slots.tpm)}; other ${list(d.slots.other)}` : ''} /></td></tr>
        {/each}
      </tbody>
    </table>
    <table>
      <thead><tr><th>Unit, last boot</th><th>Result</th><th>Last line</th></tr></thead>
      <tbody>
        {#each Object.entries(unlock.units) as [name, r] (name)}
          <tr><td><code>{name}</code></td><td>{text('unit_result', r.result).text}</td><td class="sub">{r.last_line ?? ''}</td></tr>
        {/each}
      </tbody>
    </table>
  </section>
{:else}
  <NotRead title="Disk unlock" error="document says read but carries no unlock facts" />
{/if}
