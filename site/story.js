// The demo: the iPhone reads a phrase and it lands in History on the Mac.
// The Mac window sits on the page's center line with the iPhone upright on its left.
// Every frame is a pure function of time, so the loop can pause or jump.
// The iPhone screen follows Mobile/src. The Mac follows Mac/StatusBox.swift, HistoryView.swift and PhraseLift.swift.

(function () {
  const { sin, exp, abs, min, max, hypot } = Math;
  const $ = (id) => document.getElementById(id);
  const clamp = (x, a = 0, b = 1) => min(b, max(a, x));
  const seg = (t, a, d) => clamp((t - a) / d);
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

  const PROMPT = 'Add tests for the checkout flow and open a draft PR before merging';
  const HISTORY = [
    ['Why is the build failing on main?', '9:32 AM'],
    ['Rename this helper and update every caller', '9:14 AM'],
    ['Cache the search results for five minutes', '8:57 AM'],
    ['Split this component into two smaller ones', '8:40 AM'],
    ['Looks good to me, ship it.', '8:21 AM'],
    ['Explain what this regex matches', '8:05 AM'],
    ['Bump the timeout to thirty seconds', '7:48 AM'],
  ];
  // Words arrive in small, uneven bursts that fill the given span.
  const cues = (text, start, length) => {
    let at = 0;
    const list = text.split(' ').map((w, i) => { const c = { w, at }; at += 0.6 + 0.5 * abs(sin(i * 2.4 + 1)) + w.length * 0.05; return c; });
    const k = length / list.at(-1).at;
    return list.map((c) => ({ w: c.w, at: start + c.at * k }));
  };
  // Each word shows on the iPhone first and reaches the Mac a moment later.
  const LAG = 0.3, LIFT = 0.6;
  const T = { hold: 0.7, release: 4.6, land: 5.3, back: 8.8, end: 10 };
  const draft = cues(PROMPT, T.hold + 0.4, 2.7);
  const landed = (t) => t >= T.land;

  const el = {};
  for (const n of document.querySelectorAll('#scene, #scene [id]')) el[n.id.replace(/-(\w)/g, (_, c) => c.toUpperCase())] = n;
  const stage = $('stage');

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
  const fillWords = (n, list) => {
    n.innerHTML = list.map((c, i) => `<span>${i ? ' ' : ''}${c.w}</span>`).join('');
    return [...n.children];
  };
  const count = (list, t) => { let n = 0; while (n < list.length && t >= list[n].at) n++; return n; };

  const caption = fillWords(el.caption, draft);
  el.draft.innerHTML = draft.map((c) => `<span>${c.w}</span>`).join(' ');
  const live = [...el.draft.children];
  el.freshText.textContent = PROMPT;
  el.rows.innerHTML = HISTORY.map(([p, at]) => `<div class="row"><span class="phrase">${p}</span><time>${at}</time></div>`).join('');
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
  const DROP = 96; // the distance from the status box to the first row

  function layout() {
    const vw = stage.clientWidth, vh = stage.clientHeight;
    if (!vw || !vh) return;
    const stacked = !matchMedia('(min-width: 1100px)').matches;
    const narrow = stacked && vw < 600;
    el.scene.classList.toggle('narrow', narrow);
    const W = el.shell.offsetWidth, H = el.shell.offsetHeight;
    let k, x, y, P, dx, dy;
    if (stacked) {
      k = min(1.15, (vw - 28) / W);
      x = (vw - W * k) / 2; y = 24;
      dy = y + H * k + 8;
      P = min(0.8, (vh - dy - (still ? 70 : 28)) / PH);
      dx = (vw - PW * P) / 2;
    } else {
      const full = stage.parentElement.clientWidth, col = full - vw, side = full - 2 * col;
      k = min(1.6, (side - 64) / W, (vh * 0.7) / H);
      P = min((col - 90) / PW, (H * k * 1.06) / PH);
      dx = (col - PW * P) / 2 + 6; dy = (vh - PH * P) / 2;
      x = full / 2 - (W * k) / 2; y = dy + 8;
      stage.parentElement.style.setProperty('--inset', `${max(32, min(dy, (vh - 440) / 2)).toFixed(0)}px`);
    }
    tf(el.shell, `translate(${x.toFixed(1)}px, ${y.toFixed(1)}px) scale(${k.toFixed(4)})`);
    tf(el.device, `translate(${dx.toFixed(1)}px, ${dy.toFixed(1)}px) scale(${P.toFixed(4)})`);
    L = { rh: el.fresh.offsetHeight + 2 };
    drawn = -1; lit = -1;
    el.scene.classList.add('on');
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

    const on = landed(t) ? 0 : inout(seg(t, T.hold + 0.05, 0.25));

    // Mac: the draft fills the status box, then drops into History.
    const down = landed(t);
    const p = !down ? 0 : still ? 1 : lift(seg(t, T.land, LIFT));
    const idle = down ? (still ? 1 : out(seg(t, T.land + 0.22, 0.35))) : 1 - on;
    op(el.ready, idle); op(el.fill, idle);
    op(el.fillOn, on); op(el.live, on);
    op(el.hinting, 1 - out(seg(t, draft[0].at + LAG - 0.1, 0.12)));
    live.forEach((s, i) => op(s, still ? 1 : out(seg(t, draft[i].at + LAG, 0.18))));
    const dec = seg(t, T.release + 0.05, 0.12);
    op(el.bars, 1 - dec); op(el.spin, dec);
    if (on > 0) {
      const lv = still ? 0.6 : 0.55 + 0.45 * sin(t * 9) * sin(t * 3.1), o = still ? 0.5 : 0.5 + 0.5 * sin(t * 7.3 + 1);
      [4 + 3 * lv, 8 + 5 * lv, 12 + 5 * o, 7 + 3 * o + 4 * lv, 4 + 2 * lv].forEach((b, i) => px(bars[i], 'height', b));
      if (dec > 0) tf(el.spin, `rotate(${Math.floor(t * 12) * 45}deg)`);
    }
    const gone = still ? 0 : inout(seg(t, T.back, 0.45));
    const back = still ? 0 : glide(seg(t, T.back + 0.25, 0.8));
    op(el.fresh, down ? 1 - gone : 0);
    tf(el.fresh, `translateY(${r3(-DROP * (1 - p))}px)`);
    op(el.carry, still ? 0 : 1 - inout(seg(t, T.land + LIFT, 0.9)));
    op(el.freshTime, still ? 1 : out(seg(t, T.land + LIFT * 0.7, 0.3)));
    const shift = p * (1 - back);
    tf(el.rows, `translateY(${r3(L.rh * shift)}px)`);
  }
  const speaking = (t) => span(t, T.hold, T.release, 0.6, 1);

  window.Story = {
    T, render, speaking, layout,
    still(on) { still = on; },
    frames: [T.release - 0.05, T.land + 1.5],
  };
})();
