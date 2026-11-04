<script lang="ts">
  // Glyph + word + colour together on every state, never colour alone.
  import { glyphs, words, type Glyph } from '../lib/texts';

  let { glyph, word, text }: { glyph: Glyph; word?: string; text: string } = $props();
</script>

<div class="state {glyph}">
  <span class="glyph" aria-hidden="true">{glyphs[glyph]}</span>
  <span class="word">{word ?? words[glyph]}</span>
  <span>{text}</span>
</div>
