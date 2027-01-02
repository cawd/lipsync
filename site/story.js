// The demo: the iPhone reads a phrase and it lands in History on the Mac.
// One stage holds both: the Mac window in the wide column and the iPhone upright beside it.
// Every frame is a pure function of time, so the loop can pause or jump.
// The iPhone screen follows Mobile/src and the landing follows Mac/PhraseLift.swift.

(function () {
  const { sin, exp, abs, min, max, hypot } = Math;
  const $ = (id) => document.getElementById(id);
  const clamp = (x, a = 0, b = 1) => min(b, max(a, x));
  const seg = (t, a, d) => clamp((t - a) / d);
  const mix = (a, b, x) => a + (b - a) * x;
  const out = (x) => 1 - (1 - x) ** 3;
  const inout = (x) => (x < 0.5 ? 4 * x * x * x : 1 - (-2 * x + 2) ** 3 / 2);
  const glide = (x) => x * x * x * (x * (6 * x - 15) + 10);
  const span = (t, a, b, i, o = i) => inout(seg(t, a, i)) * (1 - inout(seg(t, b, o)));
  // PhraseLift.motion: timingCurve(0.32, 0.03, 0.22, 1).
  const lift = (x) => {
    const bz = (a, b, u) => 3 * a * u * (1 - u) ** 2 + 3 * b * u * u * (1 - u) + u ** 3;
    let lo = 0, hi = 1;
    for (let i = 0; i < 18; i++) { const u = (lo + hi) / 2; if (bz(0.32, 0.22, u) < x) lo = u; else hi = u; }
    return bz(0.03, 1, (lo + hi) / 2);
  };

  const PROMPT = 'Add tests for the checkout flow before merging';
  const HISTORY = [
    ['Why is the build failing on main?', '9:32 AM'],
    ['Move the design review to Thursday', '9:14 AM'],
    ['Rename this helper and update every caller', '8:57 AM'],
    ['Cache the search results for five minutes', '8:21 AM'],
  ];
  // Words arrive in small, uneven bursts that fill the given span.
  const cues = (text, start, length) => {
    let at = 0;
    const list = text.split(' ').map((w, i) => { const c = { w, at }; at += 0.6 + 0.5 * abs(sin(i * 2.4 + 1)) + w.length * 0.05; return c; });
    const k = length / list.at(-1).at;
    return list.map((c) => ({ w: c.w, at: start + c.at * k }));
  };
  // Each word shows on the iPhone first and reaches the Mac a moment later.
  const LAG = 0.4, LIFT = 0.6;
  const T = { hold: 0.9, release: 4.7, land: 5.4, back: 8.8, end: 10 };
  const draft = cues(PROMPT, T.hold + 0.35, 2.7);

  const el = {};
  for (const n of document.querySelectorAll('#scene [id]')) el[n.id.replace(/-(\w)/g, (_, c) => c.toUpperCase())] = n;
  const stage = $('stage');

  // Skip redundant style writes.
  const seen = new WeakMap();
  const set = (n, k, v) => {
    let m = seen.get(n); if (!m) seen.set(n, (m = {}));
    if (m[k] === v) return; m[k] = v;
    if (k[0] === '-') n.style.setProperty(k, v); else n.style[k] = v;
  };
  const r3 = (x) => Math.round(x * 1000) / 1000;
  const op = (n, v) => { v = r3(clamp(v)); set(n, 'opacity', v); set(n, 'visibility', v ? 'inherit' : 'hidden'); };
  const tf = (n, v) => set(n, 'transform', v);
  const px = (n, k, v) => set(n, k, `${Math.round(v * 100) / 100}px`);
  const fillWords = (n, list) => {
    n.innerHTML = list.map((c, i) => `<span>${i ? ' ' : ''}${c.w}</span>`).join('');
    return [...n.children];
  };
  const count = (list, t) => { let n = 0; while (n < list.length && t >= list[n].at) n++; return n; };

  const caption = fillWords(el.caption, draft);
  const live = fillWords(el.draft, draft);
  el.freshText.textContent = PROMPT;
  el.rows.innerHTML = HISTORY.map(([p, at]) => `<div class="row"><span>${p}</span><time>${at}</time></div>`).join('');
  el.spin.innerHTML = [...Array(8)].map((_, i) => `<path d="M0-6.5v3" stroke-opacity="${0.25 + (0.75 * i) / 7}" transform="rotate(${i * 45})"/>`).join('');
  const bars = [...el.bars.children];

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

  /* ---------- Layout ---------- */
  let L = null, still = false, drawn = -1, lit = -1;
  const place = (n, x, y, s = 1) => tf(n, `translate(${r3(x)}px, ${r3(y)}px) scale(${s.toFixed(4)})`);

  function layout() {
    const vw = stage.clientWidth, vh = stage.clientHeight;
    if (!vw || !vh) return;
    const narrow = vw < 640;
    const foot = still ? 44 : 0, H = vh - foot;
    const W = narrow ? 330 : 430, WH = narrow ? 284 : 372;
    set(el.win, '--lead', narrow ? '84px' : '104px');
    [...el.rows.children].forEach((r, i) => { r.hidden = narrow && i > 1; });
    px(el.win, 'width', W); px(el.win, 'height', WH);
    const rh = el.fresh.offsetHeight + 2;

    if (narrow) {
      const pad = 20, gap = 28, s = min(1.2, (vw - 2 * pad) / W);
      const x = (vw - W * s) / 2, y = pad + 4;
      place(el.win, x, y, s);
      const top = y + WH * s + gap, P = (H - top - pad) / PH;
      place(el.device, (vw - PW * P) / 2, top, P);
      el.veil.hidden = el.wire.hidden = true;
      L = { rh, wire: 0 };
    } else {
      // Two columns share one stage. The link runs level with the status box.
      el.veil.hidden = el.wire.hidden = false;
      const pad = clamp(vw * 0.055, 28, 80), gap = clamp(vw * 0.09, 56, 130);
      const k = 0.5; // phone scale relative to the window scale
      const s = min(1.5, (vw - 2 * pad - gap) / (W + PW * k), (H - 2 * pad) / (PH * k));
      const P = s * k, pw = PW * P, ph = PH * P, ww = W * s, wh = WH * s;
      const x = (vw - (ww + gap + pw)) / 2, y = (H - wh) / 2, px0 = x + ww + gap, py = (H - ph) / 2;
      place(el.win, x, y, s);
      place(el.device, px0, py, P);
      const wy = y + (42 + 42) * s;
      const split = Math.round(x + ww + gap / 2);
      place(el.veil, split, 0); px(el.veil, 'width', vw - split); px(el.veil, 'height', vh);
      place(el.wire, x + ww, wy); px(el.wire, 'width', gap + 2);
      L = { rh, wire: gap };
    }
    drawn = -1; lit = -1;
    $('scene').classList.add('ready');
  }

  function render(t) {
    if (!L) return;

    // iPhone
    const held = inout(seg(t, T.hold, 0.2)) * (1 - inout(seg(t, T.release, 0.2)));
    const done = inout(seg(t, T.release, 0.2)) * (1 - inout(seg(t, T.land, 0.2)));
    // One label leaves before the next arrives.
    const swap = (v) => clamp(v * 2 - 1);
    op(el.gHold, swap(held)); op(el.gDone, swap(done)); op(el.gIdle, swap(1 - held - done));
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

    // The link carries words from the iPhone into the status box.
    const landed = t >= T.land;
    const on = inout(seg(t, T.hold + 0.1, 0.25));
    const reading = on * (1 - inout(seg(t, T.land, 0.5)));
    op(el.wireOn, reading);
    let beat = 0, at = 0;
    for (let i = 0; i < draft.length; i++) {
      const u = seg(t, draft[i].at, LAG + 0.1);
      if (u > 0 && u < 1 && !beat) { at = u; beat = sin(u * Math.PI); }
    }
    op(el.pulse, still ? 0 : beat);
    tf(el.pulse, `translateX(${r3((L.wire - 44) * (1 - at))}px)`);

    // Status box
    const p = !landed ? 0 : still ? 1 : lift(seg(t, T.land, LIFT));
    const blue = landed ? 1 - inout(seg(t, T.land + 0.05, 0.4)) : on;
    op(el.fillOn, still && landed ? 0 : blue); op(el.fill, 1 - (still && landed ? 0 : blue));
    op(el.ready, landed ? (still ? 1 : out(seg(t, T.land + 0.3, 0.3))) : 1 - seg(t, T.hold + 0.1, 0.12));
    op(el.live, landed ? 0 : out(seg(t, T.hold + 0.18, 0.22)));
    op(el.hinting, 1 - seg(t, draft[0].at + LAG, 0.1));
    draft.forEach((c, i) => op(live[i], out(seg(t, c.at + LAG, 0.14))));
    const dec = inout(seg(t, T.release + 0.1, 0.2));
    op(el.bars, 1 - dec); op(el.spin, dec);
    if (t > T.hold && t < T.release + 0.3) {
      const lv = still ? 0.6 : 0.5 + 0.5 * sin(t * 9) * sin(t * 3.1), o = still ? 0.5 : 0.5 + 0.5 * sin(t * 11 + 1) * sin(t * 2.3);
      [4 + 3 * lv, 8 + 5 * lv, 12 + 5 * o, 7 + 3 * o + 4 * lv, 4 + 2 * lv].forEach((b, i) => px(bars[i], 'height', b));
    }
    if (t > T.release && !landed) tf(el.spin, `rotate(${Math.floor(t * 12) * 45}deg)`);

    // The phrase drops out of the box into History.
    const gone = still ? 0 : inout(seg(t, T.back, 0.45));
    const back = still ? 0 : glide(seg(t, T.back + 0.25, 0.8));
    op(el.fresh, landed ? 1 - gone : 0);
    tf(el.fresh, `translateY(${r3(-96 * (1 - p))}px)`);
    op(el.carry, still ? 0 : inout(seg(t, T.land, 0.12)) * (1 - inout(seg(t, T.land + LIFT + 0.3, 1))));
    px(el.carry, 'bottom', -max(0, 84 - (L.rh - 2)) * (1 - p));
    op(el.freshTime, still ? 1 : out(seg(t, T.land + LIFT, 0.3)));
    tf(el.rows, `translateY(${r3(L.rh * p * (1 - back))}px)`);
  }
  const speaking = (t) => span(t, T.hold, T.release, 0.6, 1);

  window.Story = {
    T, render, speaking, layout,
    still(on) { still = on; },
    frames: [T.release - 0.05, T.land + 1.5],
  };
})();
