// The texts: one per enum value, from status/texts.json (shared with the Python
// console renderer). The `satisfies` lines make the TypeScript build fail when
// a schema enum value has no text, the same check tests/test_schema_and_texts.py
// runs on the Python side; the types come from the schema at build time
// (npm run types -> src/lib/schema.d.ts, not committed).
import textsJson from '../../../texts.json';
import type {
  EnumAge, EnumBindFailure, EnumEnrollFailure, EnumEnvKind, EnumEspKey, EnumKeySlots, EnumNextStart, EnumOp, EnumPassphraseRecord, EnumPoolState,
  EnumProbeState, EnumProfile, EnumReplicationRole, EnumResultSource, EnumRole, EnumRunResult,
  EnumScrubState, EnumSecureBoot, EnumSecureBootKeys, EnumStage, EnumTpmBound, EnumUnitResult, EnumVdevKind,
  EnumVdevState, EnumVerifyResult, EnumVolumeCheck, EnumVolumes,
} from './schema';

export type Glyph = 'ok' | 'warn' | 'bad' | 'none';
export interface Text { glyph: Glyph | null; word: string | null; text: string; next: string | null }
type Keyed = { text: string };

const e = textsJson.enums;
e.env_kind satisfies Record<EnumEnvKind, Keyed>;
e.volumes satisfies Record<EnumVolumes, Keyed>;
e.role satisfies Record<EnumRole, Keyed>;
e.stage satisfies Record<EnumStage, Keyed>;
e.enroll_failure satisfies Record<EnumEnrollFailure, Keyed>;
e.bind_failure satisfies Record<EnumBindFailure, Keyed>;
e.secure_boot satisfies Record<EnumSecureBoot, Keyed>;
e.esp_key satisfies Record<EnumEspKey, Keyed>;
e.passphrase_record satisfies Record<EnumPassphraseRecord, Keyed>;
e.secure_boot_keys satisfies Record<EnumSecureBootKeys, Keyed>;
e.profile satisfies Record<EnumProfile, Keyed>;
e.tpm_bound satisfies Record<EnumTpmBound, Keyed>;
e.key_slots satisfies Record<EnumKeySlots, Keyed>;
e.volume_check satisfies Record<EnumVolumeCheck, Keyed>;
e.next_start satisfies Record<EnumNextStart, Keyed>;
e.unit_result satisfies Record<EnumUnitResult, Keyed>;
e.pool_state satisfies Record<EnumPoolState, Keyed>;
e.vdev_kind satisfies Record<EnumVdevKind, Keyed>;
e.vdev_state satisfies Record<EnumVdevState, Keyed>;
e.scrub_state satisfies Record<EnumScrubState, Keyed>;
e.age satisfies Record<EnumAge, Keyed>;
e.run_result satisfies Record<EnumRunResult, Keyed>;
e.replication_role satisfies Record<EnumReplicationRole, Keyed>;
e.result_source satisfies Record<EnumResultSource, Keyed>;
e.probe_state satisfies Record<EnumProbeState, Keyed>;
e.verify_result satisfies Record<EnumVerifyResult, Keyed>;
e.op satisfies Record<EnumOp, Keyed>;
textsJson.menus satisfies Record<EnumVolumes, string[]>;  // op values are checked by tests/test_schema_and_texts.py

export type EnumName = keyof typeof e;
export type ValueOf<E extends EnumName> = keyof (typeof e)[E] & string;

const GLYPHS: readonly string[] = ['ok', 'warn', 'bad', 'none'];

/** The one text function per enum every component uses. */
export function text<E extends EnumName>(name: E, value: ValueOf<E>): Text {
  const t = (e[name] as Record<string, { glyph: string | null; word?: string; text: string; next: string | null }>)[value];
  if (!t) {
    // The schema forbids this value; a document that got here skipped validation.
    throw new Error(`texts.json has no text for ${name}=${JSON.stringify(value)}`);
  }
  const glyph = t.glyph === null ? null : GLYPHS.includes(t.glyph) ? (t.glyph as Glyph) : null;
  if (t.glyph !== null && glyph === null) throw new Error(`texts.json: ${name}.${value}: glyph ${JSON.stringify(t.glyph)} is not ok|warn|bad|none`);
  return { glyph, word: t.word ?? (glyph && words[glyph]), text: t.text, next: t.next };
}

export const glyphs: Record<Glyph, string> = textsJson.glyphs;
export const words: Record<Glyph, string> = textsJson.words;
export const menus = textsJson.menus as Record<EnumVolumes, EnumOp[]>;

/** A section's headline from its ages: one sentence for each state among them; '' when none has one. */
export function ageHeadline(ages: EnumAge[], sentences: Record<EnumAge, string | null>): string {
  return [...new Set(ages.map((a) => sentences[a]))].filter((s) => s !== null).join(' ');
}

/** The worst of several glyphs, for a section's headline. */
export function worst(gs: (Glyph | null)[]): Glyph {
  if (gs.includes('bad')) return 'bad';
  if (gs.includes('warn')) return 'warn';
  if (gs.includes('none')) return 'none';
  return 'ok';
}
