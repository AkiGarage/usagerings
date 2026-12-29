import { RINGS, createBar, createDetailCard, createPanel } from './usage-rings.js';

// All values are made-up samples of the remaining percentage.
const NOW = '2026-01-15T10:00:00+09:00';
const at = (day, time) => `2026-01-${day}T${time}:00+09:00`;
const window5 = (session, time, weekly, day) => ({
  session, sessionReset: at(15, time), weekly, weeklyReset: at(day, '09:00'),
});
// The outer values stay close together so the seven rings visibly move as one wave.
const SAMPLE = {
  codex: window5(78, '13:40', 64, 19),
  claude: window5(81, '12:30', 43, 18),
  grok: { weekly: 77, weeklyReset: at(20, '09:00') },
  glm: window5(80, '14:10', 92, 21),
  'antigravity-gemini': window5(79, '13:05', 56, 17),
  'antigravity-claude': window5(76, '11:50', 37, 17),
  gemini: window5(82, '14:45', 88, 20),
};
const LOCKED = {
  codex: SAMPLE.codex,
  claude: window5(0, '12:30', 46, 18),
  grok: { weekly: 0, weeklyReset: at(18, '09:00') },
};

const STAGGER = 60; // ms between neighbouring rings
const OMEGA = 13; // critically damped spring, 1/s
const DEFAULT_RING = 'claude';

const $ = (selector) => document.querySelector(selector);
const root = document.documentElement;
root.classList.add('js');
const stage = $('.stage'), pin = $('.pin'), pinInner = $('.pin-inner');
const barHost = $('.bar-host'), hits = $('.hits');
const names = $('.names'), slot = $('.card-slot'), cardHost = $('.card-host');
const sample = $('.sample');
const reduced = matchMedia('(prefers-reduced-motion: reduce)');
const narrow = () => root.clientWidth < 800;
// A hidden or collapsed frame reports a width of 0 or 1px, and every size below subtracts a margin of
// up to 32px from it. The resize that follows draws again at the real width.
const drawWidth = () => Math.max(32, root.clientWidth);
const clamp = (v) => Math.min(1, Math.max(0, v));

let bar, card, barScale, geometry;
let maxShift = 0;
let selected = null; // ring chosen by the visitor
let autoOpen = false;
let target = 0;
let changes = []; // { t, value }: target history, replayed by each ring with its own delay
let frame = 0, last = 0;
const motion = RINGS.map(() => ({ x: 0, v: 0, goal: 0, next: 0 }));

const shownId = () => selected ?? (autoOpen ? DEFAULT_RING : null);

function drawBar() {
  const rings = {};
  RINGS.forEach((ring, i) => { rings[ring.id] = { ...SAMPLE[ring.id], reveal: motion[i].x }; });
  bar.update({ now: NOW, rings, highlight: shownId() });
  RINGS.forEach((ring, i) => {
    const opacity = clamp(motion[i].x * 5);
    if (opacity < 1) {
      const g = bar.ringEl(ring.id);
      if (g) g.querySelectorAll('text').forEach((el) => el.setAttribute('opacity', opacity.toFixed(3)));
    }
  });
  [...hits.children].forEach((button, i) => {
    const data = SAMPLE[RINGS[i].id];
    button.dataset.fill = (motion[i].x * (data.session ?? data.weekly) / 100).toFixed(4);
  });
}

function drawCard() {
  const id = shownId();
  const index = RINGS.findIndex((r) => r.id === (id ?? DEFAULT_RING));
  card.update({ now: NOW, rings: SAMPLE, card: RINGS[index].id });
  cardHost.dataset.ringCard = id ?? '';
  cardHost.classList.toggle('open', !!id);
  slot.classList.toggle('open', !!id);
  const width = cardHost.offsetWidth;
  if (narrow()) {
    cardHost.style.left = `${Math.max(0, (slot.clientWidth - width) / 2)}px`;
  } else {
    // Centre the card under its ring without leaving the slot.
    const barLeft = barHost.getBoundingClientRect().left - slot.getBoundingClientRect().left;
    const centre = barLeft + geometry.first + index * geometry.pitch;
    cardHost.style.left = `${Math.max(0, Math.min(slot.clientWidth - width, centre - width / 2))}px`;
  }
  [...hits.children].forEach((button, i) => {
    const on = RINGS[i].id === id;
    button.toggleAttribute('data-active', on);
    button.setAttribute('aria-pressed', String(on));
    names.children[i].classList.toggle('on', on);
  });
}

function updateShift(progress) {
  // The sample note stays put while the rest slides, so it is never pushed across the screen edge.
  if (reduced.matches || maxShift <= 0) {
    pinInner.style.transform = '';
    sample.style.transform = '';
    return;
  }
  const y = (1 - clamp(progress / 0.75)) * maxShift;
  pinInner.style.transform = y > 0.5 ? `translate3d(0, ${y.toFixed(1)}px, 0)` : '';
  sample.style.transform = y > 0.5 ? `translate3d(0, ${(-y).toFixed(1)}px, 0)` : '';
}

/** Vertical extents, from the pin's top, of everything a screen edge must not slice. */
function solids(root) {
  const top = pin.getBoundingClientRect().top;
  const rects = [];
  const walker = document.createTreeWalker(root, NodeFilter.SHOW_TEXT);
  const range = document.createRange();
  for (let node = walker.nextNode(); node; node = walker.nextNode()) {
    if (!node.textContent.trim()) continue;
    range.selectNodeContents(node);
    rects.push(...range.getClientRects());
  }
  if (root === pinInner) rects.push($('.pin .button').getBoundingClientRect(), barHost.getBoundingClientRect());
  return rects.filter((r) => r.height > 0).map((r) => [r.top - top, r.bottom - top]);
}

/** The first cut at or below `from` that falls between lines. */
function cleanCut(from, lines) {
  let cut = from;
  for (const [a, b] of [...lines].sort((p, q) => p[0] - q[0])) {
    if (a - 1 < cut && cut < b + 1) cut = b + 1;
  }
  return Math.ceil(cut);
}

function build() {
  pinInner.style.transform = '';
  sample.style.transform = '';
  pin.style.paddingBottom = '';
  barScale = narrow() ? Math.min(1, (drawWidth() - 12) / 536) : Math.min(1.7, (drawWidth() - 48) / 536);
  const cardScale = Math.min(1.2, (drawWidth() - 32) / 280);
  bar?.destroy();
  card?.destroy();
  bar = createBar(barHost, { scale: barScale, barZoom: 2.5, clearText: true });
  card = createDetailCard(cardHost, { id: DEFAULT_RING, scale: cardScale });
  drawBar();

  const xs = RINGS.map((r) => bar.ringEl(r.id).transform.baseVal[0].matrix.e * barScale);
  const height = barHost.firstElementChild.offsetHeight;
  const diameter = height - 4 * barScale;
  geometry = { first: xs[0] + diameter / 2, pitch: xs[1] - xs[0] };
  [...hits.children].forEach((button, i) => {
    const size = Math.max(44, height);
    button.style.cssText = `left:${xs[i] + diameter / 2 - geometry.pitch / 2}px;top:${(height - size) / 2}px;`
      + `width:${geometry.pitch}px;height:${size}px`;
  });
  names.classList.add('aligned');
  names.style.setProperty('--pitch', `${geometry.pitch}px`);

  // Reserve the tallest card so that switching rings never moves the page.
  let tallest = 0;
  const cardLines = [];
  for (const ring of RINGS) {
    card.update({ now: NOW, rings: SAMPLE, card: ring.id });
    tallest = Math.max(tallest, cardHost.offsetHeight);
    slot.style.height = `${tallest}px`;
    cardLines.push(...solids(cardHost));
  }
  slot.style.height = `${tallest}px`;
  drawCard();
  // On short screens pin the bottom of the block so the bar and card stay in view. The cut at the
  // top edge moves down to the next gap between lines, with the same room added below.
  let cut = Math.max(0, pin.offsetHeight - innerHeight);
  if (cut > 0 && !reduced.matches) {
    const clean = cleanCut(cut, [...solids(pinInner), ...cardLines]);
    pin.style.paddingBottom = `${parseFloat(getComputedStyle(pin).paddingBottom) + clean - cut}px`;
    cut = clean;
  }
  pin.style.top = `${Math.min(0, innerHeight - pin.offsetHeight)}px`;

  // A taller-than-screen pin does not slide: sliding would drag lines across the screen edges.
  if (!reduced.matches && cut === 0) {
    const pinTopPad = parseFloat(getComputedStyle(pin).paddingTop) || 0;
    const innerTop = pinInner.getBoundingClientRect().top;
    const topEl = $('.brand') || $('#title');
    const titleTop = topEl.getBoundingClientRect().top - innerTop;
    const hintBottom = $('.hint').getBoundingClientRect().bottom - innerTop;
    const barBottom = $('.bar-wrap').getBoundingClientRect().bottom - innerTop;
    const desiredTop = (innerHeight - (hintBottom - titleTop)) * 0.45;
    const maxBarSafe = innerHeight - 24 - (pinTopPad + barBottom);
    maxShift = Math.max(0, Math.min(desiredTop - (pinTopPad + titleTop), maxBarSafe));
  } else {
    maxShift = 0;
  }
}

// Exact critically damped step, so the motion does not depend on the frame rate.
function step(m, ms) {
  if (ms <= 0) return;
  const t = ms / 1000, error = m.x - m.goal, c = m.v + OMEGA * error, decay = Math.exp(-OMEGA * t);
  let next = (error + c * t) * decay;
  m.v = (m.v - OMEGA * c * t) * decay;
  if (next * error < 0) { next = 0; m.v = 0; } // never pass the goal
  m.x = m.goal + next;
}

function tick() {
  const now = performance.now();
  let moving = false;
  motion.forEach((m, i) => {
    let from = last;
    while (m.next < changes.length && changes[m.next].t + i * STAGGER <= now) {
      const change = changes[m.next++];
      const when = Math.max(from, change.t + i * STAGGER);
      step(m, when - from);
      m.goal = change.value;
      from = when;
    }
    step(m, now - from);
    if (Math.abs(m.x - m.goal) < 0.001 && Math.abs(m.v) < 0.01) { m.x = m.goal; m.v = 0; } else moving = true;
    if (m.next < changes.length) moving = true;
  });
  last = now;
  drawBar();
  if (moving) frame = requestAnimationFrame(tick);
  else {
    frame = 0;
    changes = [];
    motion.forEach((m) => { m.next = 0; });
  }
}

function onScroll() {
  if (reduced.matches) return;
  const travel = stage.offsetHeight - pin.offsetHeight;
  if (!travel) return; // a hidden frame has no layout: 0 / 0 would stick in the springs as NaN
  const progress = clamp((parseFloat(pin.style.top || '0') - stage.getBoundingClientRect().top) / travel);
  updateShift(progress);
  const value = clamp(progress / 0.65);
  const open = progress >= 0.75;
  if (value === 0 && target > 0) selected = null;
  if (open !== autoOpen || (value === 0 && target > 0)) {
    autoOpen = open;
    drawCard();
    if (!frame) drawBar();
  }
  if (value === target) return;
  target = value;
  const now = performance.now();
  changes.push({ t: now, value });
  if (!frame) {
    last = now;
    frame = requestAnimationFrame(tick);
  }
}

function applyMotionPreference() {
  cancelAnimationFrame(frame);
  frame = 0;
  changes = [];
  root.classList.toggle('scrolls', !reduced.matches);
  target = reduced.matches ? 1 : 0;
  autoOpen = reduced.matches;
  motion.forEach((m) => Object.assign(m, { x: target, v: 0, goal: target, next: 0 }));
  build();
  onScroll();
}

for (const ring of RINGS) {
  const button = document.createElement('button');
  button.type = 'button';
  button.dataset.ring = ring.id;
  button.setAttribute('aria-label', `${ring.product} の内訳を表示`);
  button.addEventListener('click', () => {
    selected = ring.id;
    drawCard();
    drawBar();
  });
  hits.append(button);
}

// The two still examples further down the page.
let still = [];
function drawStill() {
  still.forEach((part) => part.destroy());
  const lockBar = createBar($('.lock-bar'), {
    providers: Object.keys(LOCKED), clearText: true, scale: narrow() ? Math.min(1.25, (drawWidth() - 32) / 262) : 1.4, barZoom: 2.5,
  });
  lockBar.update({ now: NOW, rings: LOCKED });
  const lockCard = createDetailCard($('.lock-card'), { id: 'claude', scale: Math.min(1.2, (drawWidth() - 32) / 280) });
  lockCard.update({ now: NOW, rings: LOCKED });
  const host = $('.panel-host');
  // Scales keep the smallest printed text at 11px or more.
  const panel = createPanel(host, { providers: ['codex', 'claude', 'glm'], scale: narrow() ? 1 : 1.4, headerLegend: false });
  panel.update({ now: NOW, rings: SAMPLE });
  if (narrow()) {
    // The 480pt panel cannot fit a phone at a readable size: show the row text column only.
    const svg = host.querySelector('svg');
    const cropW = 372;
    const cropH = svg.viewBox.baseVal.height - 73;
    const displayW = Math.min(cropW, drawWidth() - 16);
    const displayH = Math.round(cropH * (displayW / cropW));
    svg.setAttribute('viewBox', `92 73 ${cropW} ${cropH}`);
    svg.setAttribute('width', displayW);
    svg.setAttribute('height', displayH);
    // The component lets drawings spill out of its svg; cut them at the crop.
    svg.style.overflow = 'hidden';
    Object.assign(svg.parentElement.style, { width: `${displayW}px`, height: `${displayH}px` });
    host.style.setProperty('--panel-half', `${displayW / 2}px`);
  } else {
    host.style.removeProperty('--panel-half');
  }
  still = [lockBar, lockCard, panel];
}

let width = root.clientWidth, height = innerHeight;
addEventListener('resize', () => {
  const widthChanged = root.clientWidth !== width;
  if (!widthChanged && innerHeight === height) return;
  width = root.clientWidth;
  height = innerHeight;
  build();
  if (widthChanged) drawStill();
  onScroll();
});
addEventListener('scroll', onScroll, { passive: true });
reduced.addEventListener('change', applyMotionPreference);

applyMotionPreference();
drawStill();
