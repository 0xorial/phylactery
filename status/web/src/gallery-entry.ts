// Server-side rendering entry for the gallery (scripts/gallery.mjs): draws a
// view with the same components the browser uses, at a fixed `now`.
import { render } from 'svelte/server';
import App from './App.svelte';
import { validate, type View } from './lib/view';

export { validate };

export function renderView(view: View, now: Date): string {
  return render(App, { props: { view, now } }).body;
}
