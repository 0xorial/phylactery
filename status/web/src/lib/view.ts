// What the page can be looking at. Every kind is drawn by App.svelte; a kind
// without a branch there fails the TypeScript build (the `never` check).
import Ajv2020 from 'ajv/dist/2020';
import addFormats from 'ajv-formats';
import schema from '../../../schema/status.schema.json';
import type { PhylacteryStatusDocument } from './schema';

export type Doc = PhylacteryStatusDocument;
export const PAGE_SCHEMA_VERSION = 1;
export const PROBE_EVERY_S = 60;

export interface Failure { path: string; message: string }

export type View =
  | { kind: 'loading' }
  | { kind: 'document'; doc: Doc; fetchedAt: Date }
  | { kind: 'http_error'; url: string; status: number }
  | { kind: 'unreachable'; url: string; message: string }
  | { kind: 'invalid'; failures: Failure[] }
  | { kind: 'version'; page: number; doc: number };

// strictRequired off: a `required` inside a `then` whose properties are declared on the parent is fine
const ajv = new Ajv2020({ allErrors: true, strict: true, strictTypes: false, strictRequired: false });
addFormats(ajv);
const validateFn = ajv.compile(schema);

export function validate(data: unknown): { ok: true; doc: Doc } | { ok: false; view: View } {
  if (typeof data === 'object' && data !== null && 'schema_version' in data) {
    const v = (data as { schema_version: unknown }).schema_version;
    if (typeof v === 'number' && v !== PAGE_SCHEMA_VERSION) return { ok: false, view: { kind: 'version', page: PAGE_SCHEMA_VERSION, doc: v } };
  }
  if (validateFn(data)) return { ok: true, doc: data as unknown as Doc };
  const failures = (validateFn.errors ?? []).map((e) => ({ path: e.instancePath || '/', message: e.message ?? 'invalid' }));
  return { ok: false, view: { kind: 'invalid', failures } };
}

export async function fetchView(url: string): Promise<View> {
  let res: Response;
  try {
    res = await fetch(url, { cache: 'no-store' });
  } catch (err) {
    return { kind: 'unreachable', url, message: err instanceof Error ? err.message : String(err) };
  }
  if (!res.ok) return { kind: 'http_error', url, status: res.status };
  let data: unknown;
  try {
    data = await res.json();
  } catch (err) {
    return { kind: 'invalid', failures: [{ path: '/', message: `not JSON: ${err instanceof Error ? err.message : String(err)}` }] };
  }
  const r = validate(data);
  return r.ok ? { kind: 'document', doc: r.doc, fetchedAt: new Date() } : r.view;
}

export function assertNever(x: never): never {
  throw new Error(`unhandled view kind: ${JSON.stringify(x)}`);
}
