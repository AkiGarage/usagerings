/**
 * UsageRings web replica: ring bar, hover detail card and panel, drawn as SVG.
 * Dependency-free ES module. Sizes are macOS points; `scale` is CSS px per point.
 * Dark appearance, 残り (remaining) basis only. See spec.md for the Swift sources.
 *
 * update(state) is deterministic: no clock, timers or transitions. Animate by
 * passing new values every frame.
 *
 * @typedef {Object} RingState
 * @property {number=} session      Remaining % of the 5h window (decimals allowed).
 * @property {number=} weekly       Remaining % of the weekly window.
 * @property {?string=} sessionReset  ISO 8601 with offset, "M/d HH:mm" or "HH:mm" (JST).
 * @property {?string=} weeklyReset
 * @property {?string=} lockedUntil  Forces the lock until this time. Without it, the lock is
 *                                   derived: a window below 0.5% whose reset is still ahead.
 * @property {boolean=} stale       Last-known value: the ring is dimmed.
 * @property {number=} reveal       0..1, default 1. Scales only the ring gauges' arc lengths and numbers (tab and panel);
 *                                   colours, lock and reset text, and the card and row bars, use the full values.
 *
 * @typedef {Object} State
 * @property {string} now           Same formats as the reset times.
 * @property {Object<string, RingState>} rings  Keyed by ring id (see RINGS).
 * @property {?string=} highlight   Ring id to outline, as when the pointer is on it (bar only).
 * @property {string=} card         Ring id shown by the detail card (overrides options.id).
 * @property {'detail'|'simple'=} style  Panel style; default 'detail'.
 * @property {string=} updatedAt    Panel header time; default `now`.
 */

const COLOR = {
  codex: '#19B6E6', claude: '#D97757', grok: '#E0E0E0', glm: '#5B6CFF',
  antigravity: '#34A853', gemini: '#4285F4',
  critical: '#FF453A', warning: '#FFB020', lowText: '#FF6B61', white: '#FFFFFF',
};
// SwiftUI dark-appearance label alphas.
const PRIMARY = 0.847, SECONDARY = 0.549, TERTIARY = 0.247;

/** The seven rings, in the app's order. `product` is the marketing name; the other two are what the app prints. */
export const RINGS = Object.freeze([
  { id: 'codex', product: 'Codex', ringName: 'Codex', rowName: 'Codex', color: COLOR.codex },
  { id: 'claude', product: 'Claude Code', ringName: 'Claude A', rowName: 'Claude A', color: COLOR.claude },
  { id: 'grok', product: 'Grok', ringName: 'Grok', rowName: 'Grok', color: COLOR.grok },
  { id: 'glm', product: 'GLM', ringName: 'GLM', rowName: 'GLM', color: COLOR.glm, lockKinds: ['five'] },
  { id: 'antigravity-gemini', product: 'Antigravity Gemini', ringName: 'Gemini Models', rowName: 'Gemini', color: COLOR.antigravity },
  { id: 'antigravity-claude', product: 'Antigravity Claude/GPT', ringName: 'Claude and GPT models', rowName: 'Claude/GPT', color: COLOR.antigravity },
  { id: 'gemini', product: 'Gemini App', ringName: 'Gemini', rowName: 'Gemini', color: COLOR.gemini },
].map(Object.freeze));

const FONT = '-apple-system, BlinkMacSystemFont, system-ui, "Helvetica Neue", "Hiragino Sans", "Noto Sans JP", sans-serif';
const JST = 9 * 3600e3, DAY = 86400e3, FIVE_HOURS = 5 * 3600e3, WEEK = 7 * DAY;

// ---------------------------------------------------------------- time

const two = (n) => String(n).padStart(2, '0');
const jst = (ms) => new Date(ms + JST);
const fromJst = (y, mo, d, h, mi) => Date.UTC(y, mo - 1, d, h, mi) - JST;
const clock = (ms) => `${two(jst(ms).getUTCHours())}:${two(jst(ms).getUTCMinutes())}`;
const monthDay = (ms) => `${jst(ms).getUTCMonth() + 1}/${jst(ms).getUTCDate()}`;
const dayClock = (ms) => `${monthDay(ms)} ${clock(ms)}`;

/** Returns epoch ms, or null. `ref` (ms) supplies the year / day that a short form omits. */
function parseTime(text, ref) {
  if (!text) return null;
  let m = /^(\d{1,2}):(\d\d)$/.exec(text);
  if (m) {
    const r = jst(ref);
    const at = fromJst(r.getUTCFullYear(), r.getUTCMonth() + 1, r.getUTCDate(), +m[1], +m[2]);
    return at >= ref ? at : at + DAY;
  }
  m = /^(\d{1,2})\/(\d{1,2}) (\d{1,2}):(\d\d)$/.exec(text);
  if (m) {
    const y = jst(ref).getUTCFullYear();
    const at = fromJst(y, +m[1], +m[2], +m[3], +m[4]);
    return at < ref - 183 * DAY ? fromJst(y + 1, +m[1], +m[2], +m[3], +m[4]) : at;
  }
  const iso = Date.parse(text);
  return Number.isNaN(iso) ? null : iso;
}

/** A bare "HH:mm" `now` is the latest such instant before the first fully dated time in the state. */
function parseNow(state) {
  const fallback = fromJst(2000, 1, 1, 0, 0);
  const m = /^(\d{1,2}):(\d\d)$/.exec(state.now ?? '');
  if (!m) return parseTime(state.now, fromJst(2026, 1, 1, 0, 0)) ?? fallback;
  const dated = Object.values(state.rings ?? {})
    .flatMap((r) => [r.sessionReset, r.weeklyReset, r.lockedUntil])
    .filter((t) => t && !/^\d{1,2}:\d\d$/.test(t))
    .map((t) => parseTime(t, fromJst(2026, 1, 1, 0, 0)))
    .filter((t) => t !== null);
  const anchor = dated.length ? Math.min(...dated) : fallback + DAY;
  const a = jst(anchor);
  const at = fromJst(a.getUTCFullYear(), a.getUTCMonth() + 1, a.getUTCDate(), +m[1], +m[2]);
  return at <= anchor ? at : at - DAY;
}

// ---------------------------------------------------------------- model

function model(def, raw, now) {
  const window = (kind, left, reset) => (Number.isFinite(left)
    ? { kind, left: Math.min(100, Math.max(0, left)), reset: parseTime(reset, now) } : null);
  const five = window('five', raw?.session, raw?.sessionReset);
  const week = window('week', raw?.weekly, raw?.weeklyReset);
  let block = null;
  const forced = parseTime(raw?.lockedUntil, now);
  if (forced !== null) {
    if (forced > now) {
      const weekly = (week && week.left < 0.5) || (!(five && five.left < 0.5) && forced - now > FIVE_HOURS);
      block = { kind: weekly ? 'week' : 'five', until: forced };
    }
  } else {
    for (const w of [five, week]) {
      if (!w || w.left >= 0.5 || (def.lockKinds && !def.lockKinds.includes(w.kind))) continue;
      if (w.reset !== null && w.reset <= now) continue;
      const until = w.reset ?? Infinity;
      if (!block || until > block.until) block = { kind: w.kind, until };
    }
  }
  const reveal = Number.isFinite(raw?.reveal) ? Math.min(1, Math.max(0, raw.reveal)) : 1;
  return {
    def, five, week, block, reveal, stale: !!raw?.stale,
    outer: five ?? week, inner: five ? week : null,
  };
}

/** Remaining % as a ring gauge draws it; everything else reads `w.left`. */
const shown = (m, w) => w.left * m.reveal;

/** A 5h lock greys only the 5h bar in the card and panel; a weekly lock greys both. */
const lockedOut = (m, w) => !!m.block && (m.block.kind === 'week' || w.kind !== 'week' || w.left < 0.5);

function tint(base, w) {
  if (!w) return base;
  return w.left < 20 ? COLOR.critical : w.left < 35 ? COLOR.warning : base;
}

function recoveryLines(until) {
  return until === Infinity ? ['解除', '不明'] : [monthDay(until), clock(until)];
}

function cardLine(block, now) {
  const label = block.kind === 'week' ? '週' : '5時間枠';
  if (block.until === Infinity) return `${label}の制限中・解除時刻不明`;
  const dated = block.kind === 'week' || block.until - now > DAY;
  return `${label}の制限中・${dated ? dayClock(block.until) : clock(block.until)}に復帰`;
}

/** Captions and markers for one window against an even spend (WeeklyPace in the app). */
function pace(m, w, rawNow) {
  const period = w.kind === 'five' ? FIVE_HOURS : WEEK;
  const now = Math.floor(rawNow / 60e3) * 60e3;
  const used = 100 - w.left;
  const known = w.reset !== null && w.reset > rawNow && w.reset - rawNow <= period + 120e3;
  const elapsed = known ? Math.min(100, Math.max(0, ((now - (w.reset - period)) / period) * 100)) : null;
  let reset = 'リセット 不明';
  if (known) {
    const total = Math.max(1, Math.floor(w.reset / 60e3) - Math.floor(now / 60e3));
    const d = Math.floor(total / 1440), h = Math.floor((total % 1440) / 60);
    reset = `あと${d > 0 ? `${d}日` : ''}${d > 0 || h > 0 ? `${h}時間` : ''}${total % 60}分で回復（${dayClock(w.reset)} JST）`;
  } else if (w.reset !== null) {
    reset = w.reset <= rawNow ? 'リセット 不明/要更新（時刻を過ぎました）'
      : w.kind === 'five' ? 'リセット 不明（5時間より先）' : 'リセット 不明（1週間より先）';
  }
  let text = 'リセット不明・均等ペース不明', over = false;
  if (known) {
    const delta = Math.round(used - elapsed);
    over = delta >= 3;
    text = delta >= 3 ? `均等より残り${delta}%少ない` : delta <= -3 ? `均等より残り${-delta}%多い` : 'ほぼ均等ペース';
  }
  const locked = lockedOut(m, w);
  let today = null, todayOver = false, box = null;
  if (known && w.kind === 'week') {
    const i = Math.min(6, Math.max(0, Math.floor((elapsed * 7) / 100 + 1e-9)));
    const target = Math.round(((i + 1) * 100) / 7);
    const left = target - Math.round(used);
    box = [100 - ((i + 1) * 100) / 7, 100 - (i * 100) / 7];
    todayOver = left < 0;
    today = locked ? '今日の目安：使用不可'
      : `今日の目安：残り${100 - target}%まで（${left < 0 ? `${-left}% 超過` : `あと ${left}%`}）`;
  }
  return {
    label: w.kind === 'five' ? '5時間枠' : '週の枠',
    value: `残り ${Math.round(w.left)}%`,
    left: w.left, slices: w.kind === 'five' ? 5 : 7,
    tick: known ? 100 - elapsed : null, box,
    text, over, reset, hasRecover: known, today, todayOver, locked,
  };
}

// ---------------------------------------------------------------- SVG primitives

const n = (v) => Math.round(v * 1000) / 1000;
const esc = (s) => String(s).replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;').replace(/"/g, '&quot;');

const CJK = /[\u3000-\u30ff\u4e00-\u9fff\uff00-\uffef]/;

/**
 * The macOS UI font sets Japanese at 0.92em (CoreText advances), and closes up the
 * character before "（". Reproduce that with per-run letter-spacing.
 */
function japanese(str) {
  let out = '', run = '', spacing = '';
  const flush = () => {
    if (run) out += spacing ? `<tspan letter-spacing="${spacing}">${esc(run)}</tspan>` : esc(run);
    run = '';
  };
  for (let i = 0; i < str.length; i++) {
    const next = !CJK.test(str[i]) ? '' : str[i + 1] === '（' ? '-0.21em' : '-0.08em';
    if (next !== spacing) { flush(); spacing = next; }
    run += str[i];
  }
  flush();
  return out;
}

function text(x, y, str, size, { weight = 400, color = COLOR.white, alpha = PRIMARY, anchor = 'start', squeeze = null, tracking = null, halo = null } = {}) {
  const fit = (squeeze ? ` textLength="${n(squeeze)}" lengthAdjust="spacingAndGlyphs"` : '')
    + (tracking ? ` letter-spacing="${tracking}"` : '')
    + (halo ? ` stroke="${halo}" stroke-width="${n(size * 0.3)}" stroke-linejoin="round" paint-order="stroke"` : '');
  return `<text x="${n(x)}" y="${n(y)}" font-size="${n(size)}" font-weight="${weight}" fill="${color}" fill-opacity="${n(alpha)}" text-anchor="${anchor}"${fit}>${japanese(String(str))}</text>`;
}

function rect(x, y, w, h, r, fill, alpha = 1, extra = '') {
  return `<rect x="${n(x)}" y="${n(y)}" width="${n(Math.max(0, w))}" height="${n(h)}" rx="${n(r)}" fill="${fill}" fill-opacity="${n(alpha)}" ${extra}/>`;
}

const capsule = (x, y, w, h, fill, alpha) => rect(x, y, w, h, Math.min(w, h) / 2, fill, alpha);

/** 230° gauge arc open at the bottom, drawn clockwise from 155°. */
function arc(cx, cy, r, fraction, width, color, alpha) {
  const f = Math.min(1, Math.max(0, fraction));
  if (f <= 0) return '';
  const at = (deg) => `${n(cx + r * Math.cos((deg * Math.PI) / 180))} ${n(cy + r * Math.sin((deg * Math.PI) / 180))}`;
  const sweep = 230 * f;
  return `<path d="M ${at(155)} A ${n(r)} ${n(r)} 0 ${sweep > 180 ? 1 : 0} 1 ${at(155 + sweep)}" fill="none" stroke="${color}" stroke-opacity="${n(alpha)}" stroke-width="${n(width)}" stroke-linecap="round"/>`;
}

/** Padlock sized like SF Symbols `lock.fill` at font size `s`, centred on (cx, cy). */
function lock(cx, cy, s, alpha, halo) {
  const w = 0.7 * s, h = 0.95 * s, body = 0.53 * s, sw = 0.1 * s, r = 0.2 * s;
  const top = cy - h / 2, bodyTop = cy + h / 2 - body;
  // Opt-in knockout: a background-coloured margin that interrupts whatever lies underneath.
  const under = halo ? `<g fill="${halo}" stroke="${halo}" stroke-linejoin="round">`
    + `<path d="M ${n(cx - r)} ${n(bodyTop)} V ${n(top + sw / 2 + r)} A ${n(r)} ${n(r)} 0 0 1 ${n(cx + r)} ${n(top + sw / 2 + r)} V ${n(bodyTop)}" fill="none" stroke-width="${n(sw + 0.2 * s)}"/>`
    + rect(cx - w / 2, bodyTop, w, body, 0.09 * s, halo, 1, `stroke-width="${n(0.2 * s)}"`) + '</g>' : '';
  return under + `<g opacity="${n(alpha)}">`
    + `<path d="M ${n(cx - r)} ${n(bodyTop)} V ${n(top + sw / 2 + r)} A ${n(r)} ${n(r)} 0 0 1 ${n(cx + r)} ${n(top + sw / 2 + r)} V ${n(bodyTop)}" fill="none" stroke="#fff" stroke-width="${n(sw)}"/>`
    + rect(cx - w / 2, bodyTop, w, body, 0.09 * s, '#fff') + '</g>';
}

// Monospaced bold digit advance per point of font size, measured with NSFont.
const ADVANCE = [[6, 0.7114], [7, 0.7041], [8, 0.6968], [9, 0.6899], [11, 0.6772], [13, 0.6655], [16, 0.6519], [18, 0.6459], [20, 0.6432], [22, 0.6468]];
function advance(size) {
  if (size <= ADVANCE[0][0]) return ADVANCE[0][1];
  for (let i = 1; i < ADVANCE.length; i++) {
    const [a, va] = ADVANCE[i - 1], [b, vb] = ADVANCE[i];
    if (size <= b) return va + ((vb - va) * (size - a)) / (b - a);
  }
  return ADVANCE[ADVANCE.length - 1][1];
}

// ---------------------------------------------------------------- ring bar (tab)

function barLayout(count, barZoom = 1, menuBarHeight = 37) {
  const zoom = Math.min(2.5, Math.max(0.6, barZoom));
  const usable = menuBarHeight - 1;
  const height = zoom <= 1 ? usable * (0.55 + (zoom - 0.75) * 0.8) : usable * 0.75 * zoom;
  const d = Math.max(8, height - 4);
  const width = Math.ceil(count * (d + 5) - 5 + 2 * height * 0.45);
  return { width, height, d, left: (width - (count * (d + 5) - 5)) / 2, top: (height - d) / 2 };
}

function tabGauge(m, d, highlighted, lockStyle, halo) {
  const blocked = !!m.block, c = d / 2;
  const outerW = Math.max(1.5, d * 0.095), innerW = Math.max(1.4, d * 0.08), gap = Math.max(0.7, d * 0.045);
  const showInner = !!m.inner && d >= 18, showGap = !!m.inner && d >= 12;
  const grok = m.def.id === 'grok';
  const color = grok ? COLOR.white : m.def.color;
  const colorAlpha = grok ? 0.88 : 1;
  const grey = SECONDARY * 0.45;
  const track = blocked ? [COLOR.white, grey] : grok ? [COLOR.white, PRIMARY * 0.16] : [color, 0.24];
  const paint = (w, alpha) => {
    const t = tint(m.def.color, w);
    return t === COLOR.grok ? [COLOR.white, 0.88 * alpha] : [t, (t === m.def.color ? colorAlpha : 1) * alpha];
  };
  let svg = rect(0, 0, d, d, 0, '#000', 0);
  const outerR = c - outerW / 2;
  svg += arc(c, c, outerR, 1, outerW, ...track);
  if (m.outer) svg += arc(c, c, outerR, shown(m, m.outer) / 100, outerW, ...(blocked ? [COLOR.white, grey] : paint(m.outer, 1)));
  if (showInner) {
    const innerR = c - (outerW + gap + innerW / 2);
    svg += arc(c, c, innerR, 1, innerW, COLOR.white, blocked ? SECONDARY * 0.2 : PRIMARY * 0.1);
    svg += arc(c, c, innerR, shown(m, m.inner) / 100, innerW, ...(blocked ? [COLOR.white, grey] : paint(m.inner, 0.8)));
  }
  const low = (w) => w.left < 20;
  let weeklyDigits = '';
  const timeOnly = blocked && lockStyle === 'time' && m.block.until !== Infinity;
  if (timeOnly) {
    // Opt-in (demo video): no date line, so the padlock and time stay readable on a phone.
    // The baseline matches the weekly digit of the neighbouring rings.
    svg += lock(c, c - d * 0.05, d * 0.34, 0.88);
    svg += text(c, d * 0.95, clock(m.block.until), d * 0.3, { weight: 700, alpha: 0.95, anchor: 'middle', tracking: '-0.02em' });
  } else if (blocked) {
    svg += lock(c, c - d * 0.2, d * 0.26, SECONDARY * 0.65, halo);
    const size = Math.max(5, d * 0.22);
    const [date, time] = recoveryLines(m.block.until);
    // SwiftUI rounds the line box up and keeps about 0.2em + 0.8pt below the baseline.
    const second = d - d * 0.03 - (0.2 * size + 0.8), pitch = Math.ceil(1.19 * size) - d * 0.05;
    svg += text(c, second - pitch, date, size, { weight: 600, alpha: SECONDARY, anchor: 'middle', halo });
    svg += text(c, second, time, size, { weight: 600, alpha: SECONDARY, anchor: 'middle', halo });
  } else {
    // Sized for the full value so the digits do not change size while the ring is revealed.
    const str = m.outer ? String(Math.round(m.outer.left)) : '?';
    const textWidth = Math.max(1, d - 2 * (showInner ? outerW + gap + innerW : outerW));
    const preferred = Math.max(6, d * (showInner ? 0.36 : showGap ? 0.38 : 0.42));
    const size = preferred * Math.min(1, textWidth / (str.length * advance(preferred) * preferred + 0.5));
    const centre = c - d * (showInner ? 0.06 : showGap ? 0.14 : 0.02);
    const style = !m.outer ? { alpha: SECONDARY } : low(m.outer) ? { color: COLOR.lowText, alpha: 1 } : {};
    svg += text(c, centre + 0.367 * size, m.outer ? Math.round(shown(m, m.outer)) : '?', size, { weight: 700, anchor: 'middle', tracking: '-0.02em', ...style });
    if (showGap) {
      const gapSize = Math.max(5.5, d * 0.27);
      const bottom = d + d * (showInner ? 0.03 : 0.12);
      weeklyDigits = text(c, bottom - (0.2 * gapSize + 0.8), Math.round(shown(m, m.inner)), gapSize, {
        weight: 700, anchor: 'middle', halo, ...(low(m.inner) ? { color: COLOR.lowText, alpha: 1 } : { alpha: SECONDARY }),
      });
    }
  }
  // With the knockout the digits are painted after the outline, so their margin interrupts it.
  if (!halo) svg += weeklyDigits;
  if (highlighted) {
    const w = Math.max(1, Math.max(2, d * 0.16) * 0.28);
    const stroke = blocked ? `stroke="#fff" stroke-opacity="${n(grey)}"` : `stroke="${m.def.color}" stroke-opacity="0.9"`;
    // With the large time the outline is open at the bottom like the gauge (230° from 155°), clear of the digits.
    const open = timeOnly ? ' pathLength="360" stroke-dasharray="230 130" stroke-dashoffset="-155" stroke-linecap="round"' : '';
    svg += `<circle cx="${n(c)}" cy="${n(c)}" r="${n(c - w / 2)}" fill="none" ${stroke} stroke-width="${n(w)}"${open} style="filter:drop-shadow(0 0 1.5px color-mix(in srgb, ${m.def.color} 50%, transparent))"/>`;
  }
  if (halo) svg += weeklyDigits;
  return svg;
}

// ---------------------------------------------------------------- shared pieces for card and panel

const PACE_BAR_LINE = 14, PACE_LEGEND = 13;

function paceBar(p, x, y, w, legend) {
  let svg = text(x, y + 12.3, p.label, 12, { alpha: SECONDARY })
    + text(x + w, y + 12.3, p.value, 13, { weight: 600, anchor: 'end' });
  // With an elapsed marker the app's marker views are h + 4 tall, which stretches the whole ZStack:
  // the capsules then draw 12pt into an 8pt slot with 2pt padding, while the slice lines stay 8pt.
  const inset = p.tick !== null ? 2 : 0;
  const by = y + 20 + inset, slot = 8;
  const h = p.tick !== null && !p.locked ? slot + 4 : slot;
  if (p.locked) {
    svg += capsule(x, by, w, h, COLOR.white, SECONDARY * 0.45);
  } else {
    let inner = rect(x, by, w, h, h / 2, COLOR.white, PRIMARY * 0.08);
    if (p.tick > 0) inner += capsule(x, by, Math.max(2, (w * p.tick) / 100), h, COLOR.white, PRIMARY * 0.1);
    if (p.left > 0) {
      const fill = p.tick === null ? [COLOR.white, SECONDARY * 0.85] : [p.over ? COLOR.warning : COLOR.antigravity, 0.85];
      inner += capsule(x, by, Math.max(2, (w * p.left) / 100), h, ...fill);
    }
    if (p.tick !== null) {
      for (let k = 1; k < p.slices; k++) inner += rect(x + (w * k) / p.slices - 0.5, by + (h - slot) / 2, 1, slot, 0, COLOR.white, PRIMARY * 0.3);
    }
    svg += `<g style="clip-path:inset(0 round ${n(h / 2)}px) fill-box">${inner}</g>`;
    if (p.box) {
      const bx = x + (w * p.box[0]) / 100, bw = (w * (p.box[1] - p.box[0])) / 100;
      svg += rect(bx, by, bw, h, 3, 'none', 1, 'stroke="#000" stroke-opacity="0.45" stroke-width="3"');
      svg += rect(bx, by, bw, h, 3, 'none', 1, 'stroke="#fff" stroke-width="1.5"');
    }
    if (p.tick !== null) {
      svg += rect(x + Math.min(Math.max((w * p.tick) / 100 - 0.75, 0), w - 1.5), by, 1.5, h, 0, COLOR.white, PRIMARY * 0.85);
    }
  }
  let cy = y + 20 + slot + 2 * inset + 4;
  const caption = (str, style) => {
    svg += text(x, cy + 11.1, str, 11, style);
    cy += PACE_BAR_LINE + 2;
  };
  const warn = { color: COLOR.warning, alpha: 1 };
  caption(p.text, p.over && !p.locked ? warn : { alpha: SECONDARY });
  caption(p.reset, p.hasRecover ? {} : { alpha: SECONDARY });
  if (p.today) caption(p.today, p.todayOver && !p.locked ? warn : {});
  cy -= 2;
  if (legend) {
    cy += 2;
    svg += text(x, cy + 10.3, '← 残りは右から減る／今日の枠も右→左へ', 10, { alpha: TERTIARY });
    cy += PACE_LEGEND;
  }
  return { svg, height: cy - y };
}

const windowsOf = (m) => [m.five, m.week].filter(Boolean);

// ---------------------------------------------------------------- detail card

function card(m, now) {
  const W = 280, x = 14, w = W - 28;
  let y = 12;
  let svg = text(x, y + 12.8, `${m.def.ringName} の詳細`, 13, { weight: 600 });
  svg += capsule(W - 14 - 58.3, y + 0.6, 58.3, 17, COLOR.white, PRIMARY * 0.08);
  svg += text(W - 14 - 58.3 / 2, y + 12.8, '詳細・残り', 10, { weight: 500, alpha: SECONDARY, anchor: 'middle' });
  y += 18;
  if (m.block) {
    y += 3;
    svg += lock(x + 4.2, y + 7, 11, SECONDARY) + text(x + 14.7, y + 11.1, cardLine(m.block, now), 11, { alpha: SECONDARY });
    y += 14;
  }
  const windows = windowsOf(m);
  windows.forEach((win, i) => {
    y += 12;
    const bar = paceBar(pace(m, win, now), x, y, w, i === windows.length - 1);
    svg += bar.svg;
    y += bar.height;
  });
  y += 12;
  svg += text(x, y + 10.3, '切替：パネル上部の［表示］［基準］／タブを右クリック', 10, { alpha: TERTIARY });
  y += 13 + 12;
  return { width: W, height: y, svg };
}

// ---------------------------------------------------------------- panel

function panelGauge(m) {
  const size = 60, c = 30, outerW = 5.5, innerW = 3, gap = 2.2;
  const blocked = !!m.block;
  const outerLocked = m.outer ? lockedOut(m, m.outer) : blocked;
  const grey = SECONDARY * 0.45;
  const grok = m.def.id === 'grok';
  const paint = (w, alpha) => {
    const t = tint(m.def.color, w);
    return t === COLOR.grok ? [COLOR.white, 0.88 * alpha] : [t, alpha];
  };
  const track = outerLocked ? [COLOR.white, grey] : grok ? [COLOR.white, 0.88 * 0.2] : [m.def.color, 0.2];
  let svg = rect(0, 0, size, size, 0, '#000', 0) + arc(c, c, c - outerW / 2, 1, outerW, ...track);
  if (m.outer) svg += arc(c, c, c - outerW / 2, shown(m, m.outer) / 100, outerW, ...(outerLocked ? [COLOR.white, grey] : paint(m.outer, 1)));
  if (m.inner) {
    const r = c - (outerW + gap + innerW / 2);
    svg += arc(c, c, r, 1, innerW, COLOR.white, 0.08);
    svg += arc(c, c, r, shown(m, m.inner) / 100, innerW, ...(lockedOut(m, m.inner) ? [COLOR.white, grey] : paint(m.inner, 0.62)));
  }
  if (blocked) {
    svg += lock(c, c - size * 0.03, size * 0.28, SECONDARY);
    const [date, time] = recoveryLines(m.block.until);
    svg += text(c, size + size * 0.04 - 2 - 10, date, 9, { weight: 600, alpha: SECONDARY, anchor: 'middle' });
    svg += text(c, size + size * 0.04 - 2, time, 9, { weight: 600, alpha: SECONDARY, anchor: 'middle' });
  } else {
    const low = m.outer && m.outer.left < 20;
    svg += text(c, c - size * 0.03 + 0.367 * size * 0.31, m.outer ? Math.round(shown(m, m.outer)) : '–', size * 0.31, {
      weight: 600, anchor: 'middle', ...(low ? { color: COLOR.lowText, alpha: 1 } : {}),
    });
    if (m.inner) svg += text(c, size - 1.6, `週${Math.round(shown(m, m.inner))}`, 10.5, { weight: 600, alpha: SECONDARY, anchor: 'middle' });
  }
  return svg;
}

let measureContext;
/** Tail truncation with an ellipsis, like lineLimit(1) in a fixed-width column. */
function truncate(str, size, width) {
  measureContext ??= document.createElement('canvas').getContext('2d');
  measureContext.font = `${size}px ${FONT}`;
  if (measureContext.measureText(str).width <= width) return str;
  let cut = str;
  while (cut && measureContext.measureText(`${cut}…`).width > width) cut = cut.slice(0, -1);
  return `${cut}…`;
}

function compactSpan(ms) {
  const total = Math.max(0, Math.floor(ms / 60e3));
  const d = Math.floor(total / 1440), h = Math.floor((total % 1440) / 60), mi = total % 60;
  return d > 0 ? `${d}d${h}h` : h > 0 ? `${h}h${mi}m` : `${mi}m`;
}

/** One provider row. Returns its content as [svg, height] with the content column starting at (0, 0). */
function rowContent(m, style, now, width) {
  let svg = '';
  const nameX = m.block ? 14 : 0;
  if (m.block) svg += lock(4.2, 8, 11, SECONDARY);
  svg += text(nameX, 12.6, m.def.rowName, 13, { weight: 600 });
  let y = 16;
  const windows = windowsOf(m);
  if (style === 'detail' && windows.length) {
    y += 2 + 4;
    windows.forEach((win, i) => {
      if (i) y += 10;
      const bar = paceBar(pace(m, win, now), 0, y, width, false);
      svg += bar.svg;
      y += bar.height;
    });
  } else if (windows.length) {
    const barW = width - (12 + 56 + 70 + 84) - 32, barX = 84, valueX = barX + barW + 8 + 70, resetX = valueX + 8;
    const line = (label, win, outer) => {
      y += 2;
      const h = win ? 16 : 14, mid = y + h / 2;
      svg += text(20, mid + 4.3, label, 12, { alpha: SECONDARY });
      if (!win) {
        svg += text(barX, mid + 4, '枠なし', 11, { alpha: TERTIARY });
      } else {
        const color = m.def.id === 'grok' ? '#E0E0E0' : m.def.color;
        svg += `<circle cx="6" cy="${n(mid)}" r="${outer ? 3.5 : 3.1}" fill="none" stroke="${color}" stroke-opacity="${outer ? 1 : 0.6}" stroke-width="${outer ? 3 : 1.8}"/>`;
        const locked = lockedOut(m, win);
        if (locked) {
          svg += capsule(barX, mid - 2.5, barW, 5, COLOR.white, SECONDARY * 0.45);
        } else {
          svg += capsule(barX, mid - 2.5, barW, 5, COLOR.white, 0.1);
          const t = tint(m.def.color, win);
          if (win.left > 0) svg += capsule(barX, mid - 2.5, Math.max(2, (barW * win.left) / 100), 5, t === COLOR.grok ? '#E0E0E0' : t, 1);
        }
        const value = locked ? { alpha: SECONDARY } : win.left < 20 ? { color: COLOR.lowText, alpha: 1 } : {};
        svg += text(valueX, mid + 4.7, `残り ${Math.round(win.left)}%`, 13, { weight: 600, anchor: 'end', ...value });
        const reset = win.reset === null ? '' : `${dayClock(win.reset)} (${compactSpan(win.reset - now)})`;
        svg += text(resetX, mid + 4, truncate(reset, 11, 84), 11, { alpha: TERTIARY });
      }
      y += h;
    };
    if (m.five) line('5h', m.five, true); else line('5h', null, false);
    if (m.week) line('週', m.week, !m.five);
  }
  if (m.block) {
    y += 2;
    svg += text(0, y + 11.1, cardLine(m.block, now), 11, { weight: 600, alpha: SECONDARY });
    y += 14;
  }
  return [svg, y];
}

const ICON = (body) => `<g fill="none" stroke="#fff" stroke-width="1.2" stroke-linecap="round" stroke-linejoin="round" opacity="${SECONDARY}">${body}</g>`;

function panelHeader(state, now, legend) {
  const style = state.style ?? 'detail';
  const updated = parseTime(state.updatedAt, now) ?? now;
  let svg = text(16, 31, '残り使用量', 15, { weight: 600 });
  svg += text(302, 30.6, `更新 ${clock(updated)}`, 14, { alpha: SECONDARY, anchor: 'end' });
  svg += text(354, 30.6, '100%', 14, { alpha: SECONDARY, anchor: 'middle' });
  const teeth = Array.from({ length: 8 }, (_, i) => {
    const a = (i * Math.PI) / 4;
    return `M ${n(455 + 5 * Math.cos(a))} ${n(25.5 + 5 * Math.sin(a))} L ${n(455 + 6.8 * Math.cos(a))} ${n(25.5 + 6.8 * Math.sin(a))}`;
  }).join(' ');
  const rays = Array.from({ length: 8 }, (_, i) => {
    const a = (i * Math.PI) / 4;
    return `M ${n(411.7 + 4.8 * Math.cos(a))} ${n(25.5 + 4.8 * Math.sin(a))} L ${n(411.7 + 6.6 * Math.cos(a))} ${n(25.5 + 6.6 * Math.sin(a))}`;
  }).join(' ');
  svg += ICON(`<path d="M 312 25.5 H 323 M 384 25.5 H 395.5 M 389.75 19.75 V 31.25"/>`
    + `<circle cx="411.7" cy="25.5" r="2.8"/><path d="${rays}"/>`
    + `<rect x="428.5" y="19" width="10" height="13" rx="2"/>`
    + `<circle cx="455" cy="25.5" r="5"/><circle cx="455" cy="25.5" r="1.9"/><path d="${teeth}"/>`);
  const segmented = (x, width, split, labels, selected) => rect(x, 45.3, width, 19.6, 6, COLOR.white, 0.08)
    + rect(selected ? x + split : x, 45.3, selected ? width - split : split, 19.6, 6, COLOR.white, 0.196)
    + text(x + split / 2, 59.1, labels[0], 11, { alpha: 1, anchor: 'middle' })
    + text(x + split + (width - split) / 2, 59.1, labels[1], 11, { alpha: 1, anchor: 'middle' });
  svg += segmented(20, 122, 61.2, ['シンプル', '詳細'], style === 'detail');
  svg += segmented(152, 101.2, 50.8, ['残り', '使用量'], false);
  svg += `<g fill="none" stroke="#fff" stroke-opacity="${PRIMARY}" stroke-width="1.3" stroke-linecap="round" stroke-linejoin="round">`
    + '<path d="M 266.5 55 Q 274 45.8 281.5 55 Q 274 64.2 266.5 55 Z"/><circle cx="274" cy="55" r="2.3"/><path d="M 329 53.6 L 332 56.6 L 335 53.6"/></g>';
  svg += text(289.5, 59.3, 'リング', 12.5, { weight: 500 });
  if (legend) svg += text(365.6, 58, '← 残りは右から減る／今日…', 8, { alpha: TERTIARY, squeeze: 97.7 });
  return svg;
}

function panel(state, models, now, legend) {
  const style = state.style ?? 'detail';
  let y = 79, svg = panelHeader(state, now, legend);
  const rows = models.map((m, i) => {
    if (i) y += 6;
    const [content, contentHeight] = rowContent(m, style, now, 356);
    const h = Math.max(60, contentHeight) + 16;
    const back = rect(16, y, 448, h, 10, COLOR.white, PRIMARY * 0.085,
      `stroke="#fff" stroke-opacity="${n(PRIMARY * 0.12)}" stroke-width="0.5" style="filter:drop-shadow(0 1px 2px rgba(0,0,0,.22))"`);
    const row = {
      back, content: `<g transform="translate(98 ${n(y + (h - contentHeight) / 2)})">${content}</g>`,
      gauge: panelGauge(m), x: 26, y: y + (h - 60) / 2,
    };
    y += h;
    return row;
  });
  return { width: 480, height: y + 16, header: svg, rows };
}

// ---------------------------------------------------------------- DOM

const SVG = 'http://www.w3.org/2000/svg';

function mount(el, kind, scale) {
  const root = el.ownerDocument.createElement('div');
  root.className = `ur ur-${kind}`;
  root.style.setProperty('--ur-scale', String(scale));
  const svg = el.ownerDocument.createElementNS(SVG, 'svg');
  svg.setAttribute('role', 'img');
  svg.setAttribute('aria-label', `UsageRings ${kind}`);
  svg.style.fontFamily = FONT;
  root.appendChild(svg);
  el.appendChild(root);
  const size = (width, height) => {
    root.style.width = `${n(width * scale)}px`;
    root.style.height = `${n(height * scale)}px`;
    svg.setAttribute('width', n(width * scale));
    svg.setAttribute('height', n(height * scale));
    svg.setAttribute('viewBox', `0 0 ${n(width)} ${n(height)}`);
  };
  const group = (parent = svg) => parent.appendChild(el.ownerDocument.createElementNS(SVG, 'g'));
  return { root, svg, size, group };
}

const select = (providers) => (providers ? RINGS.filter((r) => providers.includes(r.id)) : RINGS);

/**
 * The collapsed ring bar. `lockStyle: 'time'` draws a locked ring as a large padlock and time only
 * (not the app's look); it falls back to the default when the unlock time is unknown.
 * `knockout` (a background colour, off by default) interrupts arcs and outlines around the lock, its
 * date and time, and the weekly digits.
 */
export function createBar(el, { providers, scale = 1, barZoom = 1, menuBarHeight = 37, lockStyle, knockout = null } = {}) {
  const defs = select(providers);
  const layout = barLayout(defs.length, barZoom, menuBarHeight);
  const dom = mount(el, 'bar', scale);
  dom.size(layout.width, layout.height);
  const rings = new Map(defs.map((def, i) => {
    const g = dom.group();
    g.dataset.urRing = def.id;
    g.setAttribute('transform', `translate(${n(layout.left + i * (layout.d + 5))} ${n(layout.top)})`);
    return [def.id, g];
  }));
  return {
    update(state) {
      const now = parseNow(state);
      for (const def of defs) {
        const g = rings.get(def.id);
        const m = model(def, state.rings?.[def.id], now);
        g.setAttribute('opacity', m.stale ? '0.55' : '1');
        g.innerHTML = tabGauge(m, layout.d, state.highlight === def.id, lockStyle, knockout);
      }
    },
    ringEl: (id) => rings.get(id) ?? null,
    destroy: () => dom.root.remove(),
  };
}

/** The hover card of one ring. Place it 6pt (6 × scale px) below the ring, centred on it. */
export function createDetailCard(el, { id = 'claude', scale = 1 } = {}) {
  const dom = mount(el, 'card', scale);
  const body = dom.group();
  return {
    update(state) {
      const now = parseNow(state);
      const def = RINGS.find((r) => r.id === (state.card ?? id)) ?? RINGS[0];
      const out = card(model(def, state.rings?.[def.id], now), now);
      dom.size(out.width, out.height);
      body.dataset.urRing = def.id;
      body.innerHTML = out.svg;
    },
    ringEl: () => null,
    destroy: () => dom.root.remove(),
  };
}

/** The 残り使用量 panel. Header controls are drawn, not interactive. */
export function createPanel(el, { providers, scale = 1, headerLegend = true } = {}) {
  const defs = select(providers);
  const dom = mount(el, 'panel', scale);
  const header = dom.group();
  const rows = new Map(defs.map((def) => {
    const g = dom.group();
    g.dataset.row = def.id;
    const back = dom.group(g), gauge = dom.group(g), content = dom.group(g);
    gauge.dataset.urRing = def.id;
    return [def.id, { back, gauge, content }];
  }));
  return {
    update(state) {
      const now = parseNow(state);
      const out = panel(state, defs.map((def) => model(def, state.rings?.[def.id], now)), now, headerLegend);
      dom.size(out.width, out.height);
      header.innerHTML = out.header;
      defs.forEach((def, i) => {
        const node = rows.get(def.id), row = out.rows[i];
        node.back.innerHTML = row.back;
        node.gauge.setAttribute('transform', `translate(${n(row.x)} ${n(row.y)})`);
        node.gauge.setAttribute('opacity', state.rings?.[def.id]?.stale ? '0.55' : '1');
        node.gauge.innerHTML = row.gauge;
        node.content.innerHTML = row.content;
      });
    },
    ringEl: (id) => rows.get(id)?.gauge ?? null,
    destroy: () => dom.root.remove(),
  };
}
