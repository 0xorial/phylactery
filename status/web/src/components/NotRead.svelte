<script lang="ts">
  import StateLine from './StateLine.svelte';
  let { title, error }: { title: string; error: string } = $props();
</script>

<section class="card none">
  <h2>{title}</h2>
  <StateLine glyph="none" word="Not read" text={error} />
</section>
