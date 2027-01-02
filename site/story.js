// The demo: a first phrase in LipSync, then a prompt in an agent app.
// Every frame is a pure function of time, so the loop can pause or jump.
// Sizes and motion follow Mac/FirstUse*.swift, StatusBox*.swift, PhraseLift.swift and IndicatorPresence.swift.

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

  const FIRST = 'add a dark mode toggle to settings';
  const PROMPT = 'refactor the checkout flow and add tests for discounts';
  // Words arrive in small, uneven bursts.
  const cues = (text, start, pace) => {
    let at = start;
    return text.split(' ').map((w, i) => { const c = { w, at }; at += pace * (0.6 + 0.5 * abs(sin(i * 2.4 + 1)) + w.length * 0.05); return c; });
  };
  const T = { demo: 1.0, demoEnd: 2.2, hold: 2.8 };
  const first = cues(FIRST, T.hold + 0.8, 0.3);
  T.release = first.at(-1).at + 0.5;
  T.won = T.release + 0.6;
  T.land = T.won + 1.5;
  T.aim = T.land + 1.5;
  T.close = T.aim + 0.85;
  T.open = T.close + 0.65;
  T.reach = T.open + 0.75;
  T.click = T.reach + 0.8;
  T.pill = T.click + 0.6;
  const prompt = cues(PROMPT, T.pill + 0.6, 0.3);
  T.stop = prompt.at(-1).at + 0.5;
  T.hide = T.stop + 0.35;
  T.leave = T.hide + 1.7;
  T.end = T.leave + 0.6;
  const LIFT = 0.5;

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

  /* ---------- Static art ---------- */
  const DOTS = '172,512,26.1,75b3ff 240,425,24.4,4ccbff 240,490,27.8,7fe4ff 240,554,24.4,52eaff 308,402,14.9,22dfff 308,473,25.5,6ceaff 308,545,29.1,abeeff 308,616,25.5,ace6ff 308,687,14.9,95c0ff 376,455,15.4,64e2ff 376,529,26.3,afe5ff 376,602,30,bfd2ff 376,676,26.3,9c9bff 376,749,15.4,7a64ff 444,445,15.7,97c8ff 444,519,26.8,9fa7ff 444,592,30.6,b3a8ff 444,665,26.8,9679ff 444,738,15.7,9460fb 512,367,15.8,7c72ff 512,440,27,967fff 512,512,30.7,b398ff 512,584,27,cd9df8 512,657,15.8,ffb4e6 580,286,15.7,7a51ff 580,359,26.8,b68bfb 580,432,30.6,f0c9f7 580,505,26.8,ffb7c9 580,579,15.7,ff8466 648,275,15.4,da99f2 648,348,26.3,ffbedb 648,422,30,ffc0ba 648,495,26.3,fd9471 648,569,15.4,da739c 716,337,14.9,ff8871 716,408,25.5,fb9376 716,479,29.1,edafbf 716,551,25.5,d28fd8 716,622,14.9,aa70ff 784,470,24.4,c18eff 784,534,27.8,c5aeff 784,599,24.4,9d93ff 852,512,26.1,8cb6ff';
  const deep = (hex) => [0, 2, 4].map((i) => Math.round(255 * 0.92 * (parseInt(hex.slice(i, i + 2), 16) / 255) ** 2.6));
  document.querySelector('.dots').innerHTML = DOTS.split(' ').map((d) => { const [x, y, r, c] = d.split(','); return `<circle cx="${x}" cy="${y}" r="${r}" fill="rgb(${deep(c)})"/>`; }).join('');
  el.spin.innerHTML = [...Array(8)].map((_, i) => `<path d="M0-6.5v3" stroke-opacity="${0.25 + (0.75 * i) / 7}" transform="rotate(${i * 45})"/>`).join('');
  const bars = [...el.bars.children];

  const fillWords = (n, list) => {
    n.innerHTML = list.map((c, i) => `<span>${i ? ' ' : ''}${c.w}</span>`).join('');
    return [...n.children];
  };
  const draft = fillWords(el.draft, first), typed = fillWords(el.typed, prompt);
  el.saved.textContent = FIRST;
  const pill = Swarm.add(el.pill.querySelector('canvas'));

  const ICON = {
    ctrl: '<svg viewBox="0 0 16 16"><path d="m3.5 10 4.5-5 4.5 5"/></svg>',
    opt: '<svg viewBox="0 0 16 16"><path d="M2 4.5h3.8l4.4 7H14M10.5 4.5H14"/></svg>',
    cmd: '<svg viewBox="0 0 16 16"><path d="M6 6h4v4H6zM6 6V4.3A1.7 1.7 0 1 0 4.3 6zm4 0h1.7A1.7 1.7 0 1 0 10 4.3zm0 4v1.7a1.7 1.7 0 1 0 1.7-1.7zM6 10H4.3A1.7 1.7 0 1 0 6 11.7z"/></svg>',
  };
  const chars = (s) => [...s].map((c) => [c, 1]);
  const ROWS = [
    chars('`1234567890'), [['', 1.5], ...chars('QWERTYUIO')], [['', 1.75], ...chars('ASDFGHJKL')],
    [['', 2.25], ...chars('ZXCVBNM,')], [['fn', 1], ['control', 1], ['option', 1], [ICON.cmd, 1.25], ['space', 5]],
  ];
  let keys = [];
  // KeyboardMap.framing and KeyboardArt for ⌃⌥Space.
  function keyboard(w, h) {
    const margin = min(28, max(14, h * 0.1)), side = min(26, max(12, w * 0.08));
    const fx = 1, fw = 4.95, mid = fx + fw / 2;
    const u = max(8, min(min(60, max(30, min(w / 6.6, h / 4.6))), (w - side) / fw));
    const left = max(-side / u, mid - w / u / 2 - side / 2 / u);
    const ox = -left * u, oy = h - margin - 5 * u, gap = max(3, u * 0.11);
    const box = (x, y, k) => `left:${ox + x * u + gap / 2}px;top:${oy + y * u + gap / 2}px;width:${k * u - gap}px;height:${u - gap}px`;
    let board = '', raised = '';
    ROWS.forEach((row, y) => {
      let x = 0;
      for (const [label, k] of row) {
        if (y === 4 && ['control', 'option', 'space'].includes(label)) {
          const face = label === 'space' ? '<em>space</em>' : `${label === 'control' ? ICON.ctrl : ICON.opt}<small>${label}</small>`;
          const lx = ((min(x + k, left + w / u) - x) / 2) * u - gap / 2;
          raised += `<div class="key ${label}" style="${box(x, y, k)};--lx:${lx}px"><span>${face}</span><span>${face}</span></div>`;
        } else board += `<i${label === ICON.cmd ? ' class="mid"' : ''} style="${box(x, y, k)}">${label}</i>`;
        x += k;
      }
    });
    const mask = `radial-gradient(${max(w * 0.62, fw * u * 0.75)}px ${max(h * 0.75, u * 0.8)}px at ${ox + mid * u}px ${oy + 4.5 * u}px,#000 40%,transparent)`;
    el.keys.innerHTML = `<div class="board" style="-webkit-mask-image:${mask};mask-image:${mask}">${board}</div>${raised}`;
    el.keys.style.setProperty('--u', `${u}px`);
    el.keys.classList.toggle('bare', u < 40);
    keys = [...el.keys.querySelectorAll('.key')].map((n) => ({ n, lit: n.lastChild, w: n.offsetWidth, h: n.offsetHeight, u }));
  }

  /* ---------- The iPhone's light and wave ---------- */
  const g = el.touchArt.getContext('2d');
  let scr = null;
  const rgba = (c, a) => `rgba(${c.map((v) => Math.round(v * 255))},${r3(a)})`;
  const FIELD = [[0, [0.8, 0.74, 1], 1], [0.22, [0.86, 0.83, 1], 1], [0.45, [0.92, 0.92, 1], 1], [0.68, [0.96, 0.96, 1], 1], [1, [1, 1, 1], 1]];
  const GLINT = [[0, [0.62, 0.82, 1], 1], [0.23, [0.7, 0.87, 1], 0.89], [0.57, [0.78, 0.91, 1], 0.35], [1, [0.78, 0.91, 1], 0]];
  const mixc = (p, q, t) => p.map((v, i) => v + (q[i] - v) * t);
  function glow(stops, r, a) {
    const grad = g.createRadialGradient(scr.tx, scr.ty, 0, scr.tx, scr.ty, r);
    for (const [o, c, al] of stops) grad.addColorStop(o, rgba(c, al));
    g.globalAlpha = a; g.fillStyle = grad; g.fillRect(0, 0, scr.w, scr.h);
  }
  function drawTouch(time, level) {
    const { w, h, full, wave } = scr;
    g.globalAlpha = 1; g.fillStyle = '#fff'; g.fillRect(0, 0, w, h);
    const strength = 0.45 + 0.55 * level, reach = 0.16 * (1.1 + 0.8 * level), radius = hypot(w, full) * 1.24 * reach;
    glow(FIELD, radius, strength);
    glow(GLINT, radius * 0.62, strength * (1 - 0.44 * reach));
    const peak = 0.6 * (0.35 + 0.65 * level);
    glow([...Array(13)].map((_, i) => {
      const u = (i / 12) * 2.4, v = (exp(-u * u * 1.3) * 0.9 + exp(-u * u * 0.3) * 0.3) * peak;
      return [i / 12, [0.36, 0.6, 1], i === 12 ? 0 : min(1, v) * min(1, (2.4 - u) / 0.8)];
    }), w * (0.1 + 0.05 * level) * 2.4, 1);

    const phase = 1.68 * time + 0.3 * sin(0.9 * time), a = 0.1 + 0.18 * level, k = wave / 3, d = max(0.8, k * 0.035);
    g.lineWidth = d; g.lineCap = 'round'; g.setLineDash([0.01, d * 1.7]);
    for (let row = -9; row <= 9; row++) {
      const v = row / 9, grad = g.createLinearGradient(w / 2 - wave / 2, 0, w / 2 + wave / 2, 0);
      g.beginPath();
      for (let s = 0; s <= 36; s++) {
        const u = s / 36, x = -1.5 + 3 * u;
        const env = exp(-((0.91 * x) ** 2)) * (1 - 0.71 * smooth(1.04, 1.66, abs(x)));
        const crest = 4.1 * x - phase + 2.7 * v, curl = 6.6 * x + 0.79 * phase - 3.8 * v;
        const y = env * ((0.2 + 0.18 * a) * v + (0.068 + 0.345 * a) * sin(crest) + (0.026 + 0.087 * a) * cos(curl));
        g[s ? 'lineTo' : 'moveTo'](w / 2 + x * k, scr.wy + y * k * 1.1);
        if (s % 3) continue;
        const weight = (1 - smooth(0.6, 1.45, abs(x))) * (1 - 0.85 * smooth(0.4, 1.1, abs(v)));
        const focus = (0.52 + 0.48 * cos(3.2 * x - 1.87 * v - 0.95 * phase)) * 0.51 + (0.5 + 0.5 * cos(crest)) * 0.49;
        let c = mixc([0.5, 0.4, 1], [0.3, 0.55, 1], 0.5 + 0.5 * sin(1.7 * x - 2.7 * v - 0.83 * phase));
        c = mixc(c, [0.95, 0.45, 0.7], smooth(0.87, 1, 0.5 + 0.5 * sin(2.5 * x + 2.8 * v + 0.52 * phase)));
        c = mixc(c, [0.42, 0.4, 0.95], 0.85 * smooth(0.54, 1, focus));
        grad.addColorStop(u, rgba(c, min(1, (0.3 + 0.6 * focus) * weight * 1.15)));
      }
      g.strokeStyle = grad; g.lineDashOffset = time * 6 * cos(2.45 * v) + row; g.stroke();
    }
    g.setLineDash([]);
  }

  /* ---------- Handoff into History ---------- */
  const rect = (x, y, w, h, r = 12) => {
    r = max(0, min(r, h / 2));
    return `M${x + r} ${y}h${w - 2 * r}a${r} ${r} 0 0 1 ${r} ${r}v${h - 2 * r}a${r} ${r} 0 0 1 ${-r} ${r}h${-(w - 2 * r)}a${r} ${r} 0 0 1 ${-r} ${-r}v${-(h - 2 * r)}a${r} ${r} 0 0 1 ${r} ${-r}z`;
  };
  // An outline that ignores the seams where shapes overlap.
  const shape = (d, id) => `<mask id="${id}" maskUnits="userSpaceOnUse" x="-20" y="-20" width="${L.W + 40}" height="400"><rect x="-20" y="-20" width="${L.W + 40}" height="400" fill="#fff"/><path d="${d}" fill="#000"/></mask>`
    + `<path d="${d}" fill-opacity=".055"/><path d="${d}" fill="none" stroke="rgb(0,122,255)" stroke-opacity=".3" stroke-width="1.6" mask="url(#${id})"/>`;
  function drawLift(p) {
    const { W, rowH } = L, extra = max(0, 84 - rowH), dist = 96, y = dist * p, h = rowH + extra * (1 - p);
    const pinch = 0.8, recoil = clamp((p - pinch) / 0.15);
    const opening = clamp((p - 0.1) / 0.2), gap = (12 * p + 8 * sin(p * PI)) * opening;
    if (gap < 0.5) { el.liftBar.innerHTML = ''; el.liftRow.innerHTML = shape(rect(0, 0, W, y + h), 'm1'); return; }
    const bar = y - gap + (84 - y + gap) * recoil, c = W / 2;
    const tension = min(1, p / pinch), pull = max(0, W / 2 - 48) * (1 - opening) ** 2;
    const waist = pull + (6 + 14 * (1 - tension) ** 2) * min(1, (1 - tension) * 9), spread = waist + 18;
    const split = y + (bar - y) * 0.6;
    let neck = '';
    if (recoil === 0) {
      neck = `M${c - spread} ${y + 1}C${c - waist - 7} ${y} ${c - waist} ${y + (split - y) * 0.55} ${c - waist} ${split}C${c - waist} ${bar + (split - bar) * 0.55} ${c - waist - 7} ${bar} ${c - spread} ${bar - 1}`
        + `H${c + spread}C${c + waist + 7} ${bar} ${c + waist} ${bar + (split - bar) * 0.55} ${c + waist} ${split}C${c + waist} ${y + (split - y) * 0.55} ${c + waist + 7} ${y} ${c + spread} ${y + 1}z`;
    } else if (recoil < 1) {
      const hd = min(7, 16 * recoil);
      for (const [e, s] of [[y, 1], [bar, -1]]) {
        const tip = e + (split - e) * (1 - recoil);
        neck += `M${c - spread} ${e + s}L${c - spread} ${e}C${c - 7} ${e} ${c - hd} ${tip} ${c} ${tip}C${c + hd} ${tip} ${c + 7} ${e} ${c + spread} ${e}L${c + spread} ${e + s}z`;
      }
    }
    const row = rect(0, y, W, h);
    if (recoil < 1) { el.liftBar.innerHTML = ''; el.liftRow.innerHTML = shape(row + rect(0, 0, W, bar) + neck, 'm1'); }
    else { el.liftBar.innerHTML = shape(rect(0, 0, W, bar), 'm0'); el.liftRow.innerHTML = shape(row, 'm1'); }
  }

  /* ---------- Layout and framing ---------- */
  let L = null;
  function layout() {
    const vw = stage.clientWidth, vh = stage.clientHeight;
    if (!vw || !vh) return;
    const narrow = vw < 600;
    const W = narrow ? 300 : 540, H = narrow ? 290 : 296, cap = 78, cards = narrow ? 1 : 2;
    const cw = (W - 12 * (cards - 1)) / cards, sh = H - cap;
    const winW = W + 28, winH = 38 + 96 + H + 14;
    L = { vw, vh, narrow, W, H, winW, winH, onPhone: narrow };

    el.macCard.hidden = narrow;
    px(el.win, 'width', winW);
    px(el.cards, 'height', H);
    set(el.win, '--lead', narrow ? '72px' : '104px');
    set(el.win, '--pad', narrow ? '12px' : '16px');
    set(el.ready, '--w', narrow ? '48px' : '60px');
    el.ready.querySelector('.small').style.setProperty('--w', narrow ? '48px' : '60px');
    px(el.badge, 'left', W / 2); px(el.badge, 'top', 96 + sh / 2);
    if (!narrow) keyboard(cw, sh);

    const top = max(12, sh * 0.12), pw = min(190, max(60, min(cw * 0.62, (sh - top) / 1.5)));
    el.phone.style.setProperty('--w', `${pw}px`); px(el.phone, 'top', top);
    const gw = pw * 0.916, vis = sh - top - pw * 0.042, k = 3;
    scr = { w: gw, h: vis, full: gw / 0.46, tx: gw / 2, ty: vis * 0.7, wave: gw * 0.7, wy: max(pw * 0.42, vis * 0.36) };
    el.touchArt.width = Math.round(gw * k); el.touchArt.height = Math.round(vis * k);
    el.touchArt.style.height = `${vis}px`;
    g.setTransform(k, 0, 0, k, 0, 0);

    L.rowH = el.row.offsetHeight;
    L.shortH = 38 + 96 + L.rowH + 14;

    // Agent app.
    const aw = narrow ? 300 : 400, ah = narrow ? 290 : 290, col = aw - 28;
    px(el.agent, 'width', aw); px(el.agent, 'height', ah);
    set(el.agent, '--col', `${col}px`);
    typed.forEach((s) => (s.style.display = ''));
    const field = el.typed.parentNode; field.style.minHeight = '';
    field.style.minHeight = `${field.offsetHeight}px`;
    shown = -1;
    const c = el.composer;
    L.aw = aw; L.ah = ah;
    L.c = { x: c.offsetLeft, y: c.offsetTop, w: c.offsetWidth, h: c.offsetHeight };
    // The pill keeps to the right edge, level with the field.
    L.p = narrow ? { x: aw / 2, y: L.c.y + L.c.h + 36, flat: true } : { x: L.c.x + L.c.w + 40, y: L.c.y + L.c.h / 2, flat: false };
    el.pill.firstChild.style.transform = `translate(-50%,-50%) rotate(${narrow ? 0 : -90}deg)`;

    const pad = narrow ? 18 : clamp(vw * 0.07, 32, 80);
    // Leave room for the controls that stay visible.
    L.foot = still || (narrow && matchMedia('(hover: none)').matches) ? 36 : 0;
    const fit = (x, y, w, h, most) => ({ x: x + w / 2, y: y + h / 2, s: min(most, (vw - 2 * pad) / w, (vh - 2 * pad - L.foot) / h) });
    const most = narrow ? 1.6 : 2.3;
    L.wide = fit(0, 0, winW, winH, most);
    // While reading, lean in on the status box and the card in use.
    L.near = narrow ? { ...L.wide, s: L.wide.s * 1.03 }
      : { x: L.wide.x - 70, y: L.wide.y, s: min(L.wide.s * 1.22, (vh - pad) / winH) };
    L.mid = { ...L.wide, s: L.wide.s * (narrow ? 1.03 : 1.1) };
    L.hist = fit(0, 0, winW, L.shortH, min(most, L.wide.s * (narrow ? 1.03 : 1.3)));
    if (!narrow) L.hist.s = min(L.wide.s * 1.2, (vw - pad) / winW);
    L.app = fit(0, 0, aw, ah, most);
    L.app.s = min(L.app.s, L.wide.s * (narrow ? 1 : 1.05));
    // Once the field has focus, only it and the pill stay in view.
    L.focus = narrow ? fit(L.c.x, L.c.y, L.c.w, L.c.h + 52, min(most, L.app.s * 1.15))
      : fit(L.c.x, L.c.y, L.c.w + 56, L.c.h, min(2.6, L.app.s * 1.4));
    drawn = -1;
    el.cam.classList.add('ready');
  }
  const blend = (a, b, x) => ({ x: mix(a.x, b.x, x), y: mix(a.y, b.y, x), s: a.s * (b.s / a.s) ** x });
  const look = (v) => tf(el.cam, `translate(${(L.vw / 2 - v.x * v.s).toFixed(2)}px,${(L.vh / 2 - L.foot / 2 - v.y * v.s).toFixed(2)}px) scale(${v.s.toFixed(4)})`);

  function point(from, to, t, a, click, until) {
    const m = glide(seg(t, a, click - a - 0.12));
    const press = span(t, click - 0.08, click + 0.06, 0.08, 0.14);
    const x = mix(from[0], to[0], m), y = mix(from[1], to[1], m) + sin(m * PI) * 14;
    op(el.cursor, seg(t, a - 0.1, 0.2) * (1 - seg(t, until, 0.25)));
    tf(el.cursor, `translate(${(x - 4.6).toFixed(2)}px,${(y - 2.8).toFixed(2)}px) scale(${r3(1 - 0.14 * press)})`);
  }

  let shown = -1, drawn = -1, lifted = -1;
  function render(t) {
    if (!L) return;
    const inApp = t >= T.open - 0.1;
    if (!inApp) { op(el.agent, 0); op(el.pill, 0); firstUse(t); } else { op(el.win, 0); agent(t); }
  }
  const speaking = (t) => max(span(t, T.hold, T.release, 0.8, 1.5), span(t, T.pill, T.stop, 0.8, 1.5));

  function firstUse(t) {
    let v = blend(L.wide, L.near, glide(seg(t, T.hold - 0.1, 1.3)));
    v = blend(v, L.mid, glide(seg(t, T.release, 1.1)));
    v = blend(v, L.hist, glide(seg(t, T.land + 0.05, 1)));
    look(still ? (t > T.land ? L.hist : L.wide) : v);

    const enter = still ? 1 : out(seg(t, 0, 0.5)), gone = out(seg(t, T.close + 0.08, 0.28));
    const shrink = glide(seg(t, T.land + 0.05, 1));
    const h = mix(L.winH, L.shortH, shrink);
    px(el.win, 'height', h);
    op(el.win, enter * (1 - gone));
    set(el.win, 'transformOrigin', `${L.winW / 2}px ${h / 2}px`);
    tf(el.win, `scale(${r3(mix(0.97, 1, enter) * mix(1, 0.94, gone))})`);
    set(el.closer, '--x', t > T.close - 0.2 ? 1 : 0);

    const on = out(seg(t, T.hold, 0.3)), won = out(seg(t, T.won, 0.3)), landed = t >= T.land;
    const reading = on * (1 - won);

    // Status box
    op(el.fill, landed ? out(seg(t, T.land + LIFT * 0.75, 0.15)) : 1 - inout(seg(t, T.hold, 0.25)));
    op(el.fillOn, landed ? 0 : inout(seg(t, T.hold, 0.25)));
    op(el.invite, 1 - seg(t, T.hold, 0.12));
    op(el.live, landed ? 0 : out(seg(t, T.hold + 0.08, 0.22)));
    op(el.ready, out(seg(t, T.land + LIFT * 0.72, 0.15)));
    op(el.hinting, 1 - seg(t, first[0].at, 0.1));
    first.forEach((c, i) => op(draft[i], out(seg(t, c.at, 0.14))));
    const dec = inout(seg(t, T.release, 0.2));
    op(el.bars, 1 - dec);
    op(el.spin, dec * (1 - inout(seg(t, T.won, 0.2))));
    if (t > T.hold && t < T.release + 0.2) {
      const lv = still ? 0.6 : 0.5 + 0.5 * sin(t * 9) * sin(t * 3.1), o = still ? 0.5 : 0.5 + 0.5 * sin(t * 11 + 1) * sin(t * 2.3);
      [4 + 3 * lv, 8 + 5 * lv, 12 + 5 * o, 7 + 3 * o + 4 * lv, 4 + 2 * lv].forEach((b, i) => px(bars[i], 'height', b));
    }
    if (t > T.release && t < T.won + 0.2) tf(el.spin, `rotate(${Math.floor(t * 12) * 45}deg)`);

    // Cards
    const away = out(seg(t, T.land, 0.22));
    op(el.cards, (1 - away) * mix(1, L.narrow || still ? 0.2 : 0.45, won));
    set(el.cards, 'filter', won > 0 && !still ? `blur(${r3(5 * won)}px)` : 'none');
    op(el.badge, 1 - away);
    const [held, other] = L.onPhone ? [el.phoneCard, null] : [el.macCard, el.phoneCard];
    [el.macCard, el.phoneCard].forEach((c, i) => {
      const e = still ? 1 : out(seg(t, 0.15 + i * 0.1, 0.55));
      op(c, e * (c === other ? mix(1, 0.4, reading) : 1));
      tf(c, `translateY(${r3((1 - e) * 10)}px)`);
    });
    set(held, '--lit', r3(reading));
    const choice = (still ? 1 : out(seg(t, 0.4, 0.5))) * (1 - out(seg(t, T.hold, 0.15)));
    op(el.or, L.narrow ? 0 : choice);
    tf(el.or, `scale(${r3(mix(0.7, 1, 1 - out(seg(t, T.hold, 0.15))))})`);

    op(el.won, out(seg(t, T.won, 0.15)));
    tf(el.won.firstChild, `scale(${r3(still ? 1 : mix(0.667, 1, spring(t - T.won, 0.4, 0.68)))})`);
    set(el.tick, 'strokeDashoffset', still ? 0 : r3(1 - out(seg(t, T.won + 0.12, 0.35))));
    const lab = still ? 1 : out(seg(t, T.won + 0.15, 0.3));
    op(el.wonLabel, lab); tf(el.wonLabel, `translateY(${r3((1 - lab) * 6)}px)`);

    if (t < T.land + 0.3) {
      keys.forEach((k, i) => {
        if (L.narrow) return;
        const d = clamp(spring(t - T.hold, 0.16, 0.9) - spring(t - T.release, 0.3, 0.8), -0.05, 1);
        const inset = still ? 0 : max(1.5, k.u * 0.05) * d;
        tf(k.n, `translateY(${r3(still ? 0 : max(1, k.u * 0.03) * d)}px) scale(${r3(1 - inset / k.w)},${r3(1 - inset / k.h)})`);
        set(k.lit, 'opacity', r3(clamp(d)));
      });
      const level = max(span(t, T.demo, T.demoEnd, 0.5, 0.5), L.onPhone ? span(t, T.hold, T.release, 0.5, 0.6) : 0);
      const tick = still ? 0 : Math.floor(t * 30);
      if (tick !== drawn || still) { drawn = tick; drawTouch(still ? 2 : 2 + t * 0.7, level); }
    }

    // History
    const p = inout(seg(t, T.land, LIFT));
    op(el.row, landed ? 1 : 0);
    tf(el.row, `translateY(${r3(96 * (still ? 1 : p))}px)`);
    op(el.savedAt, still ? 1 : out(seg(t, T.land + LIFT, 0.24)));
    const lifting = landed && !still && t < T.land + LIFT + 0.6;
    op(el.lift, lifting ? 1 : 0);
    if (lifting) {
      if (p !== lifted) { lifted = p; drawLift(p); }
      op(el.liftBar, 1 - clamp((p - 0.92) / 0.08));
      op(el.liftRow, 1 - out(seg(t, T.land + LIFT, 0.6)));
    }

    if (!still && t > T.aim - 0.2) point([L.winW * 0.42, 38 + 96 + L.rowH + 30], [20, 19], t, T.aim, T.close, T.close + 0.12);
    else op(el.cursor, 0);
  }

  function agent(t) {
    const v = still ? L.focus : blend(L.app, L.focus, glide(seg(t, T.click + 0.05, 1.1)));
    look(v);
    // A plain rise from below the frame.
    const rise = still ? 1 : out(seg(t, T.open, 0.7));
    const below = (L.vh / 2) / v.s + L.app.y + 20;
    tf(el.agent, `translateY(${r3((1 - rise) * below)}px)`);
    op(el.agent, 1 - inout(seg(t, T.leave, 0.45)));
    const alone = still ? 1 : inout(seg(t, T.click + 0.15, 0.7));
    op(el.chat, 1 - alone * 1.3); op(el.bar, 1 - alone * 1.3); op(el.shell, 1 - alone);
    set(el.composer, '--float', r3(0.3 * alone));

    const { c } = L;
    if (still) op(el.cursor, 0);
    else point([c.x + c.w * 0.8, c.y + c.h + 60], [c.x + c.w * 0.55, c.y + 34], t, T.reach, T.click, T.pill);

    op(el.ring, out(seg(t, T.click, 0.15)));
    let n = 0; while (n < prompt.length && t >= prompt[n].at) n++;
    if (n !== shown) { shown = n; typed.forEach((s, i) => (s.style.display = i < n ? '' : 'none')); }
    op(el.ghost, n ? 0 : 1);
    op(el.send, mix(0.2, 1, out(seg(t, prompt[0].at, 0.2))));
    const since = t - (n ? prompt[n - 1].at : T.click);
    op(el.caret, t >= T.click && (still || since % 1.06 < 0.56) ? 1 : 0);

    // The pill slides out of its edge and unfolds along it.
    const o = still ? 1 : max(0, spring(t - T.pill, 0.42, 0.78) - spring(t - T.hide, 0.3, 1));
    const a = still ? 1 : seg(t, T.pill, 0.15) * (1 - seg(t, T.hide + 0.1, 0.2));
    op(el.pill, a);
    if (a > 0) {
      const thick = mix(14, 32, o), long = mix(30, 98, o), slide = (1 - o) * 14;
      const [w, h] = L.p.flat ? [long, thick] : [thick, long];
      px(el.pill, 'width', w); px(el.pill, 'height', h);
      tf(el.pill, `translate(${r3(L.p.x - w / 2 + (L.p.flat ? 0 : slide))}px,${r3(L.p.y - h / 2 + (L.p.flat ? slide : 0))}px)`);
      op(el.pill.firstChild, clamp(o * 1.4 - 0.3));
      pill.draw(still ? 1.3 : t - T.pill, still ? 1 : 1 - inout(seg(t, T.stop, 0.3)));
    }
  }

  let still = false;
  window.Story = {
    T, render, speaking,
    layout() { lifted = -1; layout(); },
    still(on) { still = on; },
    frames: [T.release - 0.2, T.stop - 0.1],
  };
})();
