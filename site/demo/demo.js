import { createBar, createDetailCard, ringDigits } from '../usage-rings.js';

const SCALE = 3.6;
const DAY_ISO = '2026-05-12';
const RESET_BEFORE = `${DAY_ISO}T13:46:00+09:00`;
const RESET_AFTER = `${DAY_ISO}T18:46:00+09:00`;
const WEEKLY_RESET = '2026-05-15T18:00:00+09:00';
const CLAUDE_WEEKLY = 62;

// Card natural heights in macOS pt (unlocked vs locked with 17pt lock banner)
const CARD_WIDTH_PT = 280;
const CARD_UNLOCKED_H_PT = 254;
const CARD_LOCKED_H_PT = 271;
const LOCK_BANNER_SHIFT_PT = CARD_LOCKED_H_PT - CARD_UNLOCKED_H_PT;

// Synthetic static values for the other 6 rings (never changed during the 15s demo).
// Grok has only a weekly window (no 5h session window).
const STATIC_RINGS = Object.freeze({
  codex: { session: 78, weekly: 64 },
  grok: { weekly: 68, weeklyReset: '2026-05-16T09:00:00+09:00' },
  glm: { session: 92, weekly: 81 },
  'antigravity-gemini': { session: 68, weekly: 55 },
  'antigravity-claude': { session: 54, weekly: 72 },
  gemini: { session: 84, weekly: 79 },
});

const clamp = (v, lo, hi) => Math.min(hi, Math.max(lo, v));
const smoothstep = (x) => {
  const t = clamp(x, 0, 1);
  return t * t * (3 - 2 * t);
};
const easeInOutSine = (x) => {
  const t = clamp(x, 0, 1);
  return 0.5 - 0.5 * Math.cos(Math.PI * t);
};
// Gentle ease-in-out for recovery refill (keeps every 60fps frame visibly advancing)
const refillEase = (x) => {
  const t = clamp(x, 0, 1);
  return 0.85 * t + 0.15 * easeInOutSine(t);
};
const roundSvg = (v) => Math.round(v * 1000) / 1000;

// Exact timestamp when fast-forward ticks 13:36 -> 13:37 ("あと10分" -> "あと9分")
const TICK_10_TO_9_T = 8.5 + (5 * 2.4) / 14;
// Absorb the 2->1 digit width delta over 6 transitions (f562..f567) by sliding only the suffix left
const SUFFIX_SLIDE_DUR = 5.5 / 60;

function gaugeArcPath(cx, cy, r, fraction) {
  const f = clamp(fraction, 0, 1);
  if (f <= 0) return '';
  const at = (deg) => `${roundSvg(cx + r * Math.cos((deg * Math.PI) / 180))} ${roundSvg(cy + r * Math.sin((deg * Math.PI) / 180))}`;
  const sweep = 230 * f;
  return `M ${at(155)} A ${roundSvg(r)} ${roundSvg(r)} 0 ${sweep > 180 ? 1 : 0} 1 ${at(155 + sweep)}`;
}

function isoAtMinute(hour, minute) {
  const hh = String(hour).padStart(2, '0');
  const mm = String(minute).padStart(2, '0');
  return `${DAY_ISO}T${hh}:${mm}:00+09:00`;
}

function makeState({ nowIso, session, sessionReset }) {
  return {
    now: nowIso,
    highlight: 'claude',
    card: 'claude',
    rings: {
      ...STATIC_RINGS,
      claude: {
        session,
        weekly: CLAUDE_WEEKLY,
        sessionReset,
        weeklyReset: WEEKLY_RESET,
      },
    },
  };
}

/**
 * Deterministic single-state timeline over t in [0, 15].
 * No full-bar or full-card crossfade is ever used: every frame renders one clean state.
 *
 * 0.00 - 1.50s : Claude 5h 14% -> 10%, clock 13:29, reset 13:46 (17m left)
 * 1.50 - 4.96s : Claude 5h 10% -> 0.6% (1%), clock 13:29 -> 13:30 (2.00s) -> 13:31 (3.60s);
 *                clock ticks sit inside stable rounding bands so pace text & signed delta never reverse.
 *                Ring digits fade out cleanly over 4.88..4.96s while bar & card both show 1%.
 * 4.96 - 5.20s : Lock transition (0.24s) — bar & card switch to 0% / locked together at 4.96s (13:31, 15m left):
 *                - Card: body & bottom edge smoothly slide down +17pt (4.96..5.10s),
 *                  then lock banner fades into the cleared space (5.10..5.20s).
 *                - Ring: old digits are already cleared at 4.96s; padlock+time fade in (4.96..5.12s).
 * 5.20 - 8.50s : Static hold on locked state (3.30s), clock 13:31 ("均等より残り5%少ない")
 * 8.50 - 10.80s: Clock fast-forwards evenly 1 min/step from 13:31 -> 13:45 (cadence 2.40/14 s)
 * 10.80 - 11.10s: Unlock transition (0.30s):
 *                - 10.80..10.90s: lock banner and ring padlock+time fade out completely first (clock 13:45).
 *                - 10.90s: clock reaches 13:46 and reset switches immediately to 18:46 (no unknown reset).
 *                - 10.90..11.10s: body & bottom edge smoothly slide back up -17pt; ring digits fade in.
 * 10.90 - 12.50s: Recovered 100% state (green bar, "ほぼ均等ペース", brand orange ring, 18:46 reset)
 *                with only bar length, "残り○%" label, ring outer arc and ring 5h digit animating 1 -> 100.
 *                Weekly stays fixed at 62%.
 * 12.50 - 15.00s: Static hold at 100% (2.50s)
 */
export function evaluateTimeline(rawT) {
  const t = clamp(Number.isFinite(rawT) ? rawT : 0, 0, 15);

  // 1. Depletion phase (0.00 .. 4.96s)
  if (t < 4.96) {
    let clockMin = 29;
    if (t >= 3.6) clockMin = 31;
    else if (t >= 2.0) clockMin = 30;

    let session;
    if (t <= 1.5) {
      session = 14 - (4 * t) / 1.5;
    } else {
      const p = (t - 1.5) / (4.96 - 1.5);
      session = 10 - 9.4 * p;
    }

    // Fade out unlocked ring digits cleanly right before switching to locked at 4.96s
    const ringInnerAlpha = t >= 4.88 ? 1 - smoothstep((t - 4.88) / 0.08) : 1;

    const nowIso = isoAtMinute(13, clockMin);
    const state = makeState({ nowIso, session, sessionReset: RESET_BEFORE });
    return {
      clockText: `13:${String(clockMin).padStart(2, '0')}`,
      barState: state,
      cardState: state,
      cardIsLocked: false,
      cardAnimHeightPt: CARD_UNLOCKED_H_PT,
      cardBodyDyPt: 0,
      cardLockBannerAlpha: 0,
      cardLockedBarAlpha: null,
      refillPct: null,
      claudeRingInnerAlpha: ringInnerAlpha,
    };
  }

  // 2. Lock transition (4.96 .. 5.20s): bar and card both enter locked state (0%) together at 13:31
  if (t < 5.2) {
    const nowIso = isoAtMinute(13, 31);
    const expandP = smoothstep((t - 4.96) / 0.14); // 4.96 .. 5.10s
    const bannerAlpha = smoothstep((t - 5.1) / 0.1); // 5.10 .. 5.20s
    const ringInnerAlpha = smoothstep((t - 4.96) / 0.16); // 4.96 .. 5.12s

    const lockedState = makeState({ nowIso, session: 0, sessionReset: RESET_BEFORE });

    // Smoothly brighten the 5h locked bar from empty track (~0.068) to locked grey (~0.247)
    const lockedBarAlpha = 0.068 + (0.247 - 0.068) * expandP;

    return {
      clockText: '13:31',
      barState: lockedState,
      cardState: lockedState,
      cardIsLocked: true,
      cardAnimHeightPt: CARD_UNLOCKED_H_PT + LOCK_BANNER_SHIFT_PT * expandP,
      cardBodyDyPt: -LOCK_BANNER_SHIFT_PT * (1 - expandP),
      cardLockBannerAlpha: bannerAlpha,
      cardLockedBarAlpha: lockedBarAlpha,
      refillPct: null,
      claudeRingInnerAlpha: ringInnerAlpha,
    };
  }

  // 3. Locked hold (5.20 .. 8.50s) and even 1-min clock fast-forward (8.50 .. 10.80s: 13:31 -> 13:45)
  if (t < 10.8) {
    let clockMin = 31;
    if (t >= 8.5) {
      // 14 equal intervals across 8.50..10.90s so 13:32..13:45 and 13:46 share one uniform cadence
      const stepIdx = Math.min(14, 1 + Math.floor(((t - 8.5) / 2.4) * 14));
      clockMin = 31 + stepIdx;
    }

    const nowIso = isoAtMinute(13, clockMin);
    const state = makeState({ nowIso, session: 0, sessionReset: RESET_BEFORE });

    // Swap "10" -> "9" in 1 frame at TICK_10_TO_9_T; slide only the trailing "分で回復（…）"
    // left over 6 frames (opacity stays 1) to absorb the 1-digit width difference without overlap.
    let cardFiveSuffixSlideFrac = 0;
    if (t >= TICK_10_TO_9_T && t < TICK_10_TO_9_T + SUFFIX_SLIDE_DUR) {
      const p = (t - TICK_10_TO_9_T) / SUFFIX_SLIDE_DUR;
      cardFiveSuffixSlideFrac = 1 - p;
    }

    return {
      clockText: `13:${String(clockMin).padStart(2, '0')}`,
      barState: state,
      cardState: state,
      cardIsLocked: true,
      cardAnimHeightPt: CARD_LOCKED_H_PT,
      cardBodyDyPt: 0,
      cardLockBannerAlpha: 1,
      cardLockedBarAlpha: null,
      cardFiveSuffixSlideFrac,
      refillPct: null,
      claudeRingInnerAlpha: 1,
    };
  }

  // 4a. Unlock phase 1 (10.80 .. 10.90s): fade out lock banner & ring padlock/time first (clock 13:45)
  if (t < 10.9) {
    const fadeOutP = smoothstep((t - 10.8) / 0.1);
    const keepAlpha = 1 - fadeOutP;
    const nowIso = isoAtMinute(13, 45);
    const state = makeState({ nowIso, session: 0, sessionReset: RESET_BEFORE });
    // Smoothly dim locked bar from 0.247 toward unlocked empty track (~0.147) so 10.90s matches cleanly
    const lockedBarAlpha = 0.247 - (0.247 - 0.147) * fadeOutP;

    return {
      clockText: '13:45',
      barState: state,
      cardState: state,
      cardIsLocked: true,
      cardAnimHeightPt: CARD_LOCKED_H_PT,
      cardBodyDyPt: 0,
      cardLockBannerAlpha: keepAlpha,
      cardLockedBarAlpha: lockedBarAlpha,
      refillPct: null,
      claudeRingInnerAlpha: keepAlpha,
    };
  }

  // 4b & 5. Unlock phase 2 (10.90 .. 11.10s), refill (10.90 .. 12.50s), final hold (12.50 .. 15.00s).
  // Render the genuine recovered 100% state (green bar, "ほぼ均等ペース", brand orange ring, 18:46 reset)
  // and animate only the 5h fill length, "残り○%" number, and ring outer arc & digit from 1 -> 100.
  const nowRecovered = isoAtMinute(13, 46);
  const state = makeState({
    nowIso: nowRecovered,
    session: 100,
    sessionReset: RESET_AFTER,
  });

  const refillPct = t < 12.5 ? 1 + 99 * refillEase((t - 10.9) / 1.6) : null;

  // Slide card body up & shrink bottom edge after lock banner is already gone (10.90 .. 11.10s)
  const collapseP = t < 11.1 ? smoothstep((t - 10.9) / 0.2) : 1;
  const cardAnimHeightPt = CARD_LOCKED_H_PT - LOCK_BANNER_SHIFT_PT * collapseP;
  const cardBodyDyPt = LOCK_BANNER_SHIFT_PT * (1 - collapseP);

  // Fade in unlocked ring digits after padlock+time already cleared (10.90 .. 11.04s)
  const ringInnerAlpha = t < 11.04 ? smoothstep((t - 10.9) / 0.14) : 1;

  return {
    clockText: '13:46',
    barState: state,
    cardState: state,
    cardIsLocked: false,
    cardAnimHeightPt,
    cardBodyDyPt,
    cardLockBannerAlpha: 0,
    cardLockedBarAlpha: null,
    refillPct,
    claudeRingInnerAlpha: ringInnerAlpha,
  };
}

// Mount single instances of bar and detail card (no overlay layers)
const clockEl = document.getElementById('clock');
const barSlotEl = document.getElementById('bar-slot');
const cardSlotEl = document.getElementById('card-slot');
const cursorEl = document.getElementById('cursor');
const stageEl = document.getElementById('stage');

// barZoom 1.3 makes the bar 280pt wide, the same as the card.
const bar = createBar(barSlotEl, { scale: SCALE, barZoom: 1.3, lockStyle: 'time' });
const card = createDetailCard(cardSlotEl, { id: 'claude', scale: SCALE });

let cursorPlaced = false;
let cachedTenToNineDeltaPt = null;

function measureTenToNineDeltaPt(resetTextEl, suffixIdx) {
  if (cachedTenToNineDeltaPt !== null) return cachedTenToNineDeltaPt;
  const baseX = resetTextEl.getStartPositionOfChar(suffixIdx).x;
  const clone = resetTextEl.cloneNode(true);
  clone.setAttribute('visibility', 'hidden');
  for (const node of clone.childNodes) {
    if (node.nodeType === Node.TEXT_NODE && node.nodeValue === '9') {
      node.nodeValue = '10';
      break;
    }
  }
  resetTextEl.parentNode.appendChild(clone);
  const tenX = clone.getStartPositionOfChar(suffixIdx + 1).x;
  clone.remove();
  cachedTenToNineDeltaPt = Math.max(0, tenX - baseX);
  return cachedTenToNineDeltaPt;
}

function placeCursorOnClaudeRim() {
  const claudeRing = bar.ringEl('claude');
  if (!claudeRing) return;
  const stageRect = stageEl.getBoundingClientRect();
  // The transparent hit rect is the exact ring square; the group box also includes text line boxes.
  const ringRect = claudeRing.querySelector('rect').getBoundingClientRect();
  // Arrow tip inside the SVG viewBox is at (5.5, 3.2) out of 32x32
  const tipOffsetX = (5.5 / 32) * 54;
  const tipOffsetY = (3.2 / 32) * 54;
  // Tip just under the Claude ring, right of centre: the arrow extends down and right from the tip,
  // so it stays below every digit, lock time and padlock.
  const targetX = ringRect.left - stageRect.left + ringRect.width * 0.78;
  const targetY = ringRect.top - stageRect.top + ringRect.height * 1.04;
  cursorEl.style.transform = `translate(${(targetX - tipOffsetX).toFixed(2)}px, ${(targetY - tipOffsetY).toFixed(2)}px)`;
  cursorPlaced = true;
}

function applyClaudeRingInnerAlpha(alpha) {
  if (alpha >= 0.9999) return;
  const claudeRing = bar.ringEl('claude');
  if (!claudeRing) return;
  const aStr = alpha.toFixed(4);
  for (const child of claudeRing.children) {
    const tag = child.tagName.toLowerCase();
    // Fade only inner center glyphs (digits when unlocked, padlock group + date/time when locked)
    if (tag === 'text' || tag === 'g') {
      if (tag === 'g') {
        const baseOp = parseFloat(child.getAttribute('opacity') ?? '1');
        child.setAttribute('opacity', (baseOp * alpha).toFixed(4));
      } else {
        child.setAttribute('opacity', aStr);
      }
    }
  }
}

function applyClaudeRingRefill(refillPct) {
  if (refillPct === null) return;
  const claudeRing = bar.ringEl('claude');
  if (!claudeRing) return;

  // Read natural ring diameter from the transparent hit-rect (first rect child)
  const hitRect = claudeRing.querySelector('rect');
  const d = hitRect ? parseFloat(hitRect.getAttribute('width')) : 23;
  const c = d / 2;
  const outerW = Math.max(1.5, d * 0.095);
  const outerR = c - outerW / 2;

  // Update only the outer 5h arc path (stroke-opacity="1") and the first (5h) text glyph, resized
  // for the digits now shown (only "100" is smaller); inner weekly arc and weekly digit stay untouched at 62%.
  const paths = claudeRing.querySelectorAll('path');
  for (const p of paths) {
    if (p.getAttribute('stroke-opacity') === '1') {
      p.setAttribute('d', gaugeArcPath(c, c, outerR, refillPct / 100));
      break;
    }
  }
  const firstText = claudeRing.querySelector('text');
  if (firstText) {
    const str = String(Math.round(refillPct));
    const { size, y } = ringDigits(d, str, true);
    firstText.textContent = str;
    firstText.setAttribute('font-size', roundSvg(size));
    firstText.setAttribute('y', roundSvg(y));
  }
}

function applyCardGeometryAndStyles(frame) {
  const root = cardSlotEl.firstElementChild;
  if (!root) return;
  const svg = root.querySelector('svg');
  const bodyGroup = svg?.firstElementChild;
  if (!svg || !bodyGroup) return;

  // Smoothly animate card container height and SVG viewBox height together
  const naturalH = frame.cardIsLocked ? CARD_LOCKED_H_PT : CARD_UNLOCKED_H_PT;
  if (Math.abs(frame.cardAnimHeightPt - naturalH) > 0.001) {
    const hPx = (frame.cardAnimHeightPt * SCALE).toFixed(3);
    root.style.height = `${hPx}px`;
    svg.setAttribute('height', hPx);
    svg.setAttribute('viewBox', `0 0 ${CARD_WIDTH_PT} ${frame.cardAnimHeightPt.toFixed(3)}`);
  }

  const needBodyShift = Math.abs(frame.cardBodyDyPt) > 0.001;
  const needLockBannerFade = frame.cardIsLocked && frame.cardLockBannerAlpha < 0.9999;
  const needLockedBarAlpha = frame.cardIsLocked && frame.cardLockedBarAlpha !== null;
  const needFiveSuffixSlide = frame.cardIsLocked && (frame.cardFiveSuffixSlideFrac ?? 0) > 0.001;
  const needRefill = !frame.cardIsLocked && frame.refillPct !== null;

  if (!needBodyShift && !needLockBannerFade && !needLockedBarAlpha && !needFiveSuffixSlide && !needRefill) {
    return;
  }

  const bodyStartY = frame.cardIsLocked ? 52 : 32;
  const dyTransform = `translate(0 ${frame.cardBodyDyPt.toFixed(3)})`;
  let updatedFiveValue = false;
  let updatedFiveBar = false;

  for (const child of bodyGroup.children) {
    const bbox = child.getBBox();
    const y = bbox.y;

    // Header (title + pill) stays completely untouched
    if (y < 32) continue;

    // Lock banner row (only present when locked, sits in y = 32..52)
    if (frame.cardIsLocked && y < bodyStartY) {
      if (needLockBannerFade) {
        const tag = child.tagName.toLowerCase();
        if (tag === 'g') {
          const baseOp = parseFloat(child.getAttribute('opacity') ?? '1');
          child.setAttribute('opacity', (baseOp * frame.cardLockBannerAlpha).toFixed(4));
        } else {
          child.setAttribute('opacity', frame.cardLockBannerAlpha.toFixed(4));
        }
      }
      continue;
    }

    // Body rows (5h window, weekly window, footer)
    if (needBodyShift) {
      child.setAttribute('transform', dyTransform);
    }

    // Smoothly blend locked 5h bar fill-opacity during lock/unlock transitions
    if (needLockedBarAlpha && child.tagName.toLowerCase() === 'rect' && bbox.width > 200 && y < 110) {
      child.setAttribute('fill-opacity', frame.cardLockedBarAlpha.toFixed(4));
    }

    // Slide only the suffix ("分で回復（…）") left across 10min -> 9min; opacity stays 1
    if (needFiveSuffixSlide && child.tagName.toLowerCase() === 'text' && y >= 106 && y < 130) {
      const txt = child.textContent || '';
      const suffixIdx = txt.indexOf('分で回復');
      if (suffixIdx > 0) {
        const deltaPt = measureTenToNineDeltaPt(child, suffixIdx);
        const dxPt = deltaPt * frame.cardFiveSuffixSlideFrac;
        for (const tspan of child.querySelectorAll('tspan')) {
          if ((tspan.textContent || '').startsWith('分で')) {
            tspan.setAttribute('dx', roundSvg(dxPt));
            break;
          }
        }
      }
    }

    // During recovery, keep the genuine 100% state (green bar + "ほぼ均等ペース") and animate
    // only the 5h "残り○%" label (preserving the CJK tspan kerning) and green bar fill width.
    if (needRefill && !updatedFiveValue && child.tagName.toLowerCase() === 'text' && y < 60 && child.getAttribute('text-anchor') === 'end') {
      const pctLabel = ` ${Math.round(frame.refillPct)}%`;
      const lastNode = child.lastChild;
      if (lastNode && lastNode.nodeType === Node.TEXT_NODE) {
        lastNode.nodeValue = pctLabel;
      } else {
        child.textContent = `残り${pctLabel}`;
      }
      updatedFiveValue = true;
    }

    if (needRefill && !updatedFiveBar && child.tagName.toLowerCase() === 'g' && y < 110) {
      for (const rect of child.children) {
        const fill = (rect.getAttribute('fill') || '').toUpperCase();
        if (fill === '#34A853') {
          const fullW = parseFloat(rect.getAttribute('width')) || 252;
          const h = parseFloat(rect.getAttribute('height')) || 12;
          const w = Math.max(2, (fullW * frame.refillPct) / 100);
          rect.setAttribute('width', roundSvg(w));
          rect.setAttribute('rx', roundSvg(Math.min(w, h) / 2));
          updatedFiveBar = true;
          break;
        }
      }
    }
  }
}

export function renderAt(t) {
  const frame = evaluateTimeline(t);
  clockEl.textContent = frame.clockText;

  bar.update(frame.barState);
  applyClaudeRingRefill(frame.refillPct);
  applyClaudeRingInnerAlpha(frame.claudeRingInnerAlpha);

  card.update(frame.cardState);
  applyCardGeometryAndStyles(frame);

  if (!cursorPlaced) {
    placeCursorOnClaudeRim();
  }
}

window.renderAt = renderAt;

// Initial render (supports ?t=<seconds> for manual inspection)
const params = new URLSearchParams(window.location.search);
const initT = params.has('t') ? parseFloat(params.get('t')) : 0;
renderAt(Number.isFinite(initT) ? initT : 0);
