import { defineConfig } from 'vite';
import { svelte } from '@sveltejs/vite-plugin-svelte';

// base './': the page is served from the stick's and the box's web root, and
// the gallery opens from a file. Source maps ship next to the assets so a
// reported stack reads unminified (CLAUDE.md, "Frontends report their errors").
export default defineConfig({
  plugins: [svelte()],
  base: './',
  build: { sourcemap: true, outDir: 'dist', emptyOutDir: true },
  server: { fs: { allow: ['..'] } },
});
