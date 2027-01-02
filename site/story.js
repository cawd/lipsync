// The demo: the iPhone reads a silent phrase, which lands in History on the Mac.
// Every frame is a pure function of time, so the loop can pause or jump.
// The iPhone follows Mobile/src. The Mac follows Mac/StatusBox*.swift, HistoryView.swift and PhraseLift.swift.

(function () {
  const { sin, cos, exp, min, max, hypot, PI } = Math;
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
  const T = { hold: 0.6, reveal: 3.5, move: 1.2, release: 5.7, done: 6.3, lift: 0.55, leave: 8.9, cut: 9.4, end: 10 };
  const words = PHRASE.split(' ');
  // Words arrive in small, uneven bursts. The last two land once the Mac is in view.
  const cues = [1.1, 1.32, 1.7, 2.3, 2.75, 4.75, 5.2];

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
  el.spin.innerHTML = [...Array(8)].map((_, i) => `<path d="M0-6.5v3" stroke-opacity="${0.25 + (0.75 * i) / 7}" transform="rotate(${i * 45})"/>`).join('');
  const bars = [...el.bars.children], past = [...el.past.children];
  const wave = Swarm.add(el.wave);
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
  let L = null, shown = -1, drawn = '';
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
    const win = narrow ? { w: 320, h: 250 } : { w: 540, h: 340 };
    const ph = narrow ? 270 : 470, pw = (ph / PH) * PW, gap = narrow ? 24 : 44;
    const gw = narrow ? win.w : pw + gap + win.w, gh = narrow ? win.h + gap + ph : ph;
    const s = min(1.8, (vw - (narrow ? 36 : 140)) / gw, (H - (narrow ? 40 : 120)) / gh);
    const at = narrow
      ? { win: [0, -gh / 2 + win.h / 2], phone: [0, gh / 2 - ph / 2] }
      : { win: [gw / 2 - win.w / 2, 0], phone: [-gw / 2 + pw / 2, 0] };
    px(el.shell, 'width', win.w); px(el.shell, 'height', win.h);

    // The opening view is never smaller than the wide one, so the move only pulls back.
    const far = (ph * s) / PH, near = max(far, min((H * (narrow ? 0.9 : 0.94)) / PH, (vw * 0.8) / PW));
    L = {
      s, win, narrow,
      near: { x: cx, y: cy, z: near },
      far: { x: cx + at.phone[0] * s, y: cy + at.phone[1] * s, z: far },
      to: { x: cx + at.win[0] * s, y: cy + at.win[1] * s },
      row: el.fresh.offsetHeight,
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
    }
  }
  const speaking = (t) => span(t, T.hold, T.release, 0.6, 1);

  function phone(t) {
    let n = 0; while (n < cues.length && t >= cues[n]) n++;
    if (n !== shown) { shown = n; el.caption.textContent = words.slice(0, n).join(' '); }
    typed.forEach((w, i) => set(w, 'opacity', r3(still ? 1 : out(seg(t, cues[i], 0.12)))));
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
    // The draft sits in the status box, then drops into the top of History.
    const p = still ? 1 : glide(seg(t, T.done, T.lift)), drop = 96;
    const back = still ? 1 : out(seg(t, T.done + T.lift * 0.55, 0.3));
    tf(el.fresh, `translateY(${r3(-drop * (1 - p))}px)`);
    past.forEach((n) => tf(n, `translateY(${r3((L.row + 2) * p)}px)`));
    px(el.carry, 'height', mix(84, L.row, p));
    op(el.carry, still ? 0 : 1 - inout(seg(t, T.done + T.lift + 0.3, 0.8)));
    op(el.stamp, still ? 1 : out(seg(t, T.done + T.lift, 0.24)));
    op(el.fill, back); op(el.status, back);
    op(el.live, 1 - seg(t, T.done, 0.12));
    const dec = inout(seg(t, T.release, 0.2));
    op(el.bars, 1 - dec); op(el.spin, dec);
    if (t < T.release + 0.2) {
      const lv = 0.5 + 0.5 * sin(t * 9) * sin(t * 3.1), o = 0.5 + 0.5 * sin(t * 11 + 1) * sin(t * 2.3);
      [4 + 3 * lv, 8 + 5 * lv, 12 + 5 * o, 7 + 3 * o + 4 * lv, 4 + 2 * lv].forEach((b, i) => px(bars[i], 'height', b));
    }
    if (dec > 0 && p < 1) tf(el.spin, `rotate(${Math.floor(t * 12) * 45}deg)`);
  }

  let still = false;
  window.Story = {
    T, render, speaking, layout,
    still(on) { still = on; drawn = ''; },
    frames: [T.reveal - 0.05, T.done + 1],
  };
})();
