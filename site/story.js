// The demo: click into an agent app, hold, and watch the prompt arrive.
// Every frame is a pure function of time, so the loop can pause or jump.
// Sizes and motion follow Mac/FirstUse*.swift and IndicatorPresence.swift.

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


  const PROMPT = 'refactor the checkout flow and add tests for discounts';
  // Words arrive in small, uneven bursts.
  const cues = (text, start, pace) => {
    let at = start;
    return text.split(' ').map((w, i) => { const c = { w, at }; at += pace * (0.6 + 0.5 * abs(sin(i * 2.4 + 1)) + w.length * 0.05); return c; });
  };
  const T = { reach: 0.3, click: 1.0, cue: 1.4, hold: 2.6, pill: 2.75 };
  const prompt = cues(PROMPT, T.pill + 0.5, 0.3);
  T.stop = prompt.at(-1).at + 0.45;
  T.hide = T.stop + 0.3;
  T.leave = T.hide + 1.3;
  T.end = Math.ceil((T.leave + 0.95) * 10) / 10;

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
  const typed = fillWords(el.typed, prompt);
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


  /* ---------- Layout and framing ---------- */
  let L = null;
  function layout() {
    const vw = stage.clientWidth, vh = stage.clientHeight;
    if (!vw || !vh) return;
    const narrow = vw < 600;
    L = { vw, vh, narrow, onPhone: narrow };

    const aw = narrow ? 300 : 400, ah = 290, col = aw - 28;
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

    // The hold cue sits under the field, laid out at first-use size and scaled to fit.
    const cards = narrow ? 1 : 2, W = narrow ? 260 : 480, H = narrow ? 220 : 250, cap = 64;
    const cw = (W - 12 * (cards - 1)) / cards, sh = H - cap;
    const span_ = narrow ? L.c.w * 0.8 : L.c.w + 56, k_ = span_ / W;
    L.cue = { x: L.c.x + (narrow ? (L.c.w - span_) / 2 : 0), y: L.c.y + L.c.h + (narrow ? 70 : 20), k: k_, h: H * k_ };
    el.macCard.hidden = narrow;
    px(el.cue, 'width', W); px(el.cue, 'height', H);
    px(el.badge, 'left', W / 2); px(el.badge, 'top', sh / 2);
    if (!narrow) keyboard(cw, sh);

    const top = max(12, sh * 0.12), pw = min(190, max(60, min(cw * 0.62, (sh - top) / 1.5)));
    el.phone.style.setProperty('--w', `${pw}px`); px(el.phone, 'top', top);
    const gw = pw * 0.916, vis = sh - top - pw * 0.042, k = 3;
    scr = { w: gw, h: vis, full: gw / 0.46, tx: gw / 2, ty: vis * 0.7, wave: gw * 0.7, wy: max(pw * 0.42, vis * 0.36) };
    el.touchArt.width = Math.round(gw * k); el.touchArt.height = Math.round(vis * k);
    el.touchArt.style.height = `${vis}px`;
    g.setTransform(k, 0, 0, k, 0, 0);

    const pad = narrow ? 18 : clamp(vw * 0.07, 32, 80);
    // Leave room for the controls that stay visible.
    L.foot = narrow && !still && matchMedia('(hover: none)').matches ? 36 : 0;
    const fit = (x, y, w, h, most) => ({ x: x + w / 2, y: y + h / 2, s: min(most, (vw - 2 * pad) / w, (vh - 2 * pad - L.foot) / h) });
    const most = narrow ? 1.6 : 2.3;
    // Same framing as the longer demo, which was sized around a 568 x 444 window.
    const wide = narrow ? fit(0, 0, 328, 438, most) : fit(0, 0, 568, 444, most);
    L.app = fit(0, 0, aw, ah, most);
    L.app.s = min(L.app.s, wide.s * (narrow ? 1 : 1.05));
    // Once the field has focus, only it, the pill and the hold cue stay in view.
    L.focus = fit(L.c.x, L.c.y, narrow ? L.c.w : L.c.w + 56, L.cue.y + L.cue.h - L.c.y, min(2.6, L.app.s * (narrow ? 1.15 : 1.4)));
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

  let shown = -1, drawn = -1;
  const speaking = (t) => span(t, T.hold, T.stop, 0.8, 1.5);

  function cue(t) {
    const away = still ? 0 : inout(seg(t, T.hide, 0.4));
    const vis = still ? 1 : seg(t, T.cue, 0.05) * (1 - away);
    op(el.cue, vis);
    if (!vis) return;
    const { x, y, k } = L.cue;
    tf(el.cue, `translate(${r3(x)}px,${r3(y + 10 * away)}px) scale(${r3(k)})`);
    const reading = still ? 1 : out(seg(t, T.hold, 0.3)) * (1 - out(seg(t, T.stop, 0.3)));
    const [held, other] = L.onPhone ? [el.phoneCard, null] : [el.macCard, el.phoneCard];
    [el.macCard, el.phoneCard].forEach((c, i) => {
      const e = still ? 1 : out(seg(t, T.cue + i * 0.1, 0.5));
      op(c, e * (c === other ? mix(1, 0.45, reading) : 1));
      tf(c, `translateY(${r3((1 - e) * 12)}px)`);
    });
    set(held, '--lit', r3(reading));
    const gone = still ? 1 : out(seg(t, T.hold, 0.15));
    op(el.or, L.narrow ? 0 : out(seg(t, T.cue + 0.25, 0.4)) * (1 - gone));
    tf(el.or, `scale(${r3(mix(0.7, 1, 1 - gone))})`);

    if (!L.narrow) {
      const d = still ? 1 : clamp(spring(t - T.hold, 0.16, 0.9) - spring(t - T.stop, 0.3, 0.8), -0.05, 1);
      keys.forEach((k) => {
        const inset = still ? 0 : max(1.5, k.u * 0.05) * d;
        tf(k.n, `translateY(${r3(still ? 0 : max(1, k.u * 0.03) * d)}px) scale(${r3(1 - inset / k.w)},${r3(1 - inset / k.h)})`);
        set(k.lit, 'opacity', r3(clamp(d)));
      });
    }
    const level = still ? (L.onPhone ? 1 : 0) : max(span(t, T.cue + 0.3, T.hold - 0.3, 0.4, 0.4), L.onPhone ? span(t, T.hold, T.stop, 0.5, 0.6) : 0);
    const tick = still ? 0 : Math.floor(t * 30);
    if (tick !== drawn || still) { drawn = tick; drawTouch(still ? 2 : 2 + t * 0.7, level); }
  }

  function render(t) {
    if (!L) return;
    // Pull back out to the opening view so the loop has no seam.
    const back = still ? 0 : glide(seg(t, T.leave, 0.95));
    look(still ? L.focus : blend(blend(L.app, L.focus, glide(seg(t, T.click + 0.05, 1.0))), L.app, back));
    const alone = still ? 1 : inout(seg(t, T.click + 0.1, 0.6)) * (1 - inout(seg(t, T.leave + 0.1, 0.7)));
    op(el.chat, 1 - alone * 1.3); op(el.bar, 1 - alone * 1.3); op(el.shell, 1 - alone);
    set(el.composer, '--float', r3(0.3 * alone));

    const { c } = L;
    const clear = still ? 0 : inout(seg(t, T.leave, 0.3));
    if (still) op(el.cursor, 0);
    else point([c.x + c.w * 0.8, c.y + c.h + 60], [c.x + c.w * 0.55, c.y + 34], t, T.reach, T.click, T.cue + 0.2);

    op(el.ring, out(seg(t, T.click, 0.15)) * (1 - clear));
    let n = 0; while (clear < 1 && n < prompt.length && t >= prompt[n].at) n++;
    if (n !== shown) { shown = n; typed.forEach((s, i) => (s.style.display = i < n ? '' : 'none')); }
    op(el.typed, 1 - clear);
    op(el.ghost, n ? 0 : t > T.leave ? seg(t, T.leave + 0.3, 0.3) : 1);
    op(el.send, mix(0.2, 1, out(seg(t, prompt[0].at, 0.2)) * (1 - clear)));
    const since = t - (n ? prompt[n - 1].at : T.click);
    op(el.caret, t >= T.click && clear < 1 && (still || since % 1.06 < 0.56) ? 1 - clear : 0);

    cue(t);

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
    T, render, speaking, layout,
    still(on) { still = on; },
    frame: T.stop - 0.1,
  };
})();
