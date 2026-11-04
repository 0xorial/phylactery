export function fmtTs(iso: string | null | undefined): string {
  return iso ? iso.replace('T', ' ').replace(/:\d\dZ$/, ' UTC') : '—';
}

export function ago(iso: string | null | undefined, now: Date): string {
  if (!iso) return '';
  const s = (now.getTime() - new Date(iso).getTime()) / 1000;
  if (s < 90) return `${Math.round(s)} s ago`;
  if (s < 5400) return `${Math.round(s / 60)} min ago`;
  if (s < 172800) return `${(s / 3600).toFixed(1)} h ago`;
  return `${(s / 86400).toFixed(1)} d ago`;
}

export function ageSeconds(iso: string, now: Date): number {
  return (now.getTime() - new Date(iso).getTime()) / 1000;
}

export function gb(b: number | null | undefined): string {
  if (b == null) return '—';
  if (b >= 1e12) return `${(b / 1e12).toFixed(2)} TB`;
  return `${(b / 1e9).toFixed(1).replace(/\.0$/, '')} GB`;
}

export function dur(s: number | null | undefined): string {
  if (s == null) return '—';
  if (s < 3600) return `${Math.round(s / 60)} min`;
  if (s < 86400) return `${(s / 3600).toFixed(1)} h`;
  return `${(s / 86400).toFixed(1)} d`;
}

export function plural(n: number, one: string, many: string): string {
  return n === 1 ? one : many;
}
