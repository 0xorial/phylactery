"""Text renderer: the status document as the console (tty1) shows it.

Every word that depends on a state comes from texts.json, keyed by the enum
value; this file lays them out. `render` is pure (document + texts + now ->
lines) so the gallery and the tests can draw every fixture without a machine.
"""
from __future__ import annotations

from datetime import datetime, timezone

from .document import from_iso
from .zfs import CLOCK_SKEW_S


def _t(texts: dict, enum: str, value: str) -> dict:
    try:
        return texts["enums"][enum][value]
    except KeyError:
        # The schema forbids this; a document that got here skipped validation.
        raise KeyError(f"texts.json has no text for {enum}={value!r}") from None


def _g(texts: dict, glyph: str | None) -> str:
    return texts["glyphs"][glyph] if glyph else " "


def _worst(*glyphs: str | None) -> str:
    """One glyph for a line that shows several states, in the page's order (texts.ts, worst)."""
    return next((g for g in ("bad", "warn", "none") if g in glyphs), "ok")


def fmt_ts(iso: str | None) -> str:
    return iso.replace("T", " ").replace("Z", " UTC") if iso else "—"


def ago(iso: str | None, now: datetime) -> str:
    if not iso:
        return ""
    s = (now - from_iso(iso)).total_seconds()
    if s < -CLOCK_SKEW_S:
        return f"{_span(-s)} in the future"
    return f"{_span(max(s, 0))} ago"


def _span(s: float) -> str:
    if s < 90:
        return f"{round(s)} s"
    if s < 5400:
        return f"{round(s / 60)} min"
    if s < 172800:
        return f"{s / 3600:.1f} h"
    return f"{s / 86400:.1f} d"


def gb(b: int | None) -> str:
    if b is None:
        return "—"
    return f"{b / 1e12:.2f} TB" if b >= 1e12 else f"{b / 1e9:.1f} GB".replace(".0 GB", " GB")


def _dur(s: int | None) -> str:
    if s is None:
        return "—"
    return f"{round(s / 60)} min" if s < 3600 else f"{s / 3600:.1f} h" if s < 86400 else f"{s / 86400:.1f} d"


def slot_numbers(slots: dict | None) -> str:
    """The numbers behind the key_slots text; "" when they were not read."""
    if slots is None:
        return ""
    return " (" + "; ".join(f"{label} {', '.join(map(str, slots[key])) or 'none'}" for key, label in (("tpm", "TPM"), ("other", "other"))) + ")"


def _pad(s, n: int) -> str:
    return str(s).ljust(n)


def render_sections(doc: dict, texts: dict, now: datetime) -> list[str]:
    """The five sections (and Verify backups) as lines; shared by stick and installed."""
    L: list[str] = []
    e = texts["enums"]
    if doc["probe"]["state"] != "ok":
        t = _t(texts, "probe_state", doc["probe"]["state"])
        L.append(f"Probe           {_g(texts, t['glyph'])} {t['text']}")
        for err in doc["probe"]["errors"]:
            L.append(f"  {err['section']}: {err['operation']}: {err['message']}")
        L.append("")
    v = doc.get("verify_backups")
    if v:
        t = _t(texts, "verify_result", v["result"])
        L.append(f"Verify backups  {_g(texts, t['glyph'])} {t['text']}")
        L.append(f"  {v['snapshot']}")
        L.append(f"  {v['files']:,} files, {gb(v['snapshot_b'])} into a {gb(v['ram_pool_b'])} RAM pool, {v['equal']:,} equal, {v['differ']} differ, {v['seconds']:.0f} s")
        for f in v["differing"]:
            L.append(f"    differs: {f}")
        if v["error"]:
            L.append(f"  error: {v['error']}")
        if t["next"]:
            L.append(f"  {t['next']}")
        L.append("")
    u = doc["unlock"]
    if u["read"]["ok"]:
        t = _t(texts, "stage", u["stage"])
        L.append(f"Disk unlock     {_g(texts, t['glyph'])} {t['text']}")
        if t["next"]:
            L.append(f"  Next: {t['next']}")
        for key in ("enroll_failure", "bind_failure"):
            if key in u:
                if doc["env"]["kind"] == "stick":
                    L.append("  Then, in the installed system:")
                ft = _t(texts, key, u[key])
                L.append(f"  {ft['text']}")
                for line in (ft["next"] or "").splitlines():
                    L.append(f"    {line}")
        L.append(f"  Secure Boot {e['secure_boot'][u['secure_boot']]['text']}; first-boot key {e['esp_key'][u['esp_key']]['text']}")
        k = u["secure_boot_keys"]
        L.append(f"  Secure Boot keys {'made ' + fmt_ts(k['created']) + ', ' if k['created'] else ''}{e['secure_boot_keys'][k['state']]['text']}; "
                 f"signed images on the ESP: {'not read' if u['signed_images'] is None else u['signed_images']}")
        # Before Secure Boot is on, keys that are not in the firmware are what the stage is about.
        if u["secure_boot"] == "enforcing" and e["secure_boot_keys"][k["state"]]["next"]:
            L.append(f"    Next: {e['secure_boot_keys'][k['state']]['next']}")
        L.append(f"  Recovery passphrase {e['passphrase_record'][u['passphrase_record']]['text']}")
        c = u["volume_check"]
        ct = _t(texts, "volume_check", c["state"])
        L.append(f"  Volume check {_g(texts, ct['glyph'])} {ct['text']}{': ' + c['reason'] if c['reason'] else ''}")
        n = u["next_start"]
        nt = _t(texts, "next_start", n["state"])
        L.append(f"  Next start   {_g(texts, nt['glyph'])} {nt['text']}{'; not opened by the TPM: ' + ', '.join(n['volumes']) if n['volumes'] else ''}")
        for d in u["devices"]:
            bt = _t(texts, "tpm_bound", d["tpm_bound"])
            kt = _t(texts, "key_slots", d["key_slots"])
            L.append(f"  {_pad(d['name'], 12)} {_pad(d['device'], 28)} TPM {_g(texts, bt['glyph'])} {_pad(bt['text'], 9)} key slots {_g(texts, kt['glyph'])} {kt['text']}{slot_numbers(d['slots'])}")
        for name, r in u["units"].items():
            L.append(f"  {_pad(name, 18)} {_pad(e['unit_result'][r['result']]['text'], 12)} {r['last_line'] or ''}".rstrip())
    else:
        L.append(f"Disk unlock     {texts['glyphs']['none']} not read: {u['read']['error']}")
    p = doc["pools"]
    if p["read"]["ok"]:
        if not p["items"]:
            L.append(f"Pools           {texts['glyphs']['none']} none configured")
        for pool in p["items"]:
            pt = _t(texts, "pool_state", pool["state"]); sc = pool["scrub"]; st = _t(texts, "scrub_state", sc["state"])
            scrub = st["text"] + (f" {fmt_ts(sc['completed_at'])}, {sc['errors']} errors" if sc["state"] == "completed" else f", {sc['progress_pct']} %" if sc["state"] == "in_progress" and sc["progress_pct"] is not None else "")
            L.append(f"Pool {_pad(pool['name'], 11)} {_g(texts, pt['glyph'])} {pt['text']}, {gb(pool['used_b'])} of {gb(pool['size_b'])}, {scrub}")
            for vd in pool["vdevs"]:
                vt = _t(texts, "vdev_state", vd["state"])
                L.append(f"  {_pad(vd['name'], 14)} {_g(texts, vt['glyph'])} {_pad(vt['text'], 12)} errors r/w/c {vd['read_err']}/{vd['write_err']}/{vd['cksum_err']}")
            if pt["next"]:
                L.append(f"  Next: {pt['next'].replace('<pool>', pool['name'])}")
    else:
        L.append(f"Pools           {texts['glyphs']['none']} not read: {p['read']['error']}")
    s = doc["snapshots"]
    if s["read"]["ok"]:
        if not s["items"]:
            L.append(f"Snapshots       {texts['glyphs']['none']} none taken on this host (prune-only); received history under Replication")
        for it in s["items"]:
            at = _t(texts, "age", it["age"])
            L.append(f"Snapshots       {_g(texts, at['glyph'])} {it['dataset']}: latest {fmt_ts(it['latest_at'])} ({ago(it['latest_at'], now) or 'none'}), {it['expected_every']}, {it['count']} kept, {at['text']}")
            if at["next"]:
                L.append(f"  Next: {at['next']}")
    else:
        L.append(f"Snapshots       {texts['glyphs']['none']} not read: {s['read']['error']}")
    r = doc["replication"]
    if r["read"]["ok"]:
        if r["role"] == "none":
            L.append(f"Replication     {texts['glyphs']['none']} {e['replication_role']['none']['text']}")
        for j in r["jobs"]:
            rt = _t(texts, "run_result", j["last_result"]); at = _t(texts, "age", j["age"])
            src = f", {e['result_source'][j['source']]['text']}" if j.get("source") else ""
            L.append(f"Replication     {_g(texts, _worst(rt['glyph'], at['glyph']))} {j['dataset']} -> {j['target']}: {rt['text']} {fmt_ts(j['last_run_at'])} ({ago(j['last_run_at'], now) or 'never'}), {at['text']}{src}")
            if at["next"]:
                L.append(f"  Next: {at['next']}")
            for line in (j["error_tail"] or "").splitlines():
                L.append(f"    {line}")
        for it in r["received"]:
            at = _t(texts, "age", it["age"])
            L.append(f"Replication     {_g(texts, at['glyph'])} received {it['dataset']} from {it['from']}: latest {fmt_ts(it['latest_at'])} ({ago(it['latest_at'], now) or 'none'}), {it['expected_every']}, {it['count']} kept, {at['text']}")
            if at["next"]:
                L.append(f"  Next: {at['next']}")
    else:
        L.append(f"Replication     {texts['glyphs']['none']} not read: {r['read']['error']}")
    sy = doc["system"]
    if sy["read"]["ok"]:
        fu = sy["failed_units"]
        L.append(f"System          {texts['glyphs']['bad'] + ' failed units: ' + ', '.join(fu) if fu else texts['glyphs']['ok'] + ' no failed units'}"
                 + (f"; root {sy['root_used_pct']} % used" if sy["root_used_pct"] is not None else "; root usage not read")
                 + (f", ESP {sy['boot_used_pct']} % used" if sy["boot_used_pct"] is not None else ", ESP usage not read"))
    else:
        L.append(f"System          {texts['glyphs']['none']} not read: {sy['read']['error']}")
    return L


def render(doc: dict, texts: dict, now: datetime | None = None) -> list[str]:
    """The whole console screen for a document, menu included on the stick."""
    now = now or datetime.now(timezone.utc)
    L: list[str] = []
    env = doc["env"]
    if env["kind"] == "stick":
        vt = _t(texts, "volumes", env["volumes"])
        L.append(f"== Phylactery stick ==   page: http://{env['ip'] or '<no ip>'}/   {fmt_ts(doc['generated_at'])}")
        L.append("")
        guess = f"  (install of {env['host_guess']}, by partition labels)" if env["host_guess"] and env["volumes"] != "opened_readonly" else ""
        L.append(f"{_g(texts, vt['glyph'])} {vt['text']}{guess}")
        if env["volumes"] == "passphrase_refused":
            L.append(f"  {env['passphrase_attempts']} attempts. {env['passphrase_error']}")
        # The next step of none_found and locked is "go to the console": said on
        # the page, not on the console itself, whose menu is the next step.
        if vt["next"] and env["volumes"] not in ("none_found", "locked"):
            L.append(f"  {vt['next']}")
        L.append("")
        L.append("Disks")
        for d in env["disks"]:
            L.append(f"  {_pad(d['dev'], 9)} {_pad(d['model'], 28)} {_pad(gb(d['size_b']), 8)} {' '.join(d['partlabels']) or 'no partitions'}{'  (boot medium)' if d['is_boot_medium'] else ''}")
        if env["volumes_found"] and env["volumes"] != "opened_readonly":
            L.append("")
            L.append("Volumes (LUKS)")
            for v in env["volumes_found"]:
                L.append(f"  {_pad(v['name'], 12)} {_pad(v['device'], 32)} uuid {v['luks_uuid'] or '?'}  locked")
        if env["volumes"] == "opened_readonly":
            L.append("")
            L.append(f"Opened read-only {fmt_ts(env['opened_at'])} ({env['passphrase_attempts']} attempt{'s' if env['passphrase_attempts'] != 1 else ''}). {vt['next']}")
            g = doc["host"]["generation"]
            if g:
                L.append(f"{doc['host']['name']}: installed generation {g['label']}, created {fmt_ts(g['built'])}")
            L.append("")
            L += render_sections(doc, texts, now)
        elif doc["probe"]["state"] != "ok":
            L.append("")
            L += render_sections(doc, texts, now)[:1 + len(doc["probe"]["errors"])]
        L.append("")
        L.append("Operations")
        for i, op in enumerate(texts["menus"][env["volumes"]], start=1):
            L.append(f"  {i}) {_t(texts, 'op', op)['text']}")
        L.append("")
        L.append("Type a number, then Enter. 0 returns here from any operation.")
        return L
    h = doc["host"]; g = h["generation"]
    L.append(f"== Phylactery: {h['name'] or '?'} ({h['role'] or '?'}) ==   {fmt_ts(doc['generated_at'])} ({ago(doc['generated_at'], now)})")
    if g:
        L.append(f"generation {g['label']}" + (f" commit {g['commit'][:7]}" if g["commit"] else " (no commit recorded)")
                 + (f", {e_profile(texts, g['profile'])}" if g["profile"] else "") + f", created {fmt_ts(g['built'])}; up {_dur(h['uptime_s'])}; {h['ip'] or 'no ip'}")
    L.append("")
    L += render_sections(doc, texts, now)
    return L


def e_profile(texts: dict, profile: str) -> str:
    return "profile " + texts["enums"]["profile"][profile]["text"]
