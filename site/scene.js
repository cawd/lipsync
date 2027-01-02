// One continuous scene on a Mac desktop. Every frame is a pure function of
// time, so the story can be paused, scrubbed and replayed exactly.
(function () {
  const $ = (id) => document.getElementById(id);
  const { sin, cos, exp, abs, min, max, PI, pow, hypot } = Math;
  const clamp = (x, a = 0, b = 1) => min(b, max(a, x));
  const mix = (a, b, t) => a + (b - a) * t;
  const seg = (t, a, d) => clamp((t - a) / d);
  const out = (x) => 1 - (1 - x) * (1 - x) * (1 - x);
  const inOut = (x) => (x < 0.5 ? 4 * x * x * x : 1 - pow(-2 * x + 2, 3) / 2);
  const smooth = (a, b, x) => { const t = clamp((x - a) / (b - a)); return t * t * (3 - 2 * t); };
  const glide = (x) => x * x * x * (x * (x * 6 - 15) + 10);
  // Step response of a SwiftUI-style spring, `t` seconds after release.
  const spring = (t, response, damping = 1) => {
    if (t <= 0) return 0;
    const w = (2 * PI) / response;
    if (damping >= 1) return 1 - exp(-w * t) * (1 + w * t);
    const wd = w * Math.sqrt(1 - damping * damping);
    return 1 - exp(-damping * w * t) * (cos(wd * t) + ((damping * w) / wd) * sin(wd * t));
  };
  const bezier = (x1, y1, x2, y2) => (x) => {
    const f = (a, b, s) => 3 * a * s * (1 - s) ** 2 + 3 * b * s * s * (1 - s) + s ** 3;
    let lo = 0, hi = 1;
    for (let i = 0; i < 18; i++) { const m = (lo + hi) / 2; if (f(x1, x2, m) < x) lo = m; else hi = m; }
    return x <= 0 ? 0 : x >= 1 ? 1 : f(y1, y2, (lo + hi) / 2);
  };
  const liftEase = bezier(0.32, 0.03, 0.22, 1);

  /* ---------- Script ---------- */
  const phrase = (text, start) => {
    let at = start;
    const words = text.split(' ').map((w, i) => {
      const word = { w, at };
      at += 0.13 + w.length * 0.026 + (i % 3) * 0.025 + (/[.,]$/.test(w) ? 0.16 : 0);
      return word;
    });
    return { text, words, end: at };
  };
  const T = { demo: 0.9, demoEnd: 2.0, hold: 2.6 };
  const first = phrase('Let’s build something without making a sound.', T.hold + 0.9);
  T.release = first.end + 0.25;
  T.success = T.release + 0.6;
  T.land = T.success + 1.5;
  T.reach = T.land + 1.0;
  T.close = T.reach + 1.15;
  T.toDock = T.close + 0.45;
  T.launch = T.toDock + 1.15;
  T.open = T.launch + 0.4;
  T.toField = T.open + 0.75;
  T.click = T.toField + 1.05;
  T.hold2 = T.click + 0.75;
  const second = phrase('Add a test for the empty cart and check the orders page for the same bug.', T.hold2 + 0.8);
  T.release2 = second.end + 0.3;
  T.done2 = T.release2 + 0.45;
  T.quit = T.done2 + 2.2;
  T.end = T.quit + 0.75;

  const CHAPTERS = [
    { at: 0, still: T.success + 0.8 },
    { at: T.reach - 0.2, still: T.close - 0.15 },
    { at: T.toDock, still: T.toField + 0.1 },
    { at: T.click - 0.3, still: T.release2 - 0.05 },
  ];

  /* ---------- Static art ---------- */
  const svg = (d, s = 16) => `<svg viewBox="0 0 16 16" width="${s}" height="${s}" aria-hidden="true">${d}</svg>`;
  const G = {
    ctrl: '<path d="m3.5 10 4.5-5 4.5 5"/>',
    opt: '<path d="M2 4.5h3.8l4.4 7H14M10.5 4.5H14"/>',
    cmd: '<path d="M6 6h4v4H6zM6 6V4.3A1.7 1.7 0 1 0 4.3 6H6zm4 0h1.7A1.7 1.7 0 1 0 10 4.3V6zm0 4v1.7a1.7 1.7 0 1 0 1.7-1.7H10zM6 10H4.3A1.7 1.7 0 1 0 6 11.7V10z"/>',
    shift: '<path d="M8 2.5 2.5 8.5h3v5h5v-5h3z"/>',
  };
  const gear = (() => {
    let d = '';
    for (let i = 0; i < 6; i++) {
      const a = (i * PI) / 3, p = (o, r) => `${(8 + sin(a + o) * r).toFixed(2)} ${(8 - cos(a + o) * r).toFixed(2)}`;
      d += `${i ? 'L' : 'M'}${p(-0.34, 5.3)}L${p(-0.18, 7.2)}L${p(0.18, 7.2)}L${p(0.34, 5.3)}`;
    }
    return `<path d="${d}z"/><circle cx="8" cy="8" r="2.35"/>`;
  })();
  $('side').innerHTML = [
    ['History', '<circle cx="8" cy="8" r="6.3"/><path d="M8 4.5V8H5.3"/>'],
    ['Shortcuts', G.cmd],
    ['Learning', '<path d="M1 6.2 8 3l7 3.2L8 9.4z"/><path d="M4 7.8v3.4c1 1.3 2.4 1.9 4 1.9s3-.6 4-1.9V7.8M14.2 6.8v3.6"/>'],
    ['Settings', gear],
  ].map(([n, d]) => `<span>${svg(d)}${n}</span>`).join('');
  document.querySelector('[data-keys]').innerHTML = `${svg(G.ctrl, 12)}${svg(G.opt, 12)}Space`;
  const holdKeys = document.querySelector('[data-hold]');
  holdKeys.innerHTML = `<kbd>${svg(G.ctrl, 12)}</kbd><kbd>${svg(G.opt, 12)}</kbd><kbd>space</kbd>`;
  $('saved').textContent = first.text;
  const icon = document.querySelector('.brand img').getAttribute('src');

  // Original icons for the Dock.
  const tile = (id, a, b, art) => `<svg viewBox="0 0 64 64"><defs><linearGradient id="g${id}" x1="0" y1="0" x2="0" y2="1"><stop offset="0" stop-color="${a}"/><stop offset="1" stop-color="${b}"/></linearGradient></defs><rect width="64" height="64" rx="15" fill="url(#g${id})"/>${art}</svg>`;
  const DOCK = [
    ['Files', tile(1, '#6fb6ff', '#2f6fe8', '<path d="M13 22a4 4 0 0 1 4-4h10l5 5h15a4 4 0 0 1 4 4v16a4 4 0 0 1-4 4H17a4 4 0 0 1-4-4z" fill="#fff" opacity=".95"/><path d="M13 29h38" stroke="#2f6fe8" stroke-width="2" opacity=".35"/>'), 1],
    ['Browser', tile(2, '#fdfdfd', '#dfe3ea', '<circle cx="32" cy="32" r="19" fill="#3b82f6"/><path d="M13 32h38M32 13c-10 10-10 28 0 38M32 13c10 10 10 28 0 38" fill="none" stroke="#fff" stroke-width="2.4"/>')],
    ['Agent', tile(3, '#ff9a6b', '#e8553d', '<path d="M32 14c2 11 7 16 18 18-11 2-16 7-18 18-2-11-7-16-18-18 11-2 16-7 18-18z" fill="#fff"/>'), 0, 'dockAgent'],
    ['Terminal', tile(4, '#3a3b42', '#17181c', '<path d="m17 23 10 9-10 9M31 42h16" fill="none" stroke="#e8e8ee" stroke-width="4" stroke-linecap="round" stroke-linejoin="round"/>'), 1],
    ['LipSync', `<img src="${icon}" alt="">`, 1, 'dockLip'],
    ['Notes', tile(5, '#ffe27a', '#f6b92b', '<path d="M18 24h28M18 33h28M18 42h17" stroke="#8a5a00" stroke-width="3.4" stroke-linecap="round" opacity=".7"/>')],
    ['Settings', tile(6, '#a9adb8', '#6c707c', `<g transform="translate(12 12) scale(2.5)" fill="none" stroke="#f4f4f7" stroke-width="1.5" stroke-linejoin="round">${gear}</g>`)],
  ];
  $('dock').innerHTML = DOCK.map(([n, art, run, id]) => `<span class="app-icon${run ? ' run' : ''}${id || n === 'Terminal' || n === 'Files' || n === 'Browser' ? '' : ' extra'}"${id ? ` id="${id}"` : ''}><em>${n}</em>${art}</span>`).join('')
    + '<i class="sep"></i><span class="app-icon trash"><svg viewBox="0 0 64 64"><path d="M16 14h32l-3 42a4 4 0 0 1-4 3.6H23a4 4 0 0 1-4-3.6z" fill="rgba(235,238,250,.55)" stroke="rgba(255,255,255,.7)" stroke-width="1.5"/><ellipse cx="32" cy="14" rx="16" ry="4" fill="rgba(255,255,255,.75)"/><path d="M25 22l1.5 31M32 22v31M39 22l-1.5 31" stroke="rgba(60,60,90,.35)" stroke-width="2"/></svg></span>';

  const phoneHTML = (w, inner, cls = '') => `<div class="phone ${cls}" style="--w:${w}px"><i class="keys-l"></i><i class="keys-r"></i><div class="glass">${inner}<i class="island"></i></div></div>`;
  const fill = (el, p) => { el.innerHTML = p.words.map((w, i) => `<span>${i ? ' ' : ''}${w.w}</span>`).join(''); return [...el.children]; };
  const firstSpans = fill($('words'), first), secondSpans = fill($('typed'), second);

  /* ---------- Elements ---------- */
  const E = {};
  for (const id of ['stage', 'screen', 'camera', 'chrome', 'light', 'desk', 'appname', 'win', 'body', 'plate', 'plateLit', 'invite', 'ready', 'mini', 'draft', 'ph', 'wave', 'spin', 'first', 'cards', 'cardMac', 'cardPhone', 'kb', 'touch', 'or', 'success', 'tick', 'lift', 'row', 'agent', 'composer', 'focus', 'field', 'fph', 'caret', 'typed', 'send', 'dock', 'dockAgent', 'pill', 'ripple', 'cursor', 'play', 'chapters', 'cue', 'cueText']) E[id] = $(id);
  const drawPill = window.makeWave(E.pill.firstElementChild);
  window.makeWave($('lockWave'), false)({ t: 5.1, a: 0.38, open: 0.2, live: 1 });
  const bars = [...E.wave.children];
  const chapters = [...E.chapters.querySelectorAll('button')];
  const lights = E.win.querySelector('.lights');
  const ring = E.cardMac.querySelector('.ring');
  const badge = E.success.firstElementChild, badgeText = E.success.lastElementChild;
  const stamp = E.row.lastElementChild;
  const dockTip = E.dockAgent.firstElementChild, dockArt = E.dockAgent.lastElementChild;

  // Skip redundant style writes.
  const cache = new WeakMap();
  const set = (el, k, v) => {
    let c = cache.get(el);
    if (!c) cache.set(el, (c = {}));
    if (c[k] !== v) { c[k] = v; el.style[k] = v; }
  };
  const op = (el, v) => set(el, 'opacity', v >= 0.999 ? '1' : v <= 0.001 ? '0' : v.toFixed(3));
  const show = (el, v) => { op(el, v); set(el, 'visibility', v > 0.001 ? 'visible' : 'hidden'); };
  const px = (v) => `${v.toFixed(2)}px`;
  const box = (el, x, y, w, h) => Object.assign(el.style, { left: px(x), top: px(y), width: px(w), height: px(h) });
  const text = (el, v) => { if (el.textContent !== v) el.textContent = v; };

  /* ---------- Layout in desktop points ---------- */
  const params = new URLSearchParams(location.search);
  const manual = params.has('t');
  let L = null, keys = [], touch = null;

  function keyboard(w, h) {
    const row = (s) => [...s].map((c) => [c, 1]);
    const rows = [
      [...row('`1234567890-='), ['', 1.5]],
      [['', 1.5], ...row('QWERTYUIOP[]\\')],
      [['', 1.75], ...row("ASDFGHJKL;'"), ['', 1.75]],
      [['shift', 2.25], ...row('ZXCVBNM,./'), ['shift', 2.25]],
      [['fn', 1], ['ctrl', 1], ['opt', 1], ['cmd', 1.25], ['space', 5], ['cmd', 1.25], ['opt', 1], ['', 3]],
    ];
    // KeyboardMap.framing for ⌃⌥Space.
    const fx = 1, fw = 4.95, fmid = fx + fw / 2;
    const margin = clamp(h * 0.1, 14, 28), side = clamp(w * 0.08, 12, 26);
    const u = max(8, min(clamp(min(w / 6.6, h / 4.6), 30, 60), (w - side) / fw));
    const across = w / u, slack = side / u;
    const left = clamp(fmid - across / 2 - slack / 2, -slack, 14.5 - across + slack);
    const ox = -left * u, oy = h - margin - 5 * u, gap = max(3, u * 0.11);
    let flat = '', raised = '';
    rows.forEach((r, y) => {
      let x = 0;
      for (const [k, kw] of r) {
        const X = ox + x * u + gap / 2, Y = oy + y * u + gap / 2, W = kw * u - gap, H = u - gap;
        const st = `left:${px(X)};top:${px(Y)};width:${px(W)};height:${px(H)}`;
        if (X < w && X + W > 0 && Y + H > 0) {
          if (y === 4 && x < 5 && ['ctrl', 'opt', 'space'].includes(k)) {
            const named = u >= 40, lx = (min(x + kw, left + across) + x) / 2 - x;
            const face = k === 'space' ? `<b style="left:${px(lx * u - gap / 2)}">space</b>`
              : `${svg(G[k], u * (named ? 0.32 : 0.42))}${named ? `<small>${k === 'ctrl' ? 'control' : 'option'}</small>` : ''}`;
            raised += `<span class="cap-key ${k === 'space' ? 'space' : named ? 'named' : ''}" style="${st}"><i></i><span>${face}</span></span>`;
          } else {
            const mid = X + W / 2, seen = mid > 10 && mid < w - 10;
            const g = !seen ? '' : G[k] ? svg(G[k], u * 0.3) : k;
            flat += `<span class="flat${y === 4 && k === 'cmd' && x < 5 ? ' mid' : ''}" style="${st}">${g}</span>`;
          }
        }
        x += kw;
      }
    });
    const rx = max(w * 0.62, fw * u * 0.75), ry = max(h * 0.75, u * 0.8);
    const mask = `radial-gradient(${px(rx)} ${px(ry)} at ${px(ox + fmid * u)} ${px(oy + 4.5 * u)}, #000 40%, transparent 100%)`;
    E.kb.style.setProperty('--u', px(u));
    E.kb.innerHTML = `<div class="flats" style="-webkit-mask-image:${mask};mask-image:${mask}">${flat}</div>${raised}`;
    keys = [...E.kb.querySelectorAll('.cap-key')].map((el) => ({ el, face: el.firstChild, w: el.offsetWidth, h: el.offsetHeight }));
    L.u = u;
  }

  function touchArt(w, h) {
    const top = max(12, h * 0.12), pw = min(190, max(60, min(w * 0.62, (h - top) / 1.5)));
    const inset = pw * 0.042, gw = pw - 2 * inset, gh = gw / 0.46, vis = min(gh, h - top - inset);
    const ww = gw * 0.7, wh = ww * 0.36;
    E.touch.innerHTML = phoneHTML(pw, `<canvas class="tl"></canvas>${pw >= 110 ? `<span class="linked">${svg('<rect x="3" y="4" width="10" height="7" rx="1"/><path d="M1 12.5h14"/>', pw * 0.06)}Connected</span>` : ''}<canvas class="tw"></canvas>`);
    const el = E.touch.firstChild;
    Object.assign(el.style, { position: 'absolute', left: px((w - pw) / 2), top: px(top) });
    const [tl, tw] = el.querySelectorAll('canvas');
    const k = 2;
    tl.width = gw * k; tl.height = vis * k; tl.style.height = px(vis);
    tw.width = ww * k; tw.height = wh * k;
    Object.assign(tw.style, { width: px(ww), height: px(wh), left: px((gw - ww) / 2), top: px(max(pw * 0.42, vis * 0.36) - wh / 2) });
    const a = tl.getContext('2d'), b = tw.getContext('2d');
    a.scale(k, k); b.scale(k, k);
    touch = { a, b, gw, gh, vis, ww, wh, level: -1, at: -1 };
  }

  const rgba = (c, a = 1) => `rgba(${c.map((v) => Math.round(v * 255)).join(',')},${a})`;
  function drawTouch(level) {
    if (abs(level - touch.level) < 0.004) return;
    touch.level = level;
    const { a, gw, gh, vis } = touch, x = gw / 2, y = vis * 0.7;
    a.clearRect(0, 0, gw, vis);
    const glow = (r, stops, alpha) => {
      const g = a.createRadialGradient(x, y, 0, x, y, r);
      for (const [s, c, al] of stops) g.addColorStop(s, rgba(c, al));
      a.globalAlpha = alpha; a.fillStyle = g; a.fillRect(0, 0, gw, vis);
    };
    const strength = 0.45 + 0.55 * level, reach = 0.16 * (1.1 + 0.8 * level), r = hypot(gw, gh) * 1.24 * reach;
    glow(r, [[0, [0.21, 0.15, 0.46], 1], [0.22, [0.13, 0.09, 0.3], 1], [0.45, [0.04, 0.06, 0.17], 1], [0.68, [0.02, 0.03, 0.09], 1], [1, [0, 0, 0], 1]], strength);
    glow(r * 0.62, [[0, [0.26, 0.44, 0.79], 1], [0.23, [0.1, 0.36, 0.64], 0.89], [0.57, [0.05, 0.3, 0.61], 0.35], [1, [0.05, 0.3, 0.61], 0]], strength * (1 - 0.44 * reach));
    const peak = 0.55 * (0.35 + 0.65 * level);
    glow(gw * (0.1 + 0.05 * level) * 2.4, Array.from({ length: 13 }, (_, i) => {
      const u = (i / 12) * 2.4;
      return [i / 12, [0.42, 0.62, 1], exp(-u * u * 1.3) * 0.9 * peak * min(1, (2.4 - u) / 0.8)];
    }), 1);
    a.globalAlpha = 1;
  }

  // WaveArt from Mac/FirstUseArt.swift.
  function drawWave(time, energy) {
    const { b: g, ww: w, wh: h } = touch;
    // The wave is slow enough to redraw at 30 fps.
    if (abs(time - touch.at) < 0.025 && energy === touch.energy) return;
    touch.at = time; touch.energy = energy;
    g.clearRect(0, 0, w, h);
    g.globalCompositeOperation = 'lighter';
    const phase = 1.68 * time + 0.3 * sin(0.9 * time), a = 0.1 + 0.18 * energy, k = w / 3, d = max(0.8, k * 0.035);
    const m3 = (p, q, t) => [mix(p[0], q[0], t), mix(p[1], q[1], t), mix(p[2], q[2], t)];
    g.lineCap = 'round'; g.lineWidth = d; g.setLineDash([0.01, d * 1.7]);
    for (let r = -9; r <= 9; r++) {
      const v = r / 9, grad = g.createLinearGradient(0, 0, w, 0);
      g.beginPath();
      for (let s = 0; s <= 36; s++) {
        const u = s / 36, x = -1.5 + 3 * u;
        const env = exp(-((0.91 * x) ** 2)) * (1 - 0.71 * smooth(1.04, 1.66, abs(x)));
        const crest = 4.1 * x - phase + 2.7 * v, curl = 6.6 * x + 0.79 * phase - 3.8 * v;
        const y = env * ((0.2 + 0.18 * a) * v + (0.068 + 0.345 * a) * sin(crest) + (0.026 + 0.087 * a) * cos(curl));
        g.lineTo(w / 2 + x * k, h / 2 + y * k * 1.1);
        if (s % 3) continue;
        const wt = (1 - smooth(0.6, 1.45, abs(x))) * (1 - 0.85 * smooth(0.4, 1.1, abs(v)));
        const f = (0.52 + 0.48 * cos(3.2 * x - 1.87 * v - 0.95 * phase)) * 0.51 + (0.5 + 0.5 * cos(crest)) * 0.49;
        let c = m3([0.58, 0.43, 1], [0.18, 0.69, 1], 0.5 + 0.5 * sin(1.7 * x - 2.7 * v - 0.83 * phase));
        c = m3(c, [1, 0.45, 0.36], smooth(0.87, 1, 0.5 + 0.5 * sin(2.5 * x + 2.8 * v + 0.52 * phase)));
        c = m3(c, [0.89, 0.98, 1], 0.85 * smooth(0.54, 1, f));
        grad.addColorStop(u, rgba(c, min(1, (0.3 + 0.6 * f) * wt * 0.75).toFixed(3)));
      }
      g.strokeStyle = grad;
      g.lineDashOffset = time * 6 * cos(2.45 * v) + r;
      g.stroke();
    }
  }

  // Separation from Mac/PhraseLift.swift: the phrase stretches off the box and drops into History.
  function drawLift(p, alpha) {
    const { g, bw, rowH } = L;
    g.clearRect(-4, -4, bw + 8, 300);
    if (alpha <= 0) return;
    const dist = 96, extra = max(0, 84 - rowH) * (1 - p), pinch = 0.8;
    const recoil = clamp((p - pinch) / 0.15);
    const strain = p < pinch ? p * 2.4 : 1.92 * (1 - recoil) * cos(recoil * PI * 1.45);
    const ix = max(0.4, 1.1 * strain), top = dist * p, py = top - strain / 2, ph = rowH + strain + extra;
    const rr = (path, x, y, w, h) => path.roundRect(x, y, w, h, min(12, h / 2));
    const body = new Path2D(), bar = new Path2D();
    const opening = clamp((p - 0.1) / 0.2), gap = (12 * p + 8 * sin(p * PI)) * opening;
    if (p <= 0 || p >= 1) rr(body, ix, py, bw - 2 * ix, ph);
    else if (gap < 0.5) rr(body, ix, py - top, bw - 2 * ix, ph + top);
    else {
      rr(body, ix, py, bw - 2 * ix, ph);
      const bh = mix(top - gap, 84, recoil), by = py - top + strain / 2;
      rr(bar, 0.4, by, bw - 0.8, bh);
      if (recoil < 1) {
        const c = bw / 2, y1 = py + 0.25, y0 = by + bh - 0.25, ten = clamp(p / pinch);
        const waist = max(0, bw / 2 - 48) * (1 - opening) ** 2 + (6 + 14 * (1 - ten) ** 2) * min(1, (1 - ten) * 9);
        const sp = waist + 18, mid = mix(y1, y0, 0.6);
        const n = body;
        if (recoil === 0) {
          n.moveTo(c - sp, y1);
          n.bezierCurveTo(c - waist - 7, y1, c - waist, mix(y1, mid, 0.55), c - waist, mid);
          n.bezierCurveTo(c - waist, mix(y0, mid, 0.55), c - waist - 7, y0, c - sp, y0);
          n.lineTo(c + sp, y0);
          n.bezierCurveTo(c + waist + 7, y0, c + waist, mix(y0, mid, 0.55), c + waist, mid);
          n.bezierCurveTo(c + waist, mix(y1, mid, 0.55), c + waist + 7, y1, c + sp, y1);
          n.closePath();
        } else for (const y of [y1, y0]) {
          const tip = mix(mid, y, recoil), hd = min(7, 16 * recoil);
          n.moveTo(c - sp, y);
          n.bezierCurveTo(c - 7, y, c - hd, tip, c, tip);
          n.bezierCurveTo(c + hd, tip, c + 7, y, c + sp, y);
          n.closePath();
        }
      }
    }
    // Paint opaque on a scratch layer, then composite once so overlaps stay even.
    const s = L.s;
    const layer = (path, a) => {
      if (a <= 0) return;
      s.clearRect(-4, -4, bw + 8, 300);
      s.globalCompositeOperation = 'source-over';
      s.lineWidth = 1.6; s.strokeStyle = 'rgba(10,132,255,.28)'; s.stroke(path);
      s.globalCompositeOperation = 'destination-out'; s.fillStyle = '#000'; s.fill(path);
      s.globalCompositeOperation = 'source-over'; s.fillStyle = 'rgba(10,132,255,.07)'; s.fill(path);
      g.globalAlpha = a * alpha;
      g.drawImage(s.canvas, -4, -4, bw + 8, 300);
      g.globalAlpha = 1;
    };
    layer(bar, 1 - clamp((p - 0.92) / 0.08));
    layer(body, 1);
  }

  const gl = window.createLight && window.createLight(E.light);
  if (!gl) E.light.classList.add('no-gl');

  function layout() {
    const cw = E.screen.clientWidth, ch = E.screen.clientHeight;
    if (!cw || !ch) return;
    const narrow = cw < 640;
    // Logical desktop size. Windows keep their real proportions.
    const mid = !narrow && cw < 1000;
    const k = narrow ? cw / 420 : mid ? min(1.1, cw / 820, ch / 620) : min(1.25, max(0.5, min(cw / 1120, ch / 700)));
    const edge = mid ? 130 : 150;
    const W = cw / k, H = ch / k;
    for (const el of [E.desk, E.chrome]) {
      el.style.width = px(W); el.style.height = px(H);
      el.style.transform = `scale(${k})`;
      el.classList.toggle('narrow', narrow);
    }
    L = { k, W, H, narrow, cw, ch };

    const bar = 28, dockH = narrow ? 64 : 78, room = H - bar - dockH;
    const ww = narrow ? W - 20 : min(860, W - edge), wh = narrow ? min(470, room - 24) : min(480, room - 30);
    const side = narrow ? 0 : clamp(Math.round(ww * 0.2), 140, 156);
    const wx = Math.round((W - ww) / 2), wy = Math.round(bar + (room - wh) / 2);
    box(E.win, wx, wy, ww, wh);
    E.win.style.setProperty('--side', px(side));
    Object.assign(L, { wx, wy, ww, wh });

    const bw = ww - side - 28, fh = wh - 40 - 96 - 14;
    const cw2 = (bw - 12) / 2, compact = cw2 < 240 || fh < 290, cap = compact ? 64 : 78, sh = fh - cap, bs = compact ? 28 : 34;
    E.first.classList.toggle('compact', compact);
    E.first.style.setProperty('--cap', px(cap));
    E.first.style.setProperty('--b', px(bs));
    E.first.style.setProperty('--y', px(sh / 2));
    E.body.classList.toggle('tight', bw < 440);
    keyboard(cw2, sh);
    touchArt(cw2, sh);
    const aw = bw < 440 ? 72 : 104, mw = bw < 440 ? 48 : 60;
    E.mini.innerHTML = phoneHTML(mw, `<span class="vivid"><img src="${icon}" alt=""></span>`, 'small') + `<i class="ok">${svg('<path d="m3.5 8.5 3 3 6-7"/>', 12)}</i>`;
    Object.assign(E.mini.firstChild.style, { position: 'absolute', left: px((aw - mw) / 2), top: '14px' });
    Object.assign(E.mini.lastChild.style, { left: px(aw / 2 + mw / 2 - 2 - 11) });

    const mk = (c) => { c.width = (bw + 8) * 2; c.height = 600; const g = c.getContext('2d'); g.setTransform(2, 0, 0, 2, 8, 8); return g; };
    L.bw = bw; L.rowH = E.row.offsetHeight; L.g = mk(E.lift); L.s = mk(document.createElement('canvas'));
    Object.assign(E.lift.style, { width: px(bw + 8), height: '300px' });
    L.lifted = null;

    const aw2 = narrow ? W - 60 : min(900, W - edge), ah = narrow ? min(480, room - 24) : min(510, room - 24);
    const ax = Math.round(narrow ? 10 : (W - aw2) / 2), ay = Math.round(bar + (room - ah) / 2);
    box(E.agent, ax, ay, aw2, ah);
    E.agent.classList.toggle('slim', aw2 < 760);
    Object.assign(L, { ax, ay, aw: aw2, ah });

    // Offsets inside the agent window, measured with the field empty.
    const keep = secondSpans.map((s) => s.style.display);
    secondSpans.forEach((s) => { s.style.display = 'none'; });
    const rel = (el, root) => { let x = 0, y = 0; for (; el && el !== root; el = el.offsetParent) { x += el.offsetLeft; y += el.offsetTop; } return [x, y]; };
    const [fx, fy] = rel(E.field, E.agent);
    secondSpans.forEach((s, i) => { s.style.display = keep[i]; });
    const [dx, dy] = rel(E.dockAgent, E.desk);
    const ds = E.dockAgent.offsetWidth;
    L.closeAt = [wx + 20, wy + 20];
    L.dockAt = [dx + ds / 2, dy + ds / 2];
    L.fieldAt = [ax + fx + min(150, E.field.offsetWidth * 0.45), ay + fy + 11];
    L.restAt = [wx + ww * 0.72, wy + wh * 0.62];
    L.awayAt = [L.fieldAt[0] + (narrow ? 90 : 230), L.fieldAt[1] - (narrow ? 70 : 60)];
    L.pillY = bar + room / 2;
    E.agent.style.transformOrigin = `${px(L.dockAt[0] - ax)} 100%`;

    if (gl) {
      gl.resize(cw, ch, manual);
      gl.draw({ uTime: 8, uLive: 0, uIntro: 1, win: [0, 0, 1, 1], copy: [0, 0, 1, 1] });
    }
    render(now);
  }

  /* ---------- Frame ---------- */
  function words(spans, p, t) {
    let n = 0;
    p.words.forEach((w, i) => {
      const on = t >= w.at;
      if (on) n++;
      set(spans[i], 'display', on ? '' : 'none');
      if (on) op(spans[i], still ? 1 : out(seg(t, w.at, 0.16)));
    });
    return n;
  }

  // A hand-moved pointer: eased, with a slight arc.
  function travel(a, b, x, bend = 0.08) {
    const e = glide(clamp(x)), dx = b[0] - a[0], dy = b[1] - a[1], arc = sin(e * PI) * bend;
    return [a[0] + dx * e - dy * arc, a[1] + dy * e + dx * arc];
  }

  // Frame a region of the desktop, zooming no further than `limit`.
  function shot(x, y, w, h, limit) {
    const z = clamp(min(L.W / w, L.H / h), 1, limit);
    return [z, clamp(L.W / 2 - (x + w / 2) * z, L.W * (1 - z), 0), clamp(L.H / 2 - (y + h / 2) * z, L.H * (1 - z), 0)];
  }
  function camera(t) {
    const wide = [1, 0, 0], lim = L.narrow ? 1.04 : 1.16;
    const near = shot(L.wx - 40, L.wy - 70, L.ww + 80, L.wh + 96, lim);
    const half = near.map((v, i) => mix(wide[i], v, 0.55));
    // Keep both the text field and the pill on the right edge in frame.
    const left = L.narrow ? 0 : L.ax + (L.aw < 760 ? -40 : 190);
    const close = shot(left, L.ay - 64, L.W - left, L.ah + 90, L.narrow ? lim : 1.2);
    const K = [
      [0, wide], [T.hold - 0.4, wide],
      [T.hold + 2.8, near], [T.land + 0.6, near],
      [T.close, half], [T.toDock + 1, wide], [T.click, wide],
      [T.hold2 + 3, close], [T.done2 + 0.5, close],
      [T.quit + 0.2, wide], [T.end + 1, wide],
    ];
    let i = 0;
    while (i < K.length - 2 && t > K[i + 1][0]) i++;
    const [t0, a] = K[i], [t1, b] = K[i + 1], e = glide(seg(t, t0, t1 - t0));
    const [z, x, y] = still ? wide : a.map((v, j) => mix(v, b[j], e));
    set(E.camera, 'transform', z < 1.0005 ? 'none' : `translate(${px(x * L.k)},${px(y * L.k)}) scale(${z.toFixed(4)})`);
  }

  const press = (t, at) => (t < at - 0.08 || t > at + 0.2 ? 0 : t < at ? seg(t, at - 0.08, 0.08) : 1 - seg(t, at + 0.06, 0.14));

  function render(t) {
    if (!L) return;
    camera(t);
    const fade = (at, d = 0.3) => (still ? +(t >= at) : out(seg(t, at, d)));

    /* LipSync window */
    const appear = still ? 1 : out(seg(t, 0, 0.45)), gone = still ? +(t >= T.close) : seg(t, T.close + 0.04, 0.24);
    const winOn = appear * (1 - gone);
    show(E.win, winOn);
    set(E.win, 'transform', winOn >= 1 ? 'none' : `scale(${(gone ? 1 - 0.04 * gone : 0.96 + 0.04 * appear).toFixed(4)})`);
    if (winOn > 0) {
      const active = t >= T.hold && t < T.land, landed = t >= T.land;
      const lit = still ? +active : inOut(seg(t, T.hold, 0.25));
      const back = landed ? fade(T.land + 0.27, 0.14) : 0;
      op(E.plate, landed ? back : 1 - lit);
      op(E.plateLit, landed ? 0 : lit);
      show(E.invite, 1 - (still ? +(t >= T.hold) : seg(t, T.hold, 0.12)));
      show(E.ready, back);
      show(E.draft, active ? fade(T.hold + 0.08, 0.22) : 0);
      if (active) {
        const n = words(firstSpans, first, t);
        op(E.ph, n ? 0 : 1);
        const rel = fade(T.release, 0.2);
        op(E.wave, 1 - rel);
        const sp = rel * (1 - fade(T.success, 0.2));
        op(E.spin, sp);
        if (sp > 0) set(E.spin, 'transform', `rotate(${Math.floor(t * 12) * 30}deg)`);
        if (rel < 1) {
          const lv = still ? 0.4 : 0.5 + 0.5 * sin(t * 9) * sin(t * 3.1 + 1), o = still ? 0.3 : 0.5 + 0.5 * sin(t * 13 + 2);
          [4 + 3 * lv, 8 + 5 * lv, 12 + 5 * o, 7 + 3 * o + 4 * lv, 4 + 2 * lv].forEach((h, i) => set(bars[i], 'height', px(h)));
        }
      }

      const cardsOn = 1 - fade(T.land, 0.22);
      show(E.first, cardsOn);
      if (cardsOn > 0) {
        const enter = (d) => (still ? 1 : out(seg(t, 0.2 + d, 0.55)));
        const reading = fade(T.hold) * (1 - fade(T.success)), won = fade(T.success);
        [[E.cardMac, 0], [E.cardPhone, 0.1]].forEach(([c, d]) => set(c, 'transform', `translateY(${px(10 * (1 - enter(d)))})`));
        op(E.cardMac, enter(0));
        op(E.cardPhone, enter(0.1) * (1 - 0.6 * reading));
        op(ring, reading);
        op(E.cards, 1 - (still ? 0.8 : 0.6) * won);
        set(E.cards, 'filter', !still && won > 0.01 ? `blur(${px(5 * won)})` : 'none');

        const held = t < T.release ? (still ? +(t >= T.hold) : spring(t - T.hold, 0.16, 0.9)) : still ? 0 : 1 - spring(t - T.release, 0.3, 0.8);
        const inset = max(1.5, L.u * 0.05), sunk = still ? 0 : held;
        for (const k of keys) {
          set(k.el, 'transform', sunk > 0.001 ? `translateY(${px(max(1, L.u * 0.03) * sunk)}) scale(${(1 - (inset / k.w) * sunk).toFixed(4)},${(1 - (inset / k.h) * sunk).toFixed(4)})` : 'none');
          op(k.face, clamp(held));
          k.el.classList.toggle('down', held > 0.5);
        }

        const lvl = still ? 0 : t < T.demoEnd ? inOut(seg(t, T.demo, 0.5)) : 1 - inOut(seg(t, T.demoEnd, 0.6));
        drawTouch(lvl);
        drawWave(still ? 2 : 2 + min(t, T.success + 0.3) * 0.8, lvl);

        const choice = enter(0.25) * (1 - fade(T.hold, 0.15));
        show(E.or, choice);
        set(E.or, 'transform', `translate(-50%,-50%) translateY(${px(10 * (1 - enter(0.25)))}) scale(${mix(0.7, 1, 1 - fade(T.hold, 0.15)).toFixed(3)})`);

        const s = t - T.success;
        show(E.success, s >= 0 ? 1 : 0);
        if (s >= 0) {
          const grow = still ? 1 : spring(s, 0.4, 0.68);
          op(badge, fade(T.success, 0.15));
          set(badge, 'transform', `scale(${mix(1 / 1.5, 1, grow).toFixed(4)})`);
          set(E.tick, 'strokeDashoffset', (1 - fade(T.success + 0.12, 0.35)).toFixed(3));
          const lab = fade(T.success + 0.15);
          op(badgeText, lab);
          set(badgeText, 'transform', `translateY(${px(6 * (1 - lab))})`);
        }
      }

      show(E.row, landed ? 1 : 0);
      const l = t - T.land;
      let key = 'off';
      if (landed) {
        const p = still ? 1 : liftEase(seg(l, 0, 0.42)), a = still ? 0 : 1 - out(seg(l, 0.42, 0.3));
        set(E.row, 'transform', p < 1 ? `translateY(${px(-96 * (1 - p))})` : 'none');
        op(stamp, fade(T.land + 0.42, 0.24));
        if (a > 0) { key = l; drawLift(p, a); }
      }
      if (key === 'off' && L.lifted !== 'off') drawLift(0, 0);
      L.lifted = key;
      lights.classList.toggle('hover', t > (still ? T.reach : T.close - 0.3));
      lights.classList.toggle('press', !still && press(t, T.close) > 0.3);
    }

    /* Agent window rises from the Dock. */
    const rise = still ? +(t >= T.open) : spring(t - T.open, 0.55, 0.92);
    const leave = still ? 0 : seg(t, T.quit, 0.3);
    const agentOn = (still ? rise : seg(t, T.open, 0.16)) * (1 - leave);
    show(E.agent, agentOn);
    if (agentOn > 0) {
      const dy = (1 - rise) * (L.H - L.ay - L.ah * 0.3);
      set(E.agent, 'transform', leave ? `scale(${(1 - 0.04 * leave).toFixed(4)})` : rise > 0.9995 ? 'none' : `translateY(${px(dy)}) scale(${mix(0.9, 1, rise).toFixed(4)})`);
      const focused = t >= T.click;
      op(E.focus, fade(T.click, 0.18));
      const n = words(secondSpans, second, t);
      op(E.fph, n ? 0 : 1);
      const lastAt = n ? second.words[n - 1].at : T.click;
      op(E.caret, focused && (still || (t - lastAt) % 1.06 < 0.56) ? 1 : 0);
      if (n && E.caret.nextSibling) E.field.append(E.caret);
      if (!n && E.caret.previousSibling !== E.fph) E.field.insertBefore(E.caret, E.typed);
      op(E.send, n ? 0.2 + 0.8 * fade(second.words[0].at, 0.2) : 0.2);
    }
    text(E.appname, t < T.close + 0.1 ? 'LipSync' : t < T.launch + 0.1 || t > T.quit + 0.15 ? 'Files' : 'Agent');

    /* Dock */
    const b = t - T.launch - 0.05;
    const hop = !still && b > 0 && b < 0.6 ? sin((b / 0.6) * PI) * 16 : 0;
    set(dockArt, 'transform', hop ? `translateY(${px(-hop)})` : 'none');
    E.dockAgent.classList.toggle('run', t >= T.launch && t < T.quit + 0.2);
    E.dockAgent.classList.toggle('press', !still && press(t, T.launch) > 0.3);
    op(dockTip, still ? 0 : fade(T.launch - 0.25, 0.12) * (1 - fade(T.launch + 0.05, 0.1)));

    /* Pill: slides out of the right edge and unfolds along it. */
    const pi = t - T.hold2, po = t - T.done2;
    if (pi > 0 && po < 0.6) {
      let across = 1, along = 1, pres = 1;
      if (!still) {
        across = po > 0 ? 1 - spring(po, 0.3 * 0.85) : spring(pi, 0.42 * 0.85, 0.78);
        along = po > 0 ? 1 - spring(po, 0.3 * 1.08) : spring(pi, 0.42 * 1.08, 0.78);
        pres = po > 0 ? 1 - spring(po, 0.34) : spring(pi, 0.3);
      }
      const w = mix(10, 32, across), h = mix(26, 104, along);
      show(E.pill, smooth(0.05, 0.7, pres));
      set(E.pill, 'width', px(w)); set(E.pill, 'height', px(h));
      set(E.pill, 'top', px(L.pillY - h / 2));
      set(E.pill, 'transform', `translateX(${px(10 * (1 - pres))}) scale(${L.narrow ? 1 : 1.2})`);
      op(E.pill.firstElementChild, smooth(0.45, 0.9, min(w / 32, h / 104)));
      const live = still ? 1 : seg(pi, 0.2, 0.6) * (1 - seg(t, T.release2, 0.4));
      const syl = still ? 0.5 : 0.5 + 0.5 * sin(t * 7.1) * sin(t * 2.3 + 1);
      drawPill({ t: still ? 4 : 3 + pi * 0.9, a: mix(0.22, 0.4 + 0.2 * syl, live), open: mix(0.12, 0.16 + 0.16 * syl, live), live });
    } else show(E.pill, 0);

    /* Pointer */
    let c = L.restAt, vis = 0, beam = false;
    if (t >= T.reach - 0.3 && t < T.hold2 + 0.6) {
      vis = fade(T.reach - 0.3, 0.3) * (1 - fade(T.hold2 + 0.2, 0.3));
      if (t < T.toDock) c = travel(L.restAt, L.closeAt, seg(t, T.reach, 0.9));
      else if (t < T.toField) c = travel(L.closeAt, L.dockAt, seg(t, T.toDock, 0.9), -0.06);
      else if (t < T.hold2) { const x = seg(t, T.toField, 0.85); c = travel(L.dockAt, L.fieldAt, x); beam = x > 0.8; }
      else { c = travel(L.fieldAt, L.awayAt, seg(t, T.hold2, 0.6) * 0.5, 0); beam = true; }
      if (still) { if (t < T.close) c = L.closeAt; else if (t < T.toField + 0.5) vis = 0; }
    }
    show(E.cursor, vis);
    if (vis > 0) {
      const pr = still ? 0 : max(press(t, T.close), press(t, T.launch), press(t, T.click));
      E.cursor.classList.toggle('text', beam);
      set(E.cursor, 'transform', `translate(${px(c[0])},${px(c[1])}) scale(${(1 - 0.14 * pr).toFixed(3)})`);
    }
    let rp = -1, at = null;
    for (const [when, where] of [[T.close, L.closeAt], [T.launch, L.dockAt], [T.click, L.fieldAt]]) if (t >= when && t < when + 0.5) { rp = seg(t, when, 0.5); at = where; }
    show(E.ripple, rp >= 0 && !still ? 0.7 * (1 - rp) : 0);
    if (at) set(E.ripple, 'transform', `translate(${px(at[0])},${px(at[1])}) scale(${mix(0.3, 1.3, out(rp)).toFixed(3)})`);

    /* Controls */
    let ch = 0;
    CHAPTERS.forEach((c2, i) => { if (t >= c2.at) ch = i; });
    chapters.forEach((btn, i) => {
      const end = i < 3 ? CHAPTERS[i + 1].at : T.end;
      const v = i < ch ? 1 : i > ch ? 0 : still ? 1 : seg(t, CHAPTERS[i].at, end - CHAPTERS[i].at);
      set(btn.firstChild, 'transform', `scaleX(${v.toFixed(4)})`);
      if (btn.getAttribute('aria-current') !== String(i === ch)) btn.setAttribute('aria-current', i === ch);
    });
    const holding = (t >= T.hold && t < T.release) || (t >= T.hold2 && t < T.release2);
    let cue, keyed = false;
    if (t < T.hold) cue = 'Hold to start';
    else if (t < T.release) { cue = 'Speak silently'; keyed = true; }
    else if (t < T.land) cue = 'Release to finish';
    else if (t < T.reach) cue = 'Saved to History';
    else if (t < T.toDock) cue = 'It keeps running';
    else if (t < T.toField) cue = 'Works in any app';
    else if (t < T.hold2) cue = 'Click where you want to type';
    else if (t < T.release2) { cue = 'Speak silently'; keyed = true; }
    else cue = 'Typed at your cursor';
    if (still) { cue = ['Hold and speak silently', 'It keeps running', 'Works in any app', 'Hold and speak silently'][ch]; keyed = ch === 0 || ch === 3; }
    text(E.cueText, cue);
    holdKeys.hidden = !(keyed || t < T.hold);
    holdKeys.classList.toggle('down', holding);
  }

  /* ---------- Playback ---------- */
  const motion = matchMedia('(prefers-reduced-motion: reduce)');
  let still = motion.matches, playing = !still, visible = true, now = still ? CHAPTERS[0].still : 0, raf = 0, last = 0, dwell = 0;
  if (manual) { now = clamp(+params.get('t') || 0, 0, T.end - 0.001); playing = false; }

  function sync() {
    E.play.classList.toggle('paused', !playing);
    E.play.setAttribute('aria-label', playing ? 'Pause demo' : 'Play demo');
    if (playing && visible && !document.hidden) { if (!raf) { last = performance.now(); raf = requestAnimationFrame(tick); } }
    else { cancelAnimationFrame(raf); raf = 0; }
  }
  const chapterAt = (t) => CHAPTERS.reduce((n, c, i) => (t >= c.at ? i : n), 0);
  function tick(ts) {
    raf = 0;
    const dt = clamp((ts - last) / 1000, 0, 0.1);
    last = ts;
    if (still) {
      // With reduced motion, step between still frames.
      dwell += dt;
      if (dwell > 4) { dwell = 0; now = CHAPTERS[(chapterAt(now) + 1) % 4].still; render(now); }
    } else { now = (now + dt) % T.end; render(now); }
    raf = requestAnimationFrame(tick);
  }
  E.play.onclick = () => { playing = !playing; dwell = 0; sync(); };
  chapters.forEach((b, i) => { b.onclick = () => { now = still ? CHAPTERS[i].still : CHAPTERS[i].at; dwell = 0; render(now); }; });
  motion.addEventListener('change', () => {
    still = motion.matches; playing = !still;
    if (still) now = CHAPTERS[chapterAt(now)].still;
    render(now); sync();
  });
  new IntersectionObserver(([e]) => { visible = e.isIntersecting; sync(); }).observe(E.screen);
  document.addEventListener('visibilitychange', sync);
  new ResizeObserver(layout).observe(E.screen);
  if (document.fonts) document.fonts.ready.then(layout);
  if (manual) window.scene = { end: T.end, T, seek(t) { now = t; render(t); } };
  layout(); sync();
})();
