// The demo: the iPhone reads a phrase and it lands in History on the Mac.
// The Mac window lies tilted across the top left and the iPhone stands upright on the right.
// The camera is fixed. Only the focus moves.
// Every frame is a pure function of time, so the loop can pause or jump.
// Sizes and motion follow Mac/DesktopStyle.swift, StatusBox*.swift, PhraseLift.swift and Mobile/src.

(function () {
  const { sin, cos, exp, abs, min, max, hypot, sqrt, PI } = Math;
  const $ = (id) => document.getElementById(id);
  const clamp = (x, a = 0, b = 1) => min(b, max(a, x));
  const seg = (t, a, d) => clamp((t - a) / d);
  const mix = (a, b, x) => a + (b - a) * x;
  const out = (x) => 1 - (1 - x) ** 3;
  const inout = (x) => (x < 0.5 ? 4 * x * x * x : 1 - (-2 * x + 2) ** 3 / 2);
  const glide = (x) => x * x * x * (x * (6 * x - 15) + 10);
  const span = (t, a, b, i, o = i) => inout(seg(t, a, i)) * (1 - inout(seg(t, b, o)));
  const rad = (d) => (d * PI) / 180;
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
    ['Can we move the design review to Thursday afternoon?', '9:14 AM'],
    ['Rename this helper and update every caller', '8:57 AM'],
    ['I’ll send over the notes after lunch.', '8:40 AM'],
    ['Add a dark mode toggle to the settings page', '8:21 AM'],
    ['That sounds great, let’s go with the second option.', '8:05 AM'],
    ['Cache the search results for five minutes', '7:48 AM'],
    ['Remind me to push my branch before the weekend', '7:30 AM'],
    ['Split this component into two smaller ones', '7:12 AM'],
    ['Write a short summary of yesterday’s incident', 'Dec 31'],
    ['Looks good to me, ship it.', 'Dec 31'],
    ['Move the retry logic into the client', 'Dec 31'],
  ];
  // Words arrive in small, uneven bursts that fill the given span.
  const cues = (text, start, length) => {
    let at = 0;
    const list = text.split(' ').map((w, i) => { const c = { w, at }; at += 0.6 + 0.5 * abs(sin(i * 2.4 + 1)) + w.length * 0.05; return c; });
    const k = length / list.at(-1).at;
    return list.map((c) => ({ w: c.w, at: start + c.at * k }));
  };
  const RACK = 1.1, LIFT = 0.5;
  const T = { hold: 0.7, rack: 3.3, release: 4.4, land: 5.1, back: 8.7, end: 10 };
  const draft = cues(PROMPT, T.hold + 0.4, 2.7);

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
  const mask = (n, v) => { set(n, 'webkitMaskImage', v); set(n, 'maskImage', v); };

  const fillWords = (n, list) => {
    n.innerHTML = list.map((c, i) => `<span>${i ? ' ' : ''}${c.w}</span>`).join('');
    return [...n.children];
  };
  const count = (list, t) => { let n = 0; while (n < list.length && t >= list[n].at) n++; return n; };
  const reveal = (spans, n) => spans.forEach((s, i) => set(s, 'display', i < n ? '' : 'none'));

  const caption = fillWords(el.caption, draft), live = fillWords(el.draft, draft);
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

  /* ---------- The lens ---------- */
  // Stacked blurs, each starting further from the focus. Widths add up as squares.
  const LENS = [1, 2.2, 4, 6.5, 10];
  const layers = LENS.map(() => el.lens.appendChild(document.createElement('i')));

  /* ---------- Layout ---------- */
  let L = null, still = false, drawn = -1, lit = -1, focused = '';
  const intro = document.querySelector('.intro');

  function layout() {
    const vw = stage.clientWidth, vh = stage.clientHeight;
    if (!vw || !vh) return;
    const narrow = !matchMedia('(min-width: 1000px)').matches;
    // Turn the plane, then tip it back, without perspective.
    const tip = cos(rad(narrow ? 26 : 32)), yaw = rad(narrow ? 8 : 11), c = cos(yaw), s = sin(yaw);
    const m = [c, s * tip, -s, c * tip];
    const proj = (x, y) => [m[0] * x + m[2] * y, m[1] * x + m[3] * y];

    // The upright iPhone on the right.
    const foot = still && narrow ? 56 : 0;
    const ph = narrow ? min(vh * 0.56, 480) : min(vh * 0.8, vw * 0.54);
    const P = ph / PH, pw = PW * P;
    const px0 = narrow ? (vw - pw) / 2 + vw * 0.1 : vw - pw - clamp(vw * 0.075, 48, 220);
    const py0 = narrow ? vh - ph - 24 - foot : (vh - ph) / 2 + vh * 0.02;
    tf(el.device, `translate(${px0.toFixed(1)}px,${py0.toFixed(1)}px) scale(${P.toFixed(4)})`);

    // The Mac window across the top left, its right edge just meeting the iPhone.
    const ct = narrow ? vh : intro.offsetTop;
    const z = narrow ? clamp(vw / 400, 0.9, 1.5) : clamp(min(vw / 960, vh / 600, (ct - 40) / 230), 0.95, 2);
    const side = narrow ? 0 : 150;
    el.side.hidden = narrow; el.shell.classList.toggle('bare', narrow);
    const left = narrow ? 14 + 180 * z * s : max(intro.offsetLeft + 10, 300 * z * s);
    const W = narrow ? (vw - 30) / z / c : (px0 + pw * 0.16 - left) / z / c;
    px(el.shell, 'width', W); px(el.shell, 'height', 900);
    const [, ry] = proj(W, 0);
    const ex = left, ey = (narrow ? 14 : max(24, vh * 0.05)) - min(0, ry) * z;
    tf(el.cam, `matrix(${m.map((v) => (v * z).toFixed(5)).join(',')},${ex.toFixed(2)},${ey.toFixed(2)})`);

    // The sharp band runs along the lines of text.
    const fa = Math.round((Math.atan2(m[1], m[0]) * 180) / PI);
    const vx = sin(rad(fa)), vy = -cos(rad(fa)), len = abs(vw * vx) + abs(vh * vy);
    const along = (x, y) => { const [a, b] = proj(x, y); return len / 2 + (a * z + ex - vw / 2) * vx + (b * z + ey - vh / 2) * vy; };
    const cx = side + 200, top = along(cx, 40 + 50), row = along(cx, 40 + 96 + 10);
    const u = clamp(z / 1.5, 0.55, 1.3);
    layers.forEach((n, i) => {
      const own = `blur(${(sqrt(LENS[i] ** 2 - (i ? LENS[i - 1] ** 2 : 0)) * u).toFixed(2)}px)`;
      n.style.webkitBackdropFilter = own; n.style.backdropFilter = own;
    });
    // Older phrases dissolve into the page and clear the space around the copy.
    const q = (v) => `${v.toFixed(0)}px`;
    const from = along(cx, 136 + (narrow ? 60 : 160)), to = along(cx, 136 + (narrow ? 200 : 560));
    let fade = `linear-gradient(${fa}deg,transparent ${q(to)},rgba(0,0,0,.22) ${q(mix(to, from, 0.3))},rgba(0,0,0,.62) ${q(mix(to, from, 0.65))},#000 ${q(from)})`;
    if (!narrow) {
      const r = document.createRange(); r.selectNodeContents(intro.querySelector('h1'));
      const right = r.getBoundingClientRect().right, ch = vh - ct;
      // Keep the newest phrase clear of the fade.
      const keep = proj(side + 28, 136 + el.fresh.offsetHeight)[1] * z + ey;
      const edge = max(ct - 14, keep + 50), up = min(ch * 0.5, edge - keep), inner = (ch / (ch + up)) * 100;
      fade += `,radial-gradient(${q(right * 1.15)} ${q(ch + up)} at ${q(right * 0.5)} ${q(edge + ch)},transparent ${inner.toFixed(1)}%,rgba(0,0,0,.45) ${mix(inner, 100, 0.5).toFixed(1)}%,#000 100%)`;
    }
    mask(el.world, fade);

    const rh = el.fresh.offsetHeight;
    L = { top, row, fa, z, rh };
    drawn = -1; lit = -1; focused = '';
    $('scene').classList.add('ready');
  }

  // While the iPhone reads, the window rests out of focus. Then its status box sharpens.
  function focus(r, d) {
    const key = `${r3(r)},${r3(d)}`;
    if (key === focused) return;
    focused = key;
    const { fa, z } = L, at = mix(L.top, L.row, d), d0 = mix(-120, 80, r) * z, k = 10 / (360 * z);
    const q = (v) => `${v.toFixed(1)}px`;
    layers.forEach((n, i) => {
      const from = i ? LENS[i - 1] : 0, to = LENS[i];
      const lo = d0 + from / k, hi = d0 + to / k;
      // Once a step covers the focus itself, it blurs everything.
      const a = clamp(-lo / (hi - lo));
      mask(n, hi <= 0 ? 'none' : `linear-gradient(${fa}deg,#000 ${q(at - hi)},rgba(0,0,0,${r3(a)}) ${q(at - max(0, lo))},rgba(0,0,0,${r3(a)}) ${q(at + max(0, lo))},#000 ${q(at + hi)})`);
    });
    set(el.cam, 'opacity', r3(mix(0.9, 1, r)));
  }

  function render(t) {
    if (!L) return;
    const r = still ? (t >= T.land ? 1 : 0) : glide(seg(t, T.rack, RACK)) * (1 - glide(seg(t, T.back, RACK)));
    focus(r, still ? 1 : glide(seg(t, T.land - 0.1, 0.8)) * (1 - glide(seg(t, T.back, RACK))));

    // iPhone
    const held = inout(seg(t, T.hold, 0.2)) * (1 - inout(seg(t, T.release, 0.2)));
    const done = inout(seg(t, T.release, 0.2)) * (1 - inout(seg(t, T.land, 0.2)));
    op(el.gHold, held); op(el.gDone, done); op(el.gIdle, 1 - held - done);
    const n = count(draft, t);
    reveal(caption, t < T.land + 0.3 ? n : 0);
    op(el.caption, out(seg(t, draft[0].at, 0.16)) * (1 - out(seg(t, T.land, 0.16))));
    const level = r3(still ? (t < T.release ? 1 : 0) : out(seg(t, T.hold, 0.45)) * (1 - inout(seg(t, T.release, 0.4))));
    if (level !== lit) { lit = level; drawTouch(level); }
    const tick = still ? -2 - r : Math.floor(t * 30);
    if (tick !== drawn) {
      drawn = tick;
      // Close the loop by easing the clock back while the phone is out of focus.
      const clock = t < T.land + 1 ? t : t - T.end;
      wave.draw(still ? 1.3 : 12 + clock, still ? 1 - r : span(t, T.hold, T.release, 0.4, 0.4));
    }

    // Mac: the same draft fills the status box, then drops into History.
    const landed = t >= T.land;
    const reading = landed ? 0 : inout(seg(t, T.hold, 0.25));
    const p = !landed ? 0 : still ? 1 : lift(seg(t, T.land, LIFT));
    const gone = still ? 0 : inout(seg(t, T.back + 0.4, 0.6));
    op(el.fillOn, landed ? 1 - seg(p, 0.3, 0.6) : reading);
    op(el.idleBox, landed ? out(seg(t, T.land + LIFT * 0.5, 0.3)) : 1 - seg(t, T.hold, 0.12));
    op(el.live, landed ? 0 : out(seg(t, T.hold + 0.08, 0.22)));
    op(el.hinting, 1 - seg(t, draft[0].at, 0.1));
    draft.forEach((c, i) => op(live[i], out(seg(t, c.at, 0.14))));
    const dec = inout(seg(t, T.release, 0.2));
    op(el.bars, 1 - dec); op(el.spin, dec);
    if (t > T.hold && t < T.release + 0.2) {
      const lv = 0.5 + 0.5 * sin(t * 9) * sin(t * 3.1), o = 0.5 + 0.5 * sin(t * 11 + 1) * sin(t * 2.3);
      [4 + 3 * lv, 8 + 5 * lv, 12 + 5 * o, 7 + 3 * o + 4 * lv, 4 + 2 * lv].forEach((b, i) => px(bars[i], 'height', b));
    }
    if (t > T.release && !landed) tf(el.spin, `rotate(${Math.floor(t * 12) * 45}deg)`);

    op(el.fresh, landed ? 1 - gone : 0);
    tf(el.fresh, `translateY(${r3(-96 * (1 - p))}px)`);
    px(el.lift, 'bottom', -max(0, 84 - L.rh) * (1 - p));
    op(el.lift, 1 - 0.5 * (still ? 1 : out(seg(t, T.land + LIFT + 0.5, 0.9))));
    op(el.freshTime, still ? 1 : out(seg(t, T.land + LIFT, 0.24)));
    tf(el.rows, `translateY(${r3((L.rh + 2) * p * (1 - gone))}px)`);
  }
  const speaking = (t) => span(t, T.hold, T.release, 0.6, 1);

  window.Story = {
    T, render, speaking, layout,
    still(on) { still = on; },
    frames: [T.release - 0.05, T.land + 1],
  };
})();
