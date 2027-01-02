// The demo: the iPhone reads a phrase and it lands in History on the Mac.
// The Mac app has no window. Its content sits on the page and the iPhone stands upright on the right.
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
    ['Why is the build failing on main?', '9:32'],
    ['Move the design review to Thursday', '9:14'],
    ['Rename this helper and update every caller', '8:57'],
    ['Add a dark mode toggle to settings', '8:40'],
    ['Cache the search results for five minutes', '8:21'],
    ['Looks good to me, ship it.', '8:05'],
    ['Split this component into two smaller ones', '7:48'],
    ['Write a summary of yesterday’s incident', '7:30'],
    ['Move the retry logic into the client', '7:12'],
    ['Find where this token gets refreshed', '7:04'],
    ['Open a draft PR with these changes', '6:58'],
    ['Bump the timeout to thirty seconds', '6:51'],
    ['Revert the last commit on this branch', '6:45'],
    ['Explain what this regex matches', '6:40'],
    ['Add pagination to the orders table', '6:32'],
    ['Check why this test is flaky', '6:25'],
  ];
  // Words arrive in small, uneven bursts that fill the given span.
  const cues = (text, start, length) => {
    let at = 0;
    const list = text.split(' ').map((w, i) => { const c = { w, at }; at += 0.6 + 0.5 * abs(sin(i * 2.4 + 1)) + w.length * 0.05; return c; });
    const k = length / list.at(-1).at;
    return list.map((c) => ({ w: c.w, at: start + c.at * k }));
  };
  // Each word shows on the iPhone first and reaches the Mac a moment later.
  const LAG = 0.45, LIFT = 0.7;
  const T = { hold: 0.7, release: 4.6, land: 5.3, back: 8.8, end: 10 };
  const draft = cues(PROMPT, T.hold + 0.4, 2.6);

  const el = {};
  for (const n of document.querySelectorAll('#scene [id]')) el[n.id.replace(/-(\w)/g, (_, c) => c.toUpperCase())] = n;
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
  el.rows.innerHTML = HISTORY.map(([p, at]) => `<div class="row"><time>${at}</time><span>${p}</span></div>`).join('');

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

  function layout() {
    const vw = stage.clientWidth, vh = stage.clientHeight;
    if (!vw || !vh) return;
    const narrow = !matchMedia('(min-width: 1000px)').matches;
    const ph = narrow ? vh - 308 - (still ? 52 : 0) : min(vh, (vw * 0.4 * PH) / PW);
    const P = ph / PH;
    px(el.slot, 'width', PW * P);
    tf(el.device, `translateY(${narrow ? 0 : ((vh - ph) / 2).toFixed(1)}px) scale(${P.toFixed(4)})`);
    L = { rh: el.fresh.offsetHeight, wire: el.wire.offsetWidth };
    drawn = -1; lit = -1;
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

    // The link carries each word from the iPhone to the page.
    const reading = inout(seg(t, T.hold + 0.1, 0.3)) * (1 - inout(seg(t, T.release + 0.1, 0.25)));
    const finishing = inout(seg(t, T.release + 0.1, 0.25)) * (1 - inout(seg(t, T.land + 0.1, 0.4)));
    op(el.sLive, reading); op(el.sDone, finishing); op(el.sIdle, 1 - reading - finishing);
    op(el.wireOn, reading + finishing * 0.5);
    let beat = 0, at = 0;
    for (let i = 0; i < draft.length; i += 2) {
      const u = seg(t, draft[i].at - 0.1, LAG + 0.25);
      if (u > 0 && u < 1) { at = u; beat = sin(u * Math.PI); }
    }
    op(el.pulse, still ? 0 : beat);
    tf(el.pulse, `translateX(${r3((L.wire - 80) * (1 - at))}px)`);

    // Mac: the draft fills in, then settles into History.
    const landed = t >= T.land;
    const p = !landed ? 0 : still ? 1 : lift(seg(t, T.land, LIFT));
    const gone = still ? 0 : inout(seg(t, T.back, 0.5));
    const back = still ? 0 : glide(seg(t, T.back + 0.2, 0.8));
    op(el.hint, landed ? out(seg(t, T.land + 0.5, 0.7)) : 1 - inout(seg(t, T.hold + 0.1, 0.35)));
    const away = still ? p : inout(seg(t, T.land, 0.35));
    op(el.draft, t < draft[0].at + LAG ? 0 : 1 - away);
    tf(el.draft, `translateY(${r3(18 * away)}px)`);
    draft.forEach((c, i) => {
      const a = still ? 1 : out(seg(t, c.at + LAG, 0.35));
      const cool = still ? 1 : inout(seg(t, c.at + LAG + 0.3, 0.7));
      op(live[i], a);
      tf(live[i], `translateX(${r3(12 * (1 - a))}px)`);
      set(live[i], 'color', `rgb(${Math.round(mix(102, 23, cool))},${Math.round(mix(64, 22, cool))},${Math.round(mix(255, 43, cool))})`);
    });
    op(el.fresh, seg(p, 0.35, 0.6) * (1 - gone));
    tf(el.fresh, `translateY(${r3(-16 * (1 - p))}px)`);
    const warm = still ? 0 : 1 - inout(seg(t, T.land + 1.2, 1.2));
    set(el.fresh, 'color', `rgb(${Math.round(mix(23, 102, warm))},${Math.round(mix(22, 64, warm))},${Math.round(mix(43, 255, warm))})`);
    tf(el.rows, `translateY(${r3(L.rh * p * (1 - back))}px)`);
  }
  const speaking = (t) => span(t, T.hold, T.release, 0.6, 1);

  window.Story = {
    T, render, speaking, layout,
    still(on) { still = on; },
    frames: [T.release - 0.05, T.land + 1.5],
  };
})();
