// The demo: the iPhone reads a silent phrase, then the Mac types it.
// Every frame is a pure function of time, so the loop can pause or jump.
// The iPhone follows Mobile/src and the pill follows Mac/IndicatorPresence.swift.

(function () {
  const { sin, cos, exp, abs, min, max, hypot, PI } = Math;
  const $ = (id) => document.getElementById(id);
  const clamp = (x, a = 0, b = 1) => min(b, max(a, x));
  const seg = (t, a, d) => clamp((t - a) / d);
  const mix = (a, b, x) => a + (b - a) * x;
  const out = (x) => 1 - (1 - x) ** 3;
  const inout = (x) => (x < 0.5 ? 4 * x * x * x : 1 - (-2 * x + 2) ** 3 / 2);
  const glide = (x) => x * x * x * (x * (6 * x - 15) + 10);
  const smooth = (a, b, x) => { const t = clamp((x - a) / (b - a)); return t * t * (3 - 2 * t); };
  const span = (t, a, b, i, o = i) => inout(seg(t, a, i)) * (1 - inout(seg(t, b, o)));
  // Step response of a SwiftUI-style spring.
  const spring = (s, response, damping) => {
    if (s <= 0) return 0;
    const w = (2 * PI) / response;
    if (damping >= 1) return 1 - (1 + w * s) * exp(-w * s);
    const d = w * Math.sqrt(1 - damping * damping);
    return 1 - exp(-damping * w * s) * (cos(d * s) + ((damping * w) / d) * sin(d * s));
  };

  const PHRASE = 'add tests for the checkout flow';
  const T = { hold: 0.7, reveal: 3.9, move: 1.3, release: 5.5, done: 6.15, hide: 6.7, leave: 8.9, cut: 9.4, end: 10 };
  // Words arrive in small, uneven bursts.
  const words = PHRASE.split(' ');
  const cues = (() => {
    let at = 0;
    const list = words.map((w, i) => { const c = at; at += 0.6 + 0.5 * abs(sin(i * 2.4 + 1)) + w.length * 0.05; return c; });
    return list.map((c) => T.hold + 0.5 + (c / list.at(-1)) * 2.3);
  })();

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

  const typed = words.map((w, i) => { const s = document.createElement('span'); s.textContent = (i ? ' ' : '') + w; el.typed.append(s); return s; });
  const pill = Swarm.add(el.pill.querySelector('canvas'));
  const wave = Swarm.add(el.wave, true);
  // Slabs under the face give the tilted iPhone its thickness.
  const slabs = [...Array(6)].map((_, i) => {
    if (!i) return el.edge;
    const s = el.edge.cloneNode(); s.removeAttribute('id'); s.classList.add('mid'); el.phone.before(s); return s;
  });

  /* ---------- The iPhone's reading light ---------- */
  const SW = 402, SH = 874, PW = SW / 0.916, PH = SH + PW * 0.084, TX = 201, TY = 615;
  el.touchArt.width = SW / 2; el.touchArt.height = SH / 2;
  const g = el.touchArt.getContext('2d');
  g.setTransform(0.5, 0, 0, 0.5, 0, 0);
  const rgba = (c, a) => `rgba(${c.map((v) => Math.round(v * 255))},${r3(clamp(a))})`;
  const FIELD = [[0, [0.8, 0.74, 1], 1], [0.22, [0.86, 0.83, 1], 1], [0.45, [0.92, 0.92, 1], 1], [0.68, [0.96, 0.96, 1], 1], [1, [1, 1, 1], 1]];
  const GLINT = [[0, [0.62, 0.82, 1], 1], [0.23, [0.7, 0.87, 1], 0.89], [0.57, [0.78, 0.91, 1], 0.35], [1, [0.78, 0.91, 1], 0]];
  const CORE = [0.36, 0.6, 1], RIM = [0.36, 0.58, 1];
  function glow(stops, r, a) {
    if (r <= 0 || a <= 0) return;
    const grad = g.createRadialGradient(TX, TY, 0, TX, TY, r);
    for (const [o, c, al] of stops) grad.addColorStop(o, rgba(c, al));
    g.globalAlpha = clamp(a); g.fillStyle = grad; g.fillRect(0, 0, SW, SH);
  }
  const curve = (c, R, f) => [...Array(17)].map((_, i) => [i / 16, c, i === 16 ? 0 : f((i / 16) * R)]);
  function drawLight(t) {
    g.globalAlpha = 1; g.fillStyle = '#fff'; g.fillRect(0, 0, SW, SH);
    const s = t - T.hold;
    if (s <= 0) return;
    const off = still ? (t < T.release ? 1 : 0) : 1 - clamp(spring(t - T.release, 0.4, 1));
    if (off < 0.005) return;
    const depth = 0.62 * (1 - exp(-s / 0.9)) + 0.2;
    const grow = still ? 1 : spring(s, 0.42, 0.7);
    const breath = still ? 1 : 1 + 0.025 * sin((s / 3.2) * 2 * PI);
    const reach = 0.16 * mix(0.7, 1.45, depth) * grow * breath * mix(0.6, 1, off);
    const vis = min(1, reach / (0.16 * 0.7)) * off, radius = hypot(SW, SH) * 1.24 * reach;
    glow(FIELD, radius, vis);
    glow(GLINT, radius * 0.53, vis * (1 - 0.44 * min(reach, 1)));
    const r = mix(28, 54, depth) * 1.15 * (still ? 1 : spring(s, 0.3, 0.62)), R = r * 4;
    glow(curve(CORE, R, (d) => {
      const u = d / r, rim = (d - r * 0.85) / (r * (0.32 + 0.2 * depth));
      const bloom = exp(-u * u * 0.3) * (0.1 + 0.32 * depth), body = exp(-u * u * (1.5 - 0.3 * depth)) * (0.7 + 0.3 * depth) * 0.75;
      const edge = exp(-rim * rim) * (1 - 0.7 * depth) * 0.35;
      return 0.72 * (1 - (1 - bloom) * (1 - body) * (1 - edge)) * min(1, (4 - u) / 1.5);
    }), R, off);
    const k = s / 0.6;
    if (!still && k < 1) {
      const rr = mix(28, 130, out(k)), w = 8 + rr * 0.3, M = rr + 2 * w;
      glow(curve(RIM, M, (d) => (exp(-(((d - rr) / w) ** 2)) + 0.35 * (1 - smooth(0, rr, d))) * 0.5), M, 1 - k);
    }
  }

  /* ---------- Layout ---------- */
  let L = null, shown = -1, landed = -1, drawn = '';
  const lens = [...el.lens.children], BLUR = [0.8, 1.6, 2.8, 4.4, 6.5];
  const mask = (n, v) => { set(n, 'maskImage', v); set(n, 'webkitMaskImage', v); };

  function layout() {
    const vw = stage.clientWidth, vh = stage.clientHeight;
    if (!vw || !vh) return;
    const narrow = vw < 640;
    el.cam.classList.toggle('narrow', narrow);
    const foot = still || (narrow && matchMedia('(hover: none)').matches) ? 44 : 0;
    const H = vh - foot, cx = vw / 2, cy = H / 2;

    // The wide view, in its own units around the group's center.
    const win = narrow ? { w: 300, h: 196 } : { w: 580, h: 376 };
    const ph = narrow ? 300 : 520, pw = (ph / PH) * PW, gap = narrow ? 26 : 60;
    const gw = narrow ? win.w : pw + gap + win.w * 1.05, gh = narrow ? win.h + gap + ph : ph;
    const ps = narrow ? 0.8 : clamp(vw / 800, 0.9, 1.4), edge = narrow ? 8 : 14;
    const side = edge + 32 * ps + (narrow ? 10 : 36);
    const s = min(1.5, (vw - (narrow ? 56 : 2 * side)) / gw, (H - (narrow ? 40 : 120)) / gh);
    const at = narrow
      ? { win: [0, -gh / 2 + win.h / 2], phone: [0, gh / 2 - ph / 2] }
      : { win: [gw / 2 - win.w * 0.55, 0], phone: [-gw / 2 + pw / 2, 0] };
    px(el.shell, 'width', win.w); px(el.shell, 'height', win.h);

    typed.forEach((n) => (n.style.display = ''));
    const field = el.typed.parentNode; field.style.minHeight = '';
    field.style.minHeight = `${field.offsetHeight}px`;
    landed = -1;

    // The opening view is never smaller than the wide one, so the move only pulls back.
    const far = (ph * s) / PH, near = max(far, min((H * (narrow ? 0.9 : 0.94)) / PH, (vw * 0.8) / PW));
    L = {
      vw, vh, cx, cy, s, win, narrow, ps,
      near: { x: cx, y: cy, z: near },
      far: { x: cx + at.phone[0] * s, y: cy + at.phone[1] * s, z: far },
      to: { x: cx + at.win[0] * s, y: cy + at.win[1] * s },
      p: { x: vw - edge - 16 * ps, y: narrow ? cy + at.phone[1] * s : cy },
    };

    const u = (near * PH) / 860;
    lens.forEach((n, i) => {
      const b = `blur(${(Math.sqrt(BLUR[i] ** 2 - (i ? BLUR[i - 1] : 0) ** 2) * u).toFixed(2)}px)`;
      set(n, 'backdropFilter', b); set(n, 'webkitBackdropFilter', b);
    });
    // Focus sits between the wave and the caption. The far end of the iPhone softens more than the near end.
    const f = cy + (500 / SH - 0.5) * PH * near * 0.86, d0 = 140 * u, k = 0.04 / u, kn = k * 0.5;
    const q = (y) => `${Math.round(y)}px`;
    lens.forEach((n, i) => {
      const from = i ? BLUR[i - 1] : 0, to = BLUR[i];
      mask(n, `linear-gradient(180deg,#000 ${q(f - d0 - to / k)},transparent ${q(f - d0 - from / k)},transparent ${q(f + d0 + from / kn)},#000 ${q(f + d0 + to / kn)})`);
    });
    drawn = '';
    el.cam.classList.add('ready');
  }

  const rad = (d) => (d * PI) / 180;
  // Turned in its own plane, then tipped back, and drawn without perspective.
  const plane = (x, y, z, pitch, yaw, w = PW, h = PH) => {
    const tip = cos(rad(pitch)), c = cos(rad(yaw)), n = sin(rad(yaw));
    const m = [z * c, z * n * tip, -z * n, z * c * tip];
    return `matrix(${m.map((v) => v.toFixed(5))},${(x - (m[0] * w + m[2] * h) / 2).toFixed(2)},${(y - (m[1] * w + m[3] * h) / 2).toFixed(2)})`;
  };

  function render(time) {
    if (!L) return;
    // The loop point hides inside a fade, so the first frame already shows the iPhone.
    const t = time >= T.cut ? time - T.end : time;
    const seen = still ? 1 : out(seg(t, T.cut - T.end, 0.6)) * (1 - inout(seg(t, T.leave, T.cut - T.leave)));
    const m = still ? (t >= T.reveal ? 1 : 0) : glide(seg(t, T.reveal, T.move));

    // iPhone
    const drift = still ? 0 : seg(t, T.cut - T.end, T.reveal + T.move - (T.cut - T.end));
    const tilt = still ? 0 : 1 - m;
    const pitch = (L.narrow ? 22 : 30) * tilt, yaw = mix(-15, -11, drift) * tilt;
    const z = L.near.z * (L.far.z / L.near.z) ** m;
    const x = mix(L.near.x, L.far.x, m), y = mix(L.near.y + mix(8, -8, drift) * (still ? 0 : 1), L.far.y, m);
    op(el.rig, seen);
    const place = (dy) => `${plane(x, y + dy, z, pitch, yaw)}`;
    tf(el.phone, place(0));
    const thick = 24 * z * sin(rad(pitch));
    slabs.forEach((n, i) => { if (i) op(n, thick > 0.5 ? 1 : 0); tf(n, place(thick * (1 - i / slabs.length))); });
    phone(t);

    op(el.lens, tilt * seen * (1 - smooth(0, 0.6, m)));

    // Mac
    const a = still ? m : out(seg(t, T.reveal + 0.5, 0.8)) * seen;
    op(el.shell, a);
    if (a > 0) {
      const e = still ? 0 : 1 - out(seg(t, T.reveal + 0.45, 1.3));
      const wx = L.to.x + (L.narrow ? 0 : 90 * e * L.s), wy = L.to.y + (L.narrow ? -30 : 20) * e * L.s;
      tf(el.shell, plane(wx, wy, L.s, 24 * e, -10 * e, L.win.w, L.win.h));
      set(el.shell, 'filter', e > 0.02 ? `blur(${(e * 14).toFixed(1)}px)` : 'none');
      mac(t);
    } else op(el.pill, 0);
  }
  const speaking = (t) => span(t, T.hold, T.release, 0.6, 1);

  function phone(t) {
    let n = 0; while (n < cues.length && t >= cues[n]) n++;
    if (n !== shown) { shown = n; el.caption.textContent = words.slice(0, n).join(' '); }
    op(el.caption, still ? 1 : out(seg(t, cues[0], 0.16)));
    const hold = seg(t, T.hold, 0.2), rel = seg(t, T.release, 0.2), done = seg(t, T.done, 0.2);
    op(el.idle, 1 - hold + done); op(el.holding, hold * (1 - rel)); op(el.finishing, rel * (1 - done));
    op(el.chev, hold * (1 - rel));
    tf(el.chev, `scale(${r3(still ? 1 : mix(0.8, 1, spring(t - T.hold, 0.36, 0.55)))})`);

    const key = still ? 's' + t : Math.floor(t * 60);
    if (key === drawn) return;
    drawn = key;
    drawLight(t);
    // Almost still at rest, moving gently while reading.
    const live = still ? 1 : span(t, T.hold, T.release, 0.4, 0.6);
    wave.draw(still ? 1.5 : 0.12 * t + 0.9 * clamp(t - T.hold, 0, T.release - T.hold + 0.3), live);
  }

  function mac(t) {
    // The finished phrase lands at the cursor in one quick run.
    const n = still ? words.length : clamp(Math.floor((t - T.done) / 0.07) + 1, 0, words.length);
    if (n !== landed) { landed = n; typed.forEach((s, i) => (s.style.display = i < n ? '' : 'none')); }
    op(el.ghost, n ? 0 : 1);
    op(el.send, mix(0.2, 1, still ? 1 : out(seg(t, T.done, 0.2))));
    const since = t - (n ? T.done + n * 0.07 : T.reveal + 0.6);
    op(el.caret, still || since < 0 || since % 1.06 < 0.56 ? 1 : 0);

    // The pill slides out of its edge and unfolds along it.
    const from = T.reveal + 0.9;
    const o = still ? 1 : max(0, spring(t - from, 0.42, 0.78) - spring(t - T.hide, 0.3, 1));
    const a = still ? 1 : seg(t, from, 0.15) * (1 - seg(t, T.hide + 0.1, 0.2));
    op(el.pill, a);
    if (a > 0) {
      const w = mix(14, 32, o), h = mix(30, 98, o), slide = (1 - o) * 14;
      px(el.pill, 'width', w); px(el.pill, 'height', h);
      tf(el.pill, `translate(${r3(L.p.x + (slide - w / 2) * L.ps)}px,${r3(L.p.y - (h / 2) * L.ps)}px) scale(${r3(L.ps)})`);
      op(el.pill.firstChild, clamp(o * 1.4 - 0.3));
      pill.draw(still ? 1.3 : t - from, still ? 1 : 1 - 0.7 * inout(seg(t, T.release, 0.3)));
    }
  }

  let still = false;
  window.Story = {
    T, render, speaking, layout,
    still(on) { still = on; drawn = ''; },
    frames: [T.reveal - 0.05, T.done + 1],
  };
})();
