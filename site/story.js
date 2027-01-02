// The demo: the iPhone reads a phrase, then the Mac types it.
// Both sit on one tilted plane under a fixed camera. Only the focus moves.
// Every frame is a pure function of time, so the loop can pause or jump.
// The phone follows Mobile/src/screens and theme; the pill follows Mac/IndicatorPresence.swift.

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
  // Step response of a SwiftUI-style spring.
  const spring = (s, response, damping) => {
    if (s <= 0) return 0;
    const w = (2 * PI) / response;
    if (damping >= 1) return 1 - (1 + w * s) * exp(-w * s);
    const d = w * sqrt(1 - damping * damping);
    return 1 - exp(-damping * w * s) * (cos(d * s) + ((damping * w) / d) * sin(d * s));
  };

  const PROMPT = 'add tests for the checkout flow';
  // Words arrive in small, uneven bursts that fill the given span.
  const cues = (text, start, length) => {
    let at = 0;
    const list = text.split(' ').map((w, i) => { const c = { w, at }; at += 0.6 + 0.5 * abs(sin(i * 2.4 + 1)) + w.length * 0.05; return c; });
    const k = length / list.at(-1).at;
    return list.map((c) => ({ w: c.w, at: start + c.at * k }));
  };
  const RACK = 1.1;
  const T = { hold: 0.7, release: 3.6, rack: 4.05, type: 5.3, hide: 6.6, back: 8.8, end: 10 };
  const draft = cues(PROMPT, T.hold + 0.45, 2);
  const TYPE = 0.8;

  const el = {};
  for (const n of document.querySelectorAll('#scene [id]')) el[n.id.replace(/-(\w)/g, (_, c) => c.toUpperCase())] = n;
  const stage = $('stage');

  // Skip redundant style writes.
  const seen = new WeakMap();
  const set = (n, k, v) => {
    let m = seen.get(n); if (!m) seen.set(n, (m = {}));
    if (m[k] === v) return; m[k] = v;
    if (k === 'textContent') n.textContent = v; else n.style[k] = v;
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
  const caption = fillWords(el.caption, draft);
  const count = (list, t) => { let n = 0; while (n < list.length && t >= list[n].at) n++; return n; };
  const reveal = (spans, n) => spans.forEach((s, i) => set(s, 'display', i < n ? '' : 'none'));

  /* ---------- The iPhone ---------- */
  const PW = 440, INSET = PW * 0.042, GW = PW - 2 * INSET, K = GW / 402, PH = 874 * K + 2 * INSET;
  el.screen.style.transform = `scale(${K})`;
  el.phone.querySelector('.glass').style.height = `${874 * K}px`;
  el.device.style.width = `${PW}px`; el.device.style.height = `${PH}px`;
  el.body.innerHTML = '<i></i>'.repeat(14);
  const slices = [...el.body.children], cast = el.device.firstElementChild;
  const pill = Swarm.add(el.pill.querySelector('canvas'));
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
  const LENS = [1, 2.2, 4, 6.5, 10, 15];
  const steps = [...el.steps.children];
  const layers = LENS.map(() => el.lens.appendChild(document.createElement('i')));

  /* ---------- Layout ---------- */
  let L = null, still = false, drawn = -1, lit = -1;
  const offsetIn = (n, root) => { let x = 0, y = 0; for (; n && n !== root; n = n.offsetParent) { x += n.offsetLeft; y += n.offsetTop; } return { x, y }; };

  function layout() {
    const vw = stage.clientWidth, vh = stage.clientHeight;
    if (!vw || !vh) return;
    const narrow = vw < 600;
    // Turn the plane, then tip it back, without perspective.
    const tip = cos(rad(narrow ? 36 : 42)), yaw = rad(narrow ? -14 : -20), c = cos(yaw), s = sin(yaw);
    const m = [c, s * tip, -s, c * tip];
    const proj = (x, y) => [m[0] * x + m[2] * y, m[1] * x + m[3] * y];
    const det = m[0] * m[3] - m[1] * m[2];
    const unproj = (x, y) => [(m[3] * x - m[2] * y) / det, (m[0] * y - m[1] * x) / det];

    const W = narrow ? 370 : 620, H = narrow ? 320 : 330, P = narrow ? 0.5 : 0.6;
    $('scene').classList.toggle('narrow', narrow);
    px(el.shell, 'width', W); px(el.shell, 'height', H);
    set(el.typed, 'textContent', PROMPT);
    const f = offsetIn(el.field, el.shell), fw = el.field.offsetWidth;
    const textW = min(fw, el.typed.offsetWidth);
    const mac = [f.x + textW / 2, f.y + 14];
    const onPhone = (x, y) => [(INSET + x * K) * P, (INSET + y * K) * P];
    const pc = onPhone(201, 470);

    // The phone lies in front of the window, nearer the viewer.
    const wx = narrow ? mac[0] - 10 : f.x + textW + 40, wy = narrow ? H + 262 : mac[1] + 340;
    const dx = wx - pc[0], dy = wy - pc[1];
    tf(el.device, `translate(${dx}px,${dy}px) scale(${P})`);
    set(el.device, 'transformOrigin', '0 0');
    // Down in screen space, expressed in the plane.
    const [ux, uy] = unproj(0, 1);
    slices.forEach((n, i) => { const d = (slices.length - i) * 1.3; n.style.transform = `translate(${ux * d}px,${uy * d}px)`; });
    cast.style.transform = `translate(${ux * 60}px,${uy * 60}px)`;

    // Frame the two subjects; the rest runs off the stage.
    const pts = [
      proj(narrow ? f.x - 24 : 0, narrow ? f.y - 90 : 40), proj(f.x + textW + 40, f.y - (narrow ? 90 : 140)),
      proj(f.x + textW + 40, f.y + 90),
      ...[[0, 0], [PW, 0], [0, PH * (narrow ? 0.92 : 0.84)], [PW, PH * (narrow ? 0.92 : 0.84)]].map(([x, y]) => proj(dx + x * P, dy + y * P)),
    ];
    const xs = pts.map((p) => p[0]), ys = pts.map((p) => p[1]);
    const x0 = min(...xs), x1 = max(...xs), y0 = min(...ys), y1 = max(...ys);
    const foot = still || narrow ? 50 : 0, right = narrow ? 40 : 90;
    const z = min((vw - right) / (x1 - x0), (vh - foot) / (y1 - y0)) * (narrow ? 0.94 : 0.97);
    const ex = (vw - right) / 2 - ((x0 + x1) / 2) * z, ey = (vh - foot) / 2 - ((y0 + y1) / 2) * z;
    tf(el.cam, `matrix(${m.map((v) => (v * z).toFixed(5)).join(',')},${ex.toFixed(2)},${ey.toFixed(2)})`);
    const screen = (x, y) => { const [a, b] = proj(x, y); return [a * z + ex, b * z + ey]; };

    const A = screen(wx, wy), B = screen(...mac);
    // The sharp band runs along the lines of text.
    const fa = Math.round((Math.atan2(m[1], m[0]) * 180) / PI);
    const vx = sin(rad(fa)), vy = -cos(rad(fa)), len = abs(vw * vx) + abs(vh * vy);
    const along = ([x, y]) => len / 2 + (x - vw / 2) * vx + (y - vh / 2) * vy;
    const a = along(A), b = along(B), dist = b - a;
    const u = clamp(min(vw, vh) / 880, 0.5, 1.4);
    layers.forEach((n, i) => {
      const own = `blur(${(sqrt(LENS[i] ** 2 - (i ? LENS[i - 1] ** 2 : 0)) * u).toFixed(2)}px)`;
      n.style.webkitBackdropFilter = own; n.style.backdropFilter = own;
    });

    // The pill keeps to the stage's right edge, just below the window.
    const hs = narrow ? 1 : clamp(z * 0.75, 1, 1.5);
    tf(el.hud, `scale(${hs})`);
    const p = { x: (vw - 14) / hs - 16, y: clamp(B[1] + (narrow ? 40 : 170 * u), 120, vh - 160) / hs };
    L = { a, b, dist, fa, p, band: [dist * 0.32, dist * 0.2], k: 10 / (dist * 0.7) };
    drawn = -1; lit = -1;
    $('scene').classList.add('ready');
    $('scene').classList.toggle('still', still);
  }

  function focus(r) {
    const at = mix(L.a, L.b, r), d0 = mix(L.band[0], L.band[1], r), k = L.k, kn = k * 0.9;
    const q = (v) => `${v.toFixed(1)}px`;
    layers.forEach((n, i) => {
      const from = i ? LENS[i - 1] : 0, to = LENS[i];
      mask(n, `linear-gradient(${L.fa}deg,#000 ${q(at - d0 - to / kn)},transparent ${q(at - d0 - from / kn)},transparent ${q(at + d0 + from / k)},#000 ${q(at + d0 + to / k)})`);
    });
    // Far from the focus the scene sinks into the light behind it.
    const h0 = d0 + L.dist * 0.25, h1 = d0 + L.dist * 1.5;
    mask(el.world, `linear-gradient(${L.fa}deg,rgba(0,0,0,.6) ${q(at - h1)},#000 ${q(at - h0)},#000 ${q(at + h0)},rgba(0,0,0,.5) ${q(at + h1)})`);
  }

  function render(t) {
    if (!L) return;
    const r = still ? (t >= T.rack ? 1 : 0) : glide(seg(t, T.rack, RACK)) * (1 - glide(seg(t, T.back, RACK)));
    focus(r);
    steps.forEach((n, i) => {
      const on = clamp((i ? r : 1 - r) * 2 - 1);
      op(n, on);
      tf(n, `translateY(${r3((1 - on) * 6)}px)`);
    });

    // iPhone
    const held = inout(seg(t, T.hold, 0.2)) * (1 - inout(seg(t, T.release, 0.2)));
    const done = inout(seg(t, T.release, 0.2)) * (1 - inout(seg(t, T.type, 0.2)));
    op(el.gHold, held); op(el.gDone, done); op(el.gIdle, 1 - held - done);
    const n = count(draft, t);
    reveal(caption, t < T.type + 0.3 ? n : 0);
    op(el.caption, out(seg(t, draft[0].at, 0.16)) * (1 - out(seg(t, T.type, 0.16))));
    const level = r3(still ? (t < T.release ? 1 : 0) : out(seg(t, T.hold, 0.45)) * (1 - inout(seg(t, T.release, 0.4))));
    if (level !== lit) { lit = level; drawTouch(level); }
    const tick = still ? -2 - r : Math.floor(t * 30);
    if (tick !== drawn) {
      drawn = tick;
      // Close the loop by easing the clock back while the phone is out of focus.
      const clock = t < T.type + 1 ? t : t - T.end;
      wave.draw(still ? 1.3 : 12 + clock, still ? 1 - r : span(t, T.hold, T.release, 0.4, 0.4));
    }

    // Mac
    const gone = inout(seg(t, T.back + 0.3, 0.4));
    const n2 = gone >= 1 ? 0 : Math.round(PROMPT.length * seg(t, T.type, TYPE));
    set(el.typed, 'textContent', PROMPT.slice(0, n2));
    op(el.typed, 1 - gone);
    op(el.ghost, n2 ? 0 : t > T.type ? out(seg(t, T.back + 0.7, 0.3)) : 1);
    op(el.send, mix(0.2, 1, out(seg(t, T.type, 0.2)) * (1 - gone)));
    const since = t < T.type ? t + T.end - T.type - TYPE : max(0, t - T.type - TYPE);
    op(el.caret, (still || since % 1.05 < 0.56) && (gone === 0 || gone >= 1) ? 1 : 0);

    // The pill slides out of its edge and unfolds along it.
    const o = still ? 1 : max(0, spring(t - T.hold, 0.42, 0.78) - spring(t - T.hide, 0.3, 1));
    const a = still ? 1 : seg(t, T.hold, 0.15) * (1 - seg(t, T.hide + 0.1, 0.2));
    op(el.pill, a);
    if (a > 0) {
      const pw = mix(14, 32, o), ph = mix(30, 98, o), slide = (1 - o) * 14;
      px(el.pill, 'width', pw); px(el.pill, 'height', ph);
      tf(el.pill, `translate(${r3(L.p.x - pw / 2 + slide)}px,${r3(L.p.y - ph / 2)}px)`);
      op(el.pill.firstChild, clamp(o * 1.4 - 0.3));
      pill.draw(still ? 1.3 : t - T.hold, still ? 1 : 1 - inout(seg(t, T.release, 0.4)) * 0.7);
    }
  }
  const speaking = (t) => span(t, T.hold, T.release, 0.6, 1);

  window.Story = {
    T, render, speaking, layout,
    still(on) { still = on; },
    frames: [T.release - 0.05, T.hide - 0.05],
  };
})();
