// The guided walkthrough. Every frame is a pure function of time, so
// visitors can jump to any step and the loop always looks the same.

(function () {
  const $ = (s) => document.querySelector(s);
  const $$ = (s) => [...document.querySelectorAll(s)];
  const { min, max, sin, exp, floor, PI } = Math;
  const reduced = matchMedia('(prefers-reduced-motion: reduce)').matches;
  const params = new URLSearchParams(location.search);

  /* ---------- Timeline, in seconds ---------- */
  const FIRST = 'add a dark mode toggle to the settings page';
  const SECOND = 'add a regression test for the empty cart and open a pull request';
  const T = {
    demo: 0.7, demoEnd: 1.9,
    hold: 2.7, speak: 3.5, release: 6.5, success: 7.0, land: 8.5,
    leave: 10.0, close: 10.9, launch: 12.0, focus: 13.5,
    again: 14.3, dictate: 14.9, stop: 18.5, sent: 19.0, end: 21.6,
  };
  const LENGTH = 22;
  // `still` is the moment shown when the walkthrough is paused on a step.
  const STEPS = [
    { at: 0, still: 3.3, alt: 'The LipSync window shows two ways to start: hold Control Option Space on the Mac, or press the iPhone screen.' },
    { at: T.speak, still: 8.0, alt: `Words appear in the LipSync window as they are mouthed: “${FIRST}”. A green check says Success and the phrase moves into History.` },
    { at: T.leave, still: 14.0, alt: 'The LipSync window closes. An agent app opens and a click focuses its text field.' },
    { at: T.again, still: 17.6, alt: `The LipSync pill appears at the right edge of the screen and text arrives in the agent’s field: “${SECOND}”.` },
  ];

  const clamp = (x) => min(1, max(0, x));
  const seg = (t, a, d) => clamp((t - a) / d);
  const out = (x) => 1 - (1 - x) ** 3;
  const inout = (x) => (x < 0.5 ? 4 * x * x * x : 1 - (-2 * x + 2) ** 3 / 2);
  const soft = (x) => x * x * (3 - 2 * x);
  // A damped spring that settles near 1.
  const spring = (x) => (x >= 1 ? 1 : 1 - exp(-6.5 * x) * Math.cos(8 * x) * (1 - x ** 3));
  const fade = (t, a, d = 0.25) => out(seg(t, a, d));
  const span = (t, a, b, i = 0.25, o = i) => min(fade(t, a, i), 1 - fade(t, b, o));
  const move = (x) => (reduced ? 0 : x);

  // Words arrive at an uneven, speech-like pace.
  function phrase(text, a, b) {
    const words = text.split(' ');
    const weight = words.map((w, i) => 2 + w.length * 0.6 + ((i * 7) % 3) * 0.7);
    const total = weight.slice(0, -1).reduce((s, w) => s + w, 0);
    let sum = 0;
    const times = words.map((w, i) => { const at = a + ((b - a) * sum) / total; sum += weight[i]; return at; });
    return { words, times };
  }

  /* ---------- Static art ---------- */
  const svg = (d, s = 16) => `<svg viewBox="0 0 16 16" width="${s}" height="${s}" aria-hidden="true">${d}</svg>`;
  const CTRL = '<path d="m3.5 10 4.5-5 4.5 5"/>', OPT = '<path d="M2 4.5h3.8l4.4 7H14M10.5 4.5H14"/>';
  const KEYS = `${svg(CTRL, 12)}${svg(OPT, 12)}Space`;
  $$('[data-keys]').forEach((e) => { e.innerHTML = KEYS; });
  $$('kbd').forEach((e) => { e.innerHTML = `<span class="sr">Control Option Space</span>${svg(CTRL, 11)}${svg(OPT, 11)}<span aria-hidden="true">Space</span>`; });

  $('#side').innerHTML = [
    ['History', '<circle cx="8" cy="8" r="6.3"/><path d="M8 4.5V8H5.3"/>'],
    ['Shortcuts', '<path d="M6 6h4v4H6zM6 6V4.3A1.7 1.7 0 1 0 4.3 6H6zm4 0h1.7A1.7 1.7 0 1 0 10 4.3V6zm0 4v1.7a1.7 1.7 0 1 0 1.7-1.7H10zM6 10H4.3A1.7 1.7 0 1 0 6 11.7V10z"/>'],
    ['Learning', '<path d="M1 6.2 8 3l7 3.2L8 9.4z"/><path d="M4 7.8v3.4c1 1.3 2.4 1.9 4 1.9s3-.6 4-1.9V7.8M14.2 6.8v3.6"/>'],
    ['Settings', '<path d="M6.23 3.00L6.71 0.92L9.29 0.92L9.77 3.00L11.44 3.97L13.49 3.34L14.78 5.57L13.21 7.03L13.21 8.97L14.78 10.43L13.49 12.66L11.44 12.03L9.77 13.00L9.29 15.08L6.71 15.08L6.23 13.00L4.56 12.03L2.51 12.66L1.22 10.43L2.79 8.97L2.79 7.03L1.22 5.57L2.51 3.34L4.56 3.97Z"/><circle cx="8" cy="8" r="2.35"/>'],
  ].map(([n, d]) => `<span>${svg(d)}${n}</span>`).join('');

  // The dots of the app icon, without its tile.
  fetch(new URL('icon.svg', document.currentScript.src)).then((r) => r.text()).then((x) => {
    $('#dots').innerHTML = (x.match(/<circle[^>]*>/g) || []).join('');
  }).catch(() => {});

  const E = {};
  for (const id of ['stage', 'desk', 'win', 'x', 'plate', 'invite', 'livebox', 'ghost', 'draft', 'bars', 'spin', 'ready', 'under', 'first', 'cards', 'card-mac', 'card-phone', 'kb', 'touch', 'glow', 'wave', 'or', 'success', 'mark', 'row', 'contour', 'saved', 'agent', 'composer', 'field', 'ask', 'typed', 'caret', 'send', 'dock', 'dock-agent', 'dock-dot', 'holding', 'pill', 'ripple', 'cursor', 'status', 'appname', 'track', 'now', 'play', 'alt', 'light']) E[id] = document.getElementById(id);

  function words(el, p) {
    el.innerHTML = p.words.map((w) => `<span>${w}</span>`).join(' ');
    const spans = [...el.children];
    let shown = -1;
    return (t) => {
      let n = 0;
      while (n < spans.length && t >= p.times[n]) n++;
      if (n !== shown) { spans.forEach((s, i) => { s.hidden = i >= n; }); shown = n; }
      for (let i = max(0, n - 2); i < n; i++) spans[i].style.opacity = 0.25 + 0.75 * fade(t, p.times[i], 0.16);
      return n;
    };
  }
  const draft = words(E.draft, phrase(FIRST, T.speak + 0.1, T.release - 0.45));
  const typed = words(E.typed, phrase(SECOND, T.dictate, T.stop - 0.4));
  E.saved.textContent = FIRST;
  const phoneWave = Swarm.add(E.wave, 'phone', { t: 3.2, a: 0.2, open: 0.1, live: 0 });
  const pillWave = Swarm.add(E.pill.querySelector('canvas'), 'pill', { t: 3.2, a: 0.3, open: 0.14, live: 1 });
  const bars = [...E.bars.children];

  /* ---------- Layout ---------- */
  let G = null, keys = [];
  const place = (el, r) => Object.assign(el.style, { left: r.x + 'px', top: r.y + 'px', width: r.w + 'px', height: r.h + 'px' });
  // Center of an element in desktop points, ignoring transforms.
  function center(el, fx = 0.5, fy = 0.5) {
    let x = el.offsetWidth * fx, y = el.offsetHeight * fy;
    for (let n = el; n && n !== E.desk; n = n.offsetParent) { x += n.offsetLeft; y += n.offsetTop; }
    return [x, y];
  }

  function keyboard(w, h, compact) {
    const rows = [
      [[1.5, ''], ...'QWERTYUIOP'.split('').map((c) => [1, c])],
      [[1.75, ''], ...'ASDFGHJKL'.split('').map((c) => [1, c])],
      [[2.25, '⇧'], ...'ZXCVBNM'.split('').map((c) => [1, c])],
      [[1, 'fn'], [1, 'control'], [1, 'option'], [1.25, '⌘'], [5, 'space']],
    ];
    const u = compact ? 34 : 50, gap = max(3, u * 0.11);
    const ox = compact ? -u * 0.55 : min(w * 0.5 - u * 3.75, 0), oy = h - u * 4 - (compact ? 18 : 26);
    const reach = [w * 0.66, h * 0.8];
    let bg = '', top = '';
    rows.forEach((row, r) => {
      let x = 0;
      for (const [k, name] of row) {
        const box = `left:${ox + x * u + gap / 2}px;top:${oy + r * u + gap / 2}px;width:${k * u - gap}px;height:${u - gap}px`;
        if (name === 'control' || name === 'option') top += `<i class="rk" style="${box}">${svg(name === 'control' ? CTRL : OPT)}<small>${name}</small></i>`;
        else if (name === 'space') top += `<i class="rk space" style="${box};--lx:${min(k * u, w - (ox + x * u)) / 2 - gap / 2}px"><span>space</span></i>`;
        else bg += `<i${name === '⌘' ? ' class="mid"' : ''} style="${box}">${name}</i>`;
        x += k;
      }
    });
    const mask = `radial-gradient(${reach[0]}px ${reach[1]}px at ${w * 0.5}px ${oy + 3.5 * u}px, #000 40%, transparent)`;
    E.kb.style.setProperty('--u', u + 'px');
    E.kb.innerHTML = `<div class="kb-bg" style="-webkit-mask-image:${mask};mask-image:${mask}">${bg}</div>${top}`;
    keys = [...E.kb.querySelectorAll('.rk')];
  }

  function layout() {
    const W = E.stage.clientWidth, H = E.stage.clientHeight;
    if (!W || !H) return;
    const compact = W < 600;
    // Points per stage: the window keeps its native size and the desktop scales around it.
    // A tighter window keeps text legible on smaller screens.
    const base = compact ? 0 : W < 900 ? 760 : 860;
    const k = compact ? min(1.25, W / 390) : min(1.4, W / (base + 120), H / 720);
    const w = W / k, h = H / k;
    E.desk.classList.toggle('compact', compact);
    Object.assign(E.desk.style, { width: w + 'px', height: h + 'px', transform: `scale(${k})` });

    const top = compact ? 26 : 30, floorY = h - (compact ? 66 : 84);
    const mid = (bh) => top + (floorY - top - bh) / 2;
    const ww = compact ? w - 20 : base, wh = compact ? min(400, floorY - top - 24) : 490;
    const win = { x: (w - ww) / 2, y: mid(wh), w: ww, h: wh };
    const aw = compact ? w - 54 : base, ah = compact ? floorY - top - 64 : min(490, floorY - top - 90);
    const agent = { x: compact ? 10 : (w - aw) / 2, y: compact ? top + 12 : mid(ah) - 14, w: aw, h: ah };
    place(E.win, win); place(E.agent, agent);
    E.holding.style.top = agent.y + agent.h + (compact ? 10 : 16) + 'px';

    const cap = compact ? 64 : 78, badge = compact ? 28 : 34;
    const cw = E.kb.clientWidth, ch = E.kb.clientHeight;
    E.first.style.setProperty('--cap', cap + 'px');
    E.first.style.setProperty('--badge', badge + 'px');
    E.first.style.setProperty('--mid', ch / 2 + 'px');
    keyboard(cw, ch, compact);

    const ptop = max(12, ch * 0.12), pw = min(190, max(60, min(cw * 0.62, (ch - ptop) / 1.5)));
    const vis = ch - ptop - pw * 0.042;
    E.touch.style.setProperty('--w', pw + 'px');
    E.touch.style.setProperty('--top', ptop + 'px');
    E.touch.style.setProperty('--ty', vis * 0.7 + 'px');
    E.touch.style.setProperty('--wy', max(pw * 0.42, vis * 0.36) + 'px');

    const rowH = E.row.offsetHeight;
    const field = center(E.field, compact ? 0.45 : 0.3, 0.3);
    G = {
      w, h, compact, win, agent, rowH,
      lift: E.under.offsetTop - E.plate.offsetTop,
      path: [[win.x + win.w * 0.42, win.y + win.h * 0.62], center(E.x), center(E['dock-agent']), field, [field[0] + (compact ? 90 : 220), field[1] + (compact ? 40 : 30)]],
    };
    sizeLight();
    render(t);
  }

  /* ---------- Drawing ---------- */
  const memo = new Map();
  function set(el, prop, v) {
    let m = memo.get(el);
    if (!m) memo.set(el, (m = {}));
    if (m[prop] === v) return;
    m[prop] = v;
    if (prop[0] === '-') el.style.setProperty(prop, v); else el.style[prop] = v;
  }
  const r3 = (v) => Math.round(v * 1000) / 1000;
  function show(el, o) {
    o = r3(o);
    set(el, 'opacity', o);
    set(el, 'visibility', o > 0 ? '' : 'hidden');
  }
  // The waves need 30 frames a second at most.
  const drawn = new Map();
  const due = (el, t) => { if (Math.abs(t - (drawn.get(el) ?? -9)) < 0.03) return false; drawn.set(el, t); return true; };
  const text = (el, s) => { if (el.textContent !== s) el.textContent = s; };

  const steps = $$('.step');
  let current = -1;
  const stepAt = (t) => { let i = 0; while (i < STEPS.length - 1 && t >= STEPS[i + 1].at) i++; return i; };
  const endOf = (i) => (i < STEPS.length - 1 ? STEPS[i + 1].at : LENGTH);

  function drawSteps(t) {
    const i = stepAt(t);
    if (i !== current) {
      current = i;
      steps.forEach((b, j) => {
        if (j === i) b.setAttribute('aria-current', 'step'); else b.removeAttribute('aria-current');
        b.classList.toggle('past', j < i);
      });
      E.now.innerHTML = `<b>${steps[i].querySelector('.label').textContent}.</b> ${steps[i].querySelector('.about').innerHTML}`;
      E.alt.textContent = STEPS[i].alt;
    }
    steps.forEach((b, j) => set(b, '--p', r3(j < i ? 1 : j > i ? 0 : seg(t, STEPS[j].at, endOf(j) - STEPS[j].at))));
  }

  function drawWindow(t) {
    const enter = fade(t, 0, 0.45), gone = soft(seg(t, T.close + 0.08, 0.24));
    const o = enter * (1 - gone);
    show(E.win, o);
    if (o <= 0) return;
    set(E.win, 'transform', `scale(${r3(1 - move(0.03 * (1 - enter) + 0.04 * gone))})`);

    const landed = t >= T.land;
    const live = fade(t, T.hold, 0.25);
    set(E.plate, '--on', landed ? 0 : r3(live));
    show(E.invite, 1 - fade(t, T.hold, 0.12));
    show(E.livebox, landed ? 0 : fade(t, T.hold + 0.08, 0.22));
    const n = draft(t);
    show(E.ghost, n ? 0 : 1);
    show(E.bars, 1 - fade(t, T.release, 0.2));
    show(E.spin, span(t, T.release, T.success, 0.2, 0.15));
    if (t >= T.hold && t < T.release + 0.2) {
      const base = [0.35, 0.65, 0.9, 0.6, 0.3];
      bars.forEach((b, i) => set(b, 'transform', `scaleY(${r3(base[i] * (0.8 + move(0.25 * sin(t * 8 + i * 1.7))))})`));
    }
    if (t >= T.release && t < T.success + 0.2) set(E.spin, 'transform', `rotate(${Math.round(move(t * 400) % 360)}deg)`);

    // Cards
    const won = fade(t, T.success, 0.3);
    const cards = 1 - fade(t, T.land, 0.16);
    show(E.first, cards);
    if (cards > 0) {
      const held = fade(t, T.hold, 0.3);
      set(E.cards, 'opacity', r3(1 - (reduced ? 0.8 : 0.6) * won));
      set(E.cards, 'filter', won > 0 && !reduced ? `blur(${r3(5 * won)}px)` : 'none');
      set(E['card-mac'], '--lit', r3(held));
      set(E['card-phone'], 'opacity', r3(1 - 0.6 * held));
      const down = span(t, T.hold, T.release, 0.12, 0.2);
      keys.forEach((k) => set(k, '--d', r3(down)));
      const touch = soft(seg(t, T.demo, 0.5)) * (1 - soft(seg(t, T.demoEnd, 0.6)));
      set(E.glow, 'opacity', r3(touch));
      const badge = 1 - fade(t, T.hold, 0.15);
      show(E.or, badge);
      set(E.or, 'transform', `scale(${r3(1 - move(0.3 * (1 - badge)))})`);
      show(E.success, fade(t, T.success, 0.15));
      if (t >= T.success) {
        set(E.success.firstElementChild, 'transform', `scale(${r3(1 - move(0.33 * (1 - spring(seg(t, T.success, 0.6)))))})`);
        E.mark.style.strokeDashoffset = r3(move(1 - fade(t, T.success + 0.12, 0.35)));
        const label = fade(t, T.success + 0.15, 0.3), b = E.success.lastElementChild;
        set(b, 'opacity', r3(label));
        set(b, 'transform', `translateY(${r3(move(6 * (1 - label)))}px)`);
      }
      if (!reduced && due(E.wave, t)) phoneWave.pose(3.2 + t * 0.35, touch);
    }

    // The phrase travels from the status box into History.
    const p = reduced ? 1 : inout(seg(t, T.land, 0.42));
    show(E.row, landed ? (reduced ? fade(t, T.land, 0.2) : 1) : 0);
    show(E.ready, fade(t, T.land + 0.22, 0.22));
    if (landed) {
      set(E.row, 'transform', `translateY(${r3(-G.lift * (1 - p))}px)`);
      set(E.contour, 'bottom', r3(-max(0, 84 - G.rowH) * (1 - p)) + 'px');
      set(E.contour, 'opacity', r3(1 - fade(t, T.land + 0.4, 0.3)));
      set(E.row.lastElementChild, 'opacity', r3(fade(t, T.land + 0.4, 0.24)));
    }
    E.x.classList.toggle('hot', t >= T.close - 0.2);
    E.x.classList.toggle('down', t >= T.close);
  }

  function drawAgent(t) {
    const rise = out(seg(t, T.launch + 0.08, 0.55)), leave = soft(seg(t, T.end, 0.35));
    set(E['dock-dot'], 'opacity', r3(fade(t, T.launch, 0.2) * (1 - leave)));
    const press = t >= T.launch && t < T.launch + 0.14;
    set(E['dock-agent'], 'filter', press ? 'brightness(.7)' : 'none');
    const o = fade(t, T.launch + 0.08, 0.25) * (1 - leave);
    show(E.agent, o);
    if (o > 0) {
      set(E.agent, 'transform', `translateY(${r3(move((1 - rise) * (G.h - G.agent.y) * 0.6))}px) scale(${r3(1 - move(0.03 * leave))})`);
      set(E.composer, '--f', r3(fade(t, T.focus, 0.15)));
      const n = typed(t);
      show(E.ask, n ? 0 : 1);
      const typing = t >= T.dictate && t < T.stop;
      const since = t < T.stop ? t - T.focus : t - T.stop;
      set(E.caret, 'opacity', t >= T.focus && (typing || reduced || floor(since / 0.53) % 2 === 0) ? 1 : 0);
      set(E.send, 'opacity', r3(0.2 + 0.8 * fade(t, T.dictate, 0.2)));
    }

    // The pill slides out of the right edge and unfolds along it.
    const a = seg(t, T.again + 0.1, 0.6), z = soft(seg(t, T.sent, 0.28));
    const po = fade(t, T.again + 0.1, 0.2) * (1 - z);
    show(E.pill, po);
    show(E.holding, span(t, T.again, T.stop, 0.2, 0.25));
    if (po > 0) {
      const s = reduced ? 1 : spring(a) * (1 - z);
      const [W, H, edge] = G.compact ? [28, 100, 8] : [38, 124, 14];
      const pw = 14 + (W - 14) * s, ph = 30 + (H - 30) * s;
      set(E.pill, 'width', r3(pw) + 'px');
      set(E.pill, 'height', r3(ph) + 'px');
      set(E.pill, 'left', r3(G.w - edge - W / 2 - pw / 2) + 'px');
      set(E.pill, 'top', r3(G.agent.y + G.agent.h / 2 - ph / 2) + 'px');
      set(E.pill, 'transform', `translateX(${r3(move(24 * (1 - out(a)) + 16 * z))}px)`);
      set(E.pill, 'background', t >= T.stop ? '#161616' : '#000');
      set(E.pill.firstElementChild, 'opacity', r3(fade(t, T.again + 0.2, 0.25)));
      if (!reduced && due(E.pill, t)) pillWave.pose(3.2 + (t - T.again) * 0.8, 1 - fade(t, T.stop, 0.4));
    }
  }

  function drawCursor(t) {
    const [a, x, d, f, rest] = G.path;
    const legs = [[T.leave + 0.1, T.close - 0.15, a, x], [T.close + 0.3, T.launch - 0.12, x, d], [T.launch + 0.6, T.focus - 0.12, d, f], [T.focus + 0.35, T.again + 0.2, f, rest]];
    let [cx, cy] = a;
    for (const [s, e, p, q] of legs) {
      if (t < s) break;
      const k = reduced ? (t >= (s + e) / 2 ? 1 : 0) : inout(seg(t, s, e - s));
      const bow = sin(k * PI) * 0.06;
      cx = p[0] + (q[0] - p[0]) * k - (q[1] - p[1]) * bow;
      cy = p[1] + (q[1] - p[1]) * k + (q[0] - p[0]) * bow;
    }
    let press = 1, ring = 0;
    for (const c of [T.close, T.launch, T.focus]) {
      if (t >= c && t < c + 0.14) press = 0.86;
      const k = seg(t, c, 0.45);
      if (k > 0 && k < 1) {
        ring = 1 - k;
        set(E.ripple, 'transform', `translate(${r3(cx)}px, ${r3(cy)}px) scale(${r3(reduced ? 0.8 : 0.3 + 0.8 * out(k))})`);
      }
    }
    show(E.ripple, ring);
    show(E.cursor, span(t, T.leave, T.again + 0.1, 0.2, 0.3));
    set(E.cursor, 'transform', `translate(${r3(cx - 5)}px, ${r3(cy - 2.5)}px) scale(${press})`);
  }

  function render(t) {
    drawSteps(t);
    if (!G) return;
    drawWindow(t); drawAgent(t); drawCursor(t);
    text(E.appname, t < T.close + 0.1 ? 'LipSync' : t < T.launch + 0.1 || t >= T.end + 0.2 ? 'Finder' : 'Agent');
    set(E.status, '--g', r3(span(t, T.close + 0.15, T.launch, 0.25, 0.5)));
  }

  /* ---------- Light behind the desktop ---------- */
  const gl = window.createLight && window.createLight(E.light);
  if (!gl) E.light.classList.add('no-gl');
  const L = { uTime: 8, uLive: 0, uIntro: 1, win: [0, 0, 1, 1], copy: [0, 0, 1, 1] };
  function sizeLight() {
    if (!gl) return;
    const c = E.light.getBoundingClientRect(), s = E.stage.getBoundingClientRect();
    gl.resize(c.width, c.height);
    const k = s.width / G.w, x0 = s.left - c.left, y0 = s.top - c.top;
    L.win = [x0 + s.width / 2, y0 + G.win.y * k, (G.win.w * k) / 2, G.win.h * k];
    gl.draw(L);
  }
  // The drift returns to its start over one loop, so the seam is invisible.
  let lit = -1, slow = 0, frozen = false;
  function drawLight(t, force) {
    const live = reduced ? 0 : max(span(t, T.hold, T.release, 0.8, 1.2), span(t, T.again, T.stop, 0.8, 1.2));
    if (!gl || frozen || (!force && Math.abs(t - lit) < (live !== L.uLive ? 0.04 : 0.1))) return;
    lit = t;
    L.uLive = live;
    L.uTime = reduced ? 8 : 8 + 1.6 * sin((2 * PI * t) / LENGTH);
    gl.draw(L);
  }

  /* ---------- Playback ---------- */
  const manual = params.has('record');
  let t = 0, playing = !(reduced || manual || params.has('still')), visible = true, raf = 0, last = 0;
  if (!playing && !manual) t = STEPS[0].still;

  function frame(now) {
    raf = 0;
    const gap = max(0, (now - last) / 1000);
    // Trade resolution for frame rate on slow GPUs.
    slow = gap > 0.06 ? slow + 1 : max(0, slow - 1);
    if (gl && !frozen && slow > 8) { slow = 0; if (gl.degrade()) sizeLight(); else frozen = true; }
    t = (t + min(0.25, gap)) % LENGTH;
    last = now;
    render(t); drawLight(t);
    run();
  }
  function run() {
    if (playing && visible && !document.hidden) { if (!raf) raf = requestAnimationFrame(frame); }
    else if (raf) { cancelAnimationFrame(raf); raf = 0; }
  }
  function wake() { if (!raf) last = performance.now(); run(); }
  function setPlaying(on) {
    playing = on;
    E.play.classList.toggle('paused', !on);
    E.play.setAttribute('aria-label', on ? 'Pause walkthrough' : 'Play walkthrough');
    wake();
  }
  function jump(i) {
    i = (i + STEPS.length) % STEPS.length;
    // The first step skips the fade that only matters when looping.
    t = playing ? (i === 0 ? 0.45 : STEPS[i].at) : STEPS[i].still;
    render(t); drawLight(t, true);
    if (!playing) $('#live').textContent = STEPS[i].alt;
  }
  E.play.onclick = () => setPlaying(!playing);
  E.track.addEventListener('click', (e) => { const b = e.target.closest('.step'); if (b) jump(+b.dataset.step); });
  E.track.addEventListener('keydown', (e) => {
    const d = { ArrowDown: 1, ArrowRight: 1, ArrowUp: -1, ArrowLeft: -1 }[e.key];
    const b = e.target.closest('.step');
    if (!d || !b) return;
    e.preventDefault();
    jump(+b.dataset.step + d);
    steps[current].focus();
  });

  new ResizeObserver(layout).observe(E.stage);
  new IntersectionObserver(([e]) => { visible = e.isIntersecting; wake(); }).observe(E.stage);
  document.addEventListener('visibilitychange', wake);
  if (document.fonts) document.fonts.ready.then(layout);
  layout();
  // Open on the settled window.
  if (playing) t = 0.45;
  render(t);
  setPlaying(playing);
  if (manual) window.story = { length: LENGTH, seek(s) { t = s; drawn.clear(); render(t); drawLight(t, true); } };
})();
