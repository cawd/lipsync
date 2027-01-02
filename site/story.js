// The demo: the iPhone reads a phrase, it fills the Mac's status box and lands in History.
// Every frame is a pure function of time, so the loop can pause or jump.
// The iPhone screen follows Mobile/src. The Mac follows Mac/StatusBox.swift and Mac/PhraseLift.swift.

(function () {
  const { sin, exp, abs, min, max, hypot } = Math;
  const $ = (id) => document.getElementById(id);
  const clamp = (x, a = 0, b = 1) => min(b, max(a, x));
  const seg = (t, a, d) => clamp((t - a) / d);
  const mix = (a, b, x) => a + (b - a) * x;
  const out = (x) => 1 - (1 - x) ** 3;
  const inout = (x) => (x < 0.5 ? 4 * x * x * x : 1 - (-2 * x + 2) ** 3 / 2);
  const span = (t, a, b, i, o = i) => inout(seg(t, a, i)) * (1 - inout(seg(t, b, o)));
  // PhraseLift.motion: timingCurve(0.32, 0.03, 0.22, 1).
  const lift = (x) => {
    const bz = (a, b, u) => 3 * a * u * (1 - u) ** 2 + 3 * b * u * u * (1 - u) + u ** 3;
    let lo = 0, hi = 1;
    for (let i = 0; i < 18; i++) { const u = (lo + hi) / 2; if (bz(0.32, 0.22, u) < x) lo = u; else hi = u; }
    return bz(0.03, 1, (lo + hi) / 2);
  };

  const PROMPT = 'Add tests for the checkout flow before merging';
  const HISTORY = ['Why did the build fail?', 'Looks good to me, ship it.'];
  // Words arrive in small, uneven bursts that fill the given span.
  const cues = (text, start, length) => {
    let at = 0;
    const list = text.split(' ').map((w, i) => { const c = { w, at }; at += 0.6 + 0.5 * abs(sin(i * 2.4 + 1)) + w.length * 0.05; return c; });
    const k = length / list.at(-1).at;
    return list.map((c) => ({ w: c.w, at: start + c.at * k }));
  };
  // Each word shows on the iPhone first and reaches the Mac a moment later.
  const LAG = 0.35, LIFT = 0.75;
  const T = { hold: 0.8, release: 4.7, land: 5.3, back: 8.9, end: 10 };
  const draft = cues(PROMPT, T.hold + 0.35, 2.7);

  const el = {};
  for (const n of document.querySelectorAll('#scene [id]')) el[n.id.replace(/-(\w)/g, (_, c) => c.toUpperCase())] = n;
  const stage = $('stage'), light = $('light');

  // Skip redundant style writes.
  const seen = new WeakMap();
  const set = (n, k, v) => {
    let m = seen.get(n); if (!m) seen.set(n, (m = {}));
    if (m[k] === v) return; m[k] = v;
    n.style[k] = v;
  };
  const r3 = (x) => Math.round(x * 1000) / 1000;
  const op = (n, v) => { v = r3(clamp(v)); set(n, 'opacity', v); set(n, 'visibility', v ? 'inherit' : 'hidden'); };
  const tf = (n, v) => set(n, 'transform', v);
  const px = (n, k, v) => set(n, k, `${Math.round(v * 100) / 100}px`);
  const count = (list, t) => { let n = 0; while (n < list.length && t >= list[n].at) n++; return n; };

  const bars = [...el.bars.children];
  el.spin.innerHTML = [...Array(8)].map((_, i) => `<path d="M0-6.5v3" stroke-opacity="${0.25 + (0.75 * i) / 7}" transform="rotate(${i * 45})"/>`).join('');
  el.rows.innerHTML = el.again.innerHTML = HISTORY.map((h) => `<div class="row"><span class="phrase">${h}</span></div>`).join('');
  const rows = [...el.rows.children];
  [...el.again.children].forEach((r, i) => (r.style.opacity = i ? 0.5 : 1));
  el.caption.innerHTML = draft.map((w, i) => `<span>${i ? ' ' : ''}${w.w}</span>`).join('');
  el.draft.innerHTML = draft.map((w) => `<span>${w.w}</span>`).join(' ');
  const caption = [...el.caption.children], live = [...el.draft.children];
  el.freshText.textContent = PROMPT;

  /* ---------- The iPhone ---------- */
  const PW = 440, INSET = PW * 0.042, GW = PW - 2 * INSET, K = GW / 402, PH = 874 * K + 2 * INSET;
  el.screen.style.transform = `scale(${K})`;
  el.phone.querySelector('.glass').style.height = `${874 * K}px`;
  el.device.style.width = `${PW}px`; el.device.style.height = `${PH}px`;
  const wave = Swarm.screen(el.wave, 280, 100, 2);

  const g = el.touchArt.getContext('2d');
  el.touchArt.width = 201; el.touchArt.height = 437;
  g.setTransform(0.5, 0, 0, 0.5, 0, 0);
  const rgba = (c, a) => `rgba(${c.map((v) => Math.round(v * 255))},${r3(a)})`;
  const FIELD = [[0, [0.8, 0.74, 1], 1], [0.22, [0.86, 0.83, 1], 1], [0.45, [0.92, 0.92, 1], 1], [0.68, [0.96, 0.96, 1], 1], [1, [1, 1, 1], 1]];
  const GLINT = [[0, [0.62, 0.82, 1], 1], [0.23, [0.7, 0.87, 1], 0.89], [0.57, [0.78, 0.91, 1], 0.35], [1, [0.78, 0.91, 1], 0]];
  function glow(stops, r, a) {
    const grad = g.createRadialGradient(201, 615, 0, 201, 615, r);
    for (const [o, c, al] of stops) grad.addColorStop(o, rgba(c, al));
    g.globalAlpha = a; g.fillStyle = grad; g.fillRect(0, 0, 402, 874);
  }
  function drawTouch(level) {
    g.globalAlpha = 1; g.fillStyle = '#fff'; g.fillRect(0, 0, 402, 874);
    if (level <= 0) return;
    const reach = 0.16 * (1.1 + 0.8 * level), radius = hypot(402, 874) * 1.24 * reach;
    glow(FIELD, radius, level);
    glow(GLINT, radius * 0.62, level * (1 - 0.44 * reach));
    glow([...Array(13)].map((_, i) => {
      const u = (i / 12) * 2.4, v = (exp(-u * u * 1.3) * 0.9 + exp(-u * u * 0.3) * 0.3) * 0.7;
      return [i / 12, [0.36, 0.6, 1], i === 12 ? 0 : min(1, v) * min(1, (2.4 - u) / 0.8)];
    }), 46 * 2.4, level);
  }

  /* ---------- The handoff, after Separation in Mac/PhraseLift.swift ---------- */
  const BOX = 84, GAP = 12, WORK = 300, M = 40, CK = 3;
  const cv = el.split.getContext('2d');
  el.split.width = (WORK + 2 * M) * CK; el.split.height = 300 * CK;
  cv.setTransform(CK, 0, 0, CK, M * CK, M * CK);
  const rr = (path, y, h) => path.roundRect(0, y, WORK, h, min(12, h / 2));
  function paint(path, alpha) {
    if (alpha <= 0) return;
    cv.globalAlpha = alpha;
    cv.shadowColor = 'rgba(40,30,120,.2)'; cv.shadowBlur = 30 * CK; cv.shadowOffsetY = 12 * CK;
    cv.fillStyle = '#fff'; cv.fill(path);
    cv.shadowColor = 'transparent'; cv.shadowBlur = 0; cv.shadowOffsetY = 0;
    cv.fillStyle = `rgba(0,122,255,0.055)`; cv.fill(path);
    cv.lineWidth = 0.9; cv.strokeStyle = `rgba(0,122,255,0.32)`; cv.stroke(path);
  }
  function drawSplit(p, rh, barA, rowA) {
    cv.clearRect(-M, -M, WORK + 2 * M, 300);
    if (barA <= 0 && rowA <= 0) return;
    const dist = BOX + GAP, top = dist * p, bottom = mix(BOX, dist + rh, p);
    const pinch = 0.8, recoil = clamp((p - pinch) / 0.15);
    const gap = (GAP * p + 8 * sin(p * Math.PI)) * clamp((p - 0.1) / 0.2);
    const bar = new Path2D(), row = new Path2D();
    if (gap < 0.5) { rr(bar, 0, bottom); paint(bar, barA); return; }
    const barH = min(top - gap, mix(top - gap, BOX, recoil));
    rr(bar, 0, barH); rr(row, top, bottom - top);
    if (recoil > 0) { paint(bar, barA); paint(row, rowA); return; }
    // One surface, pinched at the waist.
    const c = WORK / 2, y0 = barH - 0.5, y1 = top + 0.5, mid = mix(y1, y0, 0.6);
    const waist = (c - 48) * (1 - clamp((p - 0.1) / 0.2)) ** 2 + (6 + 14 * (1 - min(1, p / pinch)) ** 2) * min(1, (1 - min(1, p / pinch)) * 9);
    const spread = min(c - 12, waist + 18);
    const neck = new Path2D();
    neck.moveTo(c - spread, y0);
    neck.bezierCurveTo(c - spread + 7, y0, c - waist, mix(y0, mid, 0.45), c - waist, mid);
    neck.bezierCurveTo(c - waist, mix(y1, mid, 0.45), c - spread + 7, y1, c - spread, y1);
    neck.lineTo(c + spread, y1);
    neck.bezierCurveTo(c + spread - 7, y1, c + waist, mix(y1, mid, 0.45), c + waist, mid);
    neck.bezierCurveTo(c + waist, mix(y0, mid, 0.45), c + spread - 7, y0, c + spread, y0);
    neck.closePath();
    // Stroke everything first, then fill over the seams.
    const all = new Path2D(); all.addPath(bar); all.addPath(row); all.addPath(neck);
    cv.globalAlpha = 1;
    cv.shadowColor = 'rgba(40,30,120,.2)'; cv.shadowBlur = 30 * CK; cv.shadowOffsetY = 12 * CK;
    cv.fillStyle = '#fff'; cv.fill(all);
    cv.shadowColor = 'transparent'; cv.shadowBlur = 0; cv.shadowOffsetY = 0;
    cv.lineWidth = 1.8; cv.strokeStyle = 'rgba(0,122,255,.32)';
    for (const q of [bar, row, neck]) cv.stroke(q);
    cv.fillStyle = 'rgb(241,248,255)';
    for (const q of [bar, row, neck]) cv.fill(q);
  }

  /* ---------- Layout ---------- */
  let L = null, still = false, drawn = -1, lit = -1, split = '';
  const rounded = (x, y, w, h, r = 22) => `M${x + r} ${y}h${w - 2 * r}a${r} ${r} 0 0 1 ${r} ${r}v${h - 2 * r}a${r} ${r} 0 0 1 ${-r} ${r}h${2 * r - w}a${r} ${r} 0 0 1 ${-r} ${-r}v${2 * r - h}a${r} ${r} 0 0 1 ${r} ${-r}z`;

  function layout() {
    const vw = stage.clientWidth, vh = stage.clientHeight;
    if (!vw || !vh) return;
    const narrow = !matchMedia('(min-width: 1180px)').matches;
    const d = el.desk, s = el.slot;
    light.style.clipPath = `path('${[d, s].map((n) => rounded(n.offsetLeft, n.offsetTop, n.offsetWidth, n.offsetHeight)).join('')}')`;

    const room = still && narrow ? 44 : 0;
    const P = min((s.clientWidth - (narrow ? 80 : 56)) / PW, (s.clientHeight - (narrow ? 56 + room : 130)) / PH);
    tf(el.device, `translate(${r3((s.clientWidth - PW * P) / 2)}px, ${r3((s.clientHeight - room - PH * P) / 2)}px) scale(${P.toFixed(4)})`);

    px(el.work, 'width', WORK);
    const rh = el.fresh.offsetHeight;
    const before = BOX + GAP + el.rows.offsetHeight, after = BOX + GAP + rh + rows[0].offsetHeight;
    const tall = (before + after) / 2;
    const S = min((d.clientWidth - (narrow ? 36 : 88)) / WORK, (d.clientHeight - (narrow ? 40 : 180)) / max(before, after), 2.3);
    tf(el.work, `translate(${r3((d.clientWidth - WORK * S) / 2)}px, ${r3((d.clientHeight - tall * S) / 2)}px) scale(${S.toFixed(4)})`);
    L = { rh };
    drawn = -1; lit = -1; split = '';
    $('scene').classList.add('ready');
  }

  function render(t) {
    if (!L) return;

    // iPhone
    const held = inout(seg(t, T.hold, 0.2)) * (1 - inout(seg(t, T.release, 0.2)));
    const done = inout(seg(t, T.release, 0.2)) * (1 - inout(seg(t, T.land, 0.2)));
    op(el.gHold, held); op(el.gDone, done); op(el.gIdle, 1 - held - done);
    const n = t < T.land + 0.3 ? count(draft, t) : 0;
    caption.forEach((s, i) => set(s, 'display', i < n ? '' : 'none'));
    op(el.caption, out(seg(t, draft[0].at, 0.16)) * (1 - out(seg(t, T.land, 0.16))));
    const level = r3(still ? (t < T.release ? 1 : 0) : out(seg(t, T.hold, 0.45)) * (1 - inout(seg(t, T.release, 0.4))));
    if (level !== lit) { lit = level; drawTouch(level); }
    const tick = still ? -2 : Math.floor(t * 30);
    if (tick !== drawn) {
      drawn = tick;
      // The wave rests between phrases, so the clock can jump back there unseen.
      const clock = t < T.land + 1 ? t : t - T.end;
      wave.draw(still ? 1.3 : 12 + clock, still ? (t < T.release ? 1 : 0) : span(t, T.hold, T.release, 0.4, 0.4));
    }

    // Status box: ready, then the live draft, then ready again once the phrase has left.
    const start = T.hold + 0.1;
    const on = inout(seg(t, start, 0.2));
    const landed = t >= T.land;
    const p = !landed ? 0 : still ? 1 : lift(seg(t, T.land, LIFT));
    const moving = landed && !still && t < T.land + 1.6;
    const again = still ? p : out(seg(t, T.land + 0.5, 0.35));
    op(el.ready, landed ? again : 1 - inout(seg(t, start, 0.12)));
    op(el.fill, landed && !still ? seg(p, 0.93, 0.07) : 1);
    op(el.fillOn, landed ? 0 : on);
    op(el.live, landed ? 0 : on);
    live.forEach((s, i) => op(s, still ? 1 : out(seg(t, draft[i].at + LAG, 0.22))));
    const dec = inout(seg(t, T.release, 0.15));
    op(el.bars, 1 - dec); op(el.spin, dec);
    if (!landed && t > start) {
      const lv = still ? 0.5 : 0.5 + 0.4 * sin(t * 7.1) * sin(t * 2.3 + 1), o = still ? 0.5 : 0.5 + 0.4 * sin(t * 5.3 + 2);
      [4 + 3 * lv, 8 + 5 * lv, 12 + 5 * o, 7 + 3 * o + 4 * lv, 4 + 2 * lv].forEach((b, i) => px(bars[i], 'height', b));
      if (dec > 0) tf(el.spin, `rotate(${Math.floor(t * 12) * 45}deg)`);
    }

    // History: the phrase drops out of the box and its plate fades.
    const key = moving ? String(t) : 'off';
    if (key !== split) {
      split = key;
      if (moving) drawSplit(p, L.rh, p < 1 ? 1 : 0, 1 - inout(seg(t, T.land + 0.7, 0.85)));
      else drawSplit(0, 0, 0, 0);
    }
    // At the end the list dissolves back to where the loop began.
    const gone = still ? 0 : inout(seg(t, T.back, 0.4));
    const back = still ? 0 : inout(seg(t, T.back + 0.35, 0.5));
    op(el.fresh, landed ? 1 - gone : 0);
    tf(el.fresh, `translateY(${r3(-(BOX + GAP) * (1 - p))}px)`);
    tf(el.rows, `translateY(${r3(L.rh * p)}px)`);
    op(el.rows, 1 - gone);
    op(rows[0], mix(1, 0.5, p));
    op(rows[1], mix(0.5, 0, clamp(p * 1.4)));
    op(el.again, back);
  }
  const speaking = (t) => span(t, T.hold, T.release, 0.6, 1);

  window.Story = {
    T, render, speaking, layout,
    still(on) { still = on; },
    frames: [T.release - 0.05, T.land + 1.8],
  };
})();
