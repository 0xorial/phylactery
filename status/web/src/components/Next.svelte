<script lang="ts">
  // What the operator does next: prose, then the commands as a block.
  let { label = 'Next', text = null, commands = null, note = null }: { label?: string; text?: string | null; commands?: string | null; note?: string | null } = $props();
</script>

<div class="next">
  <div class="lbl">{label}</div>
  {#if text}<div>{text}</div>{/if}
  {#if commands}<pre>{commands}</pre>{/if}
  {#if note}<div class="sub">{note}</div>{/if}
</div>
