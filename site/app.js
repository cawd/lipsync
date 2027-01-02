(function () {
  const R = window.RELEASE, D = R.download, Q = R.requirements;
  const $ = (s) => document.querySelector(s);
  const $$ = (s) => [...document.querySelectorAll(s)];
  const esc = (s) => String(s).replace(/[&<>"']/g, (c) => `&#${c.charCodeAt(0)};`);
  const reduced = matchMedia('(prefers-reduced-motion: reduce)').matches;
  const touch = matchMedia('(hover: none) and (pointer: coarse)').matches;
  const params = new URLSearchParams(location.search);
  const day = (d) => new Date(d + 'T12:00:00Z').toLocaleDateString('en-US', { month: 'short', day: 'numeric', year: 'numeric', timeZone: 'UTC' });

  /* ---------- Release info ---------- */
  $('#meta').innerHTML = [[D.url && `Version ${R.version}`, D.size], Q.summary].map((g) => g.filter(Boolean)).filter((g) => g.length).map((g) => `<span>${g.map((x) => `<i>${esc(x)}</i>`).join(' ')}</span>`).join(' ');
  $('#log').innerHTML = R.changelog.map((e) => `<li class="entry"><header><h3>v${esc(e.version)}</h3><time datetime="${esc(e.date)}">${day(e.date)}</time></header><ul>${e.notes.map(([lead, detail]) => `<li><b>${esc(lead)}</b> ${esc(detail)}</li>`).join('')}</ul></li>`).join('');
  $('#req').innerHTML = Q.list.map(([k, v]) => `<div><dt>${esc(k)}</dt><dd>${esc(v)}</dd></div>`).join('');
  const older = $('#older');
  older.hidden = R.changelog.length <= 2;
  older.onclick = () => {
    const all = $('#log').classList.toggle('all');
    older.setAttribute('aria-expanded', all);
    older.textContent = all ? 'Show fewer releases' : 'Show earlier releases';
  };

  const dlg = $('#soon');
  for (const dl of $$('[data-download]')) {
    const asButton = (fn) => {
      dl.setAttribute('role', 'button');
      dl.addEventListener('click', (e) => { e.preventDefault(); fn(); });
      dl.addEventListener('keydown', (e) => { if (e.key === ' ') { e.preventDefault(); fn(); } });
    };
    if (D.url && touch && matchMedia('(max-width: 760px)').matches && navigator.clipboard) {
      // A Mac download is no use on a phone, so offer the link instead.
      const label = dl.querySelector('span');
      dl.querySelector('svg').innerHTML = '<path d="M6.8 9.2a3 3 0 0 0 4.3.2l2-2a3 3 0 0 0-4.3-4.2l-1 1M9.2 6.8a3 3 0 0 0-4.3-.2l-2 2a3 3 0 0 0 4.3 4.2l1-1"/>';
      label.textContent = 'Copy link for Mac';
      asButton(async () => {
        try { await navigator.clipboard.writeText(location.origin + location.pathname); } catch { location.href = D.url; return; }
        label.textContent = 'Link copied';
        setTimeout(() => { label.textContent = 'Copy link for Mac'; }, 1800);
      });
    } else if (D.url) { dl.href = D.url; dl.setAttribute('download', ''); } else {
      dl.setAttribute('aria-haspopup', 'dialog');
      asButton(() => dlg.showModal());
    }
  }
  if (D.notify) { $('#notify').href = D.notify; $('#notify').hidden = false; }
  $('#close').onclick = () => dlg.close();
  dlg.addEventListener('click', (e) => {
    const b = dlg.getBoundingClientRect();
    if (e.target === dlg && (e.clientX < b.left || e.clientX > b.right || e.clientY < b.top || e.clientY > b.bottom)) dlg.close();
  });

  /* ---------- Icons and phrases ---------- */
  const svg = (d, s = 16) => `<svg viewBox="0 0 16 16" width="${s}" height="${s}" aria-hidden="true">${d}</svg>`;
  const CAP = '<path d="M1 6.2 8 3l7 3.2L8 9.4z"/><path d="M4 7.8v3.4c1 1.3 2.4 1.9 4 1.9s3-.6 4-1.9V7.8M14.2 6.8v3.6"/>';
  const I = {
    history: svg('<circle cx="8" cy="8" r="6.3"/><path d="M8 4.5V8H5.3"/>'),
    shortcuts: svg('<path d="M6 6h4v4H6zM6 6V4.3A1.7 1.7 0 1 0 4.3 6H6zm4 0h1.7A1.7 1.7 0 1 0 10 4.3V6zm0 4v1.7a1.7 1.7 0 1 0 1.7-1.7H10zM6 10H4.3A1.7 1.7 0 1 0 6 11.7V10z"/>'),
    learning: svg(CAP),
    settings: svg('<path d="M6.23 3.00L6.71 0.92L9.29 0.92L9.77 3.00L11.44 3.97L13.49 3.34L14.78 5.57L13.21 7.03L13.21 8.97L14.78 10.43L13.49 12.66L11.44 12.03L9.77 13.00L9.29 15.08L6.71 15.08L6.23 13.00L4.56 12.03L2.51 12.66L1.22 10.43L2.79 8.97L2.79 7.03L1.22 5.57L2.51 3.34L4.56 3.97Z"/><circle cx="8" cy="8" r="2.35"/>'),
    copy: svg('<rect x="5.5" y="5.5" width="8" height="8" rx="1.8"/><path d="M10.5 5.5V4.3a1.8 1.8 0 0 0-1.8-1.8H4.3a1.8 1.8 0 0 0-1.8 1.8v4.4a1.8 1.8 0 0 0 1.8 1.8h1.2"/>', 14),
    trash: svg('<path d="M2.8 4.3h10.4M6.3 4.3V2.8h3.4v1.5M4.2 4.3l.6 9h6.4l.6-9M6.8 7v3.8M9.2 7v3.8"/>', 14),
    check: svg('<path d="m3.5 8.5 3 3 6-7"/>', 13),
    x: svg('<path d="m4 4 8 8m0-8-8 8"/>', 11),
    right: svg('<path d="M3 8h10M9 4l4 4-4 4"/>', 11),
    ask: svg('<path d="M3 2.5h10a1.5 1.5 0 0 1 1.5 1.5v6a1.5 1.5 0 0 1-1.5 1.5H7l-3 2.5v-2.5H3A1.5 1.5 0 0 1 1.5 10V4A1.5 1.5 0 0 1 3 2.5z"/><path d="M6.7 5.8a1.4 1.4 0 1 1 2 1.3c-.5.2-.7.5-.7 1M8 9.6v.01"/>'),
    left: '<svg class="arrow" viewBox="0 0 19 12" width="19" height="12" aria-hidden="true"><path d="M18 6H5m4-4L5 6l4 4"/></svg>',
    quote: svg('<path d="M3 3.5v9M6.5 5h7M6.5 8h7M6.5 11h4.5"/>', 26),
    cap: svg(CAP, 28),
    mac: '<svg viewBox="0 0 24 16" width="24" height="16" aria-hidden="true"><path d="M4 12.5V3.5A1.5 1.5 0 0 1 5.5 2h13A1.5 1.5 0 0 1 20 3.5v9M1 13.5h22" stroke-width="1.5"/></svg>',
    down: '<svg class="chev" viewBox="0 0 12 8" width="12" height="8" aria-hidden="true"><path d="m1.5 1.8 4.5 4.4 4.5-4.4" stroke-width="1.8"/></svg>',
    up: '<svg viewBox="0 0 20 12" width="20" height="12" aria-hidden="true"><path d="m2 10 8-8 8 8" stroke-width="2.6"/></svg>',
    lock: '<svg viewBox="0 0 16 20" width="16" height="20" aria-hidden="true"><path d="M4 9V6a4 4 0 0 1 8 0v3" stroke-width="2.2"/><rect class="f" x="1" y="8" width="14" height="11" rx="2.5"/></svg>',
  };
  const KEYS = `<span class="key" aria-label="Control Option Space">${svg('<path d="m3.5 10 4.5-5 4.5 5"/>', 12)}${svg('<path d="M2 4.5h3.8l4.4 7H14M10.5 4.5H14"/>', 12)}Space</span>`;
  const WAVE = '<span class="wave" aria-hidden="true"><i></i><i></i><i></i><i></i><i></i></span>';
  $$('[data-icon]').forEach((e) => { e.innerHTML = I[e.dataset.icon]; });
  $$('[data-keys]').forEach((e) => { e.innerHTML = KEYS; });

  const RULES = [
    ['review this', 'Review this diff for bugs and missing tests. List the most serious issues first.'],
    ['ship it', 'Looks good to me. Merge when the checks pass.'],
    ['minimize lines', 'prioritize organizational minimalism, without comments, and make the diff short with every line being important.'],
    ['confirm', 'Sounds good!'],
  ];
  const SAY = [
    'add a dark mode toggle to settings',
    'write tests for the login flow',
    'review this',
    'make the header stick on scroll',
    'find out why this test is flaky',
    'split this into smaller commits',
    'ship it',
    'can you explain this error',
  ];
  // Scripted misreads, used only with Self improvement on: phrase, follow-up, wrong word.
  const MISREADS = [
    ['fix the memory leek in the worker', 'find the source of that leek', 'leek'],
    ['add a test for the sing up form', 'clean up the sing up form', 'sing'],
    ['add a unit test for the passer', 'clean up the passer', 'passer'],
  ];
  const clean = (s) => s.trim().split(/\s+/).join(' ');
  const same = (a, b) => a.toLowerCase() === b.toLowerCase();
  const expand = (s) => (RULES.find((r) => r[0] === s) || [s, s])[1];
  const clock = (d) => d.toLocaleTimeString('en-US', { hour: 'numeric', minute: '2-digit' });
  const ago = (m) => new Date(Date.now() - m * 60000);
  let history = [
    { text: 'why is the build failing on main', at: ago(2) },
    { text: 'remove the old payment code', at: ago(6) },
    { text: 'Looks good to me. Merge when the checks pass.', at: ago(11) },
    { text: 'add a loading state to the save button', at: ago(17) },
    { text: 'explain what this function does', at: ago(25) },
    { text: 'add pagination to the orders page', at: ago(31) },
    { text: 'run the tests again', at: ago(38) },
    { text: 'rename this variable to something clearer', at: ago(44) },
  ];

  const stage = $('#stage'), desk = $('#desk'), ws = $('#ws'), win = $('#win'), side = $('#side'), toggle = $('#toggle'), conn = $('#conn');
  const plate = $('#plate'), pane = $('#pane'), thumb = $('#thumb'), live = $('#live'), box = $('#review'), pill = $('#pill');
  const phone = $('#phone'), surface = $('#surface'), pstatus = $('#pstatus'), pmenu = $('#pmenu'), caption = $('#caption'), guide = $('#guide'), finger = $('#finger');
  let section = 'history', phase = 'idle', mode = 'hold', link = 'on', shortcut = true, improve = false, confirming = false;
  let review = null, reviewT, learned = [], forgetting = false, checks = true, checked = '';
  let n = 0, words = [], shown = 0, tick, cap, fin, landT, auto = false, autoT, played = 0, tried = false, where = desk;
  let m = 0, turn = 0, script = null, followUp = null, followT, free = false, visible = true, wsVisible = false, lastSaid = '';

  Swarm.still(reduced);
  const swarm = Swarm.add($('#swarm')), pillSwarm = Swarm.add(pill.querySelector('canvas'), 'pill');
  pillSwarm.on = false;
  $$('[data-swarm]').forEach((c) => Swarm.add(c, 'phone', { t: 5.1, a: 0.38, open: 0.2, live: 1 }));

  /* ---------- Agent window ---------- */
  const chat = $('#chat'), composer = $('#composer'), field = $('#field'), mirror = $('#mirror'), send = $('#send');
  const REPLIES = [
    [['Read', 'src/settings/page.tsx'], ['Edit', 'src/settings/theme.ts'], ['Run', 'pnpm test settings']],
    [['Search', 'login flow'], ['Create', 'tests/login.spec.ts'], ['Run', 'pnpm test login']],
    [['Read', 'git diff main'], ['Search', 'src/cart'], ['Run', 'pnpm typecheck']],
  ];
  const steps = (list) => `<div class="steps">${list.map(([a, b]) => `<div><i>●</i>${a} <code>${b}</code></div>`).join('')}</div>`;
  chat.innerHTML = `<div class="me">remove the old payment code</div>
    <div class="bot">${steps([['Search', 'legacyCheckout'], ['Delete', 'src/legacy/pay.ts']])}<p>Removed 14 files. Nothing else referenced them.</p></div>
    <div class="me">why is the build failing on main</div>
    <div class="bot">${steps([['Run', 'pnpm build'], ['Read', 'src/cart/total.ts']])}<p><code>subtotal</code> can be undefined for an empty cart. I added a fallback.</p>
    <div class="diff"><div>  export function total(cart: Cart) {</div><div class="del">-   return cart.subtotal + cart.tax</div><div class="add">+   return (cart.subtotal ?? 0) + cart.tax</div><div>  }</div></div></div>`;
  let replies = 0, typed = null, glowT;
  function fitField() {
    field.style.height = 'auto';
    field.style.height = field.scrollHeight + 'px';
    send.disabled = !field.value.trim();
    mirror.innerHTML = esc(field.value) + '<i></i>';
    const c = mirror.lastChild;
    mirror.parentNode.style.setProperty('--cx', c.offsetLeft + 'px');
    mirror.parentNode.style.setProperty('--cy', c.offsetTop + 2 - field.scrollTop + 'px');
  }
  function setField(v) { field.value = v; fitField(); }
  function post(text) {
    const me = document.createElement('div'); me.className = 'me new'; me.textContent = text;
    const bot = document.createElement('div'); bot.className = 'bot new';
    bot.innerHTML = steps(REPLIES[replies++ % REPLIES.length]) + '<p>Done. All checks pass.</p>';
    chat.append(me, bot);
    while (chat.children.length > 8) chat.firstChild.remove();
  }
  function typeAtCursor(text) {
    const before = field.value && !/\s$/.test(field.value) ? field.value + ' ' : field.value;
    typed = { before, text };
    setField(before + text);
    composer.classList.remove('landed'); void composer.offsetWidth; composer.classList.add('landed');
    clearTimeout(glowT); glowT = setTimeout(() => composer.classList.remove('landed'), 900);
  }
  function retype(text) {
    if (!typed || field.value !== typed.before + typed.text) return;
    typed.text = text; setField(text ? typed.before + text : typed.before.trimEnd());
  }
  field.addEventListener('input', () => { typed = null; fitField(); });
  field.addEventListener('focus', takeOver);
  field.addEventListener('keydown', (e) => { if (e.key === 'Enter' && !e.shiftKey && !e.isComposing) { e.preventDefault(); composer.requestSubmit(); } });
  composer.addEventListener('click', (e) => { if (e.target === composer || e.target.classList.contains('tools')) field.focus(); });
  composer.addEventListener('submit', (e) => { e.preventDefault(); const v = field.value.trim(); if (v) { post(v); typed = null; setField(''); } });
  new ResizeObserver(fitField).observe(composer);
  const tickClock = () => { const d = new Date(); $('#clock').textContent = d.toLocaleDateString('en-US', { weekday: 'short' }) + ' ' + clock(d); };
  tickClock(); setInterval(tickClock, 30000);

  /* ---------- iPhone ---------- */
  const W = 360, H = 760, REST = [180, 560];
  const glow = $('#glow').getContext('2d');
  const G = { x: 180, y: 560, tx: 180, ty: 560, r: 0, c: 0, p: 0 };
  let gRaf = 0, gLast = 0;
  const FIELD = [[0, '54,38,117,1'], [0.22, '33,23,77,1'], [0.45, '10,15,43,1'], [0.68, '5,8,23,1'], [1, '0,0,0,1']];
  const GLINT = [[0, '66,112,201,1'], [0.23, '26,92,163,.89'], [0.57, '13,77,156,.35'], [1, '13,77,156,0']];
  const CORE = [[0, '107,158,255,.62'], [0.22, '107,158,255,.5'], [0.34, '110,160,255,.3'], [0.6, '100,150,255,.1'], [1, '100,150,255,0']];
  function blob(g, x, y, r, stops, alpha) {
    if (r < 1 || alpha <= 0.01) return;
    const grad = g.createRadialGradient(x, y, 0, x, y, r);
    for (const [t, c] of stops) grad.addColorStop(t, `rgba(${c})`);
    g.globalAlpha = alpha; g.fillStyle = grad; g.fillRect(0, 0, W, H);
  }
  // The same field and glint as Mobile/src/motion/light.ts.
  function paintGlow(g = glow, s = G) {
    g.setTransform(0.5, 0, 0, 0.5, 0, 0); g.clearRect(0, 0, W, H);
    const up = Math.max(0, (s.r - 0.16) / 0.84), spread = Math.min(1, up * up), o = Math.min(1, s.r / 0.112), r = Math.hypot(W, H) * 1.24 * s.r;
    blob(g, s.x, s.y, r, FIELD, o);
    blob(g, s.x * (1 - spread), s.y + 0.2 * H * spread, r * 0.53, GLINT, o * (1 - 0.44 * Math.min(s.r, 1)));
    blob(g, s.tx, s.ty, 130 * (0.6 + 0.4 * s.c), CORE, s.c);
  }
  paintGlow($('#glow2').getContext('2d'), { x: W * 0.7, y: H * 0.79, r: 1, c: 0 });
  function glowFrame(now) {
    gRaf = 0;
    const dt = Math.min(0.05, Math.max(0.001, (now - gLast) / 1000)); gLast = now;
    const on = phase === 'reading', lock = on && mode === 'lock', hold = on && !lock;
    const tr = lock ? 1 : hold ? 0.2 + 0.62 * G.p * G.p : 0, tc = hold ? 1 : 0;
    const tx = lock ? W * 0.7 : hold ? G.tx : G.r > 0.3 ? W * 0.5 : G.tx, ty = lock ? H * 0.79 : hold ? G.ty : G.r > 0.3 ? H : G.ty;
    const ease = (k, to, rate) => { G[k] = reduced ? to : G[k] + (to - G[k]) * (1 - Math.exp(-dt * rate)); };
    ease('r', tr, hold || G.r < 0.3 ? 12 : 6); ease('c', tc, 16); ease('x', tx, hold ? 14 : 6); ease('y', ty, hold ? 14 : 6);
    const busy = Math.abs(G.r - tr) > 0.002 || Math.abs(G.c - tc) > 0.01 || (on && Math.hypot(G.x - tx, G.y - ty) > 0.5);
    if (!busy) { G.r = tr; G.c = tc; if (!on) { G.x = G.tx; G.y = G.ty; } }
    paintGlow();
    if (busy) gRaf = requestAnimationFrame(glowFrame);
  }
  const wakeGlow = () => { if (!gRaf) { gLast = performance.now(); gRaf = requestAnimationFrame(glowFrame); } };
  function touchAt([x, y], jump) {
    G.tx = x; G.ty = y;
    if (jump) { G.x = x; G.y = y; }
    finger.style.setProperty('--fx', x + 'px'); finger.style.setProperty('--fy', y + 'px');
    wakeGlow();
  }
  $('.pnote').innerHTML = I.lock.replace('width="16" height="20"', 'width="12" height="15"') + 'No audio or video stored';

  function drawPhone() {
    const on = link === 'on', idle = phase === 'idle';
    phone.dataset.link = on ? 'on' : 'off';
    surface.hidden = !on;
    surface.setAttribute('aria-label', phase === 'reading' ? 'Stop reading' : phase === 'finishing' ? 'Transcribing' : 'Start hands-free reading');
    if (swarm.idle === on) { swarm.idle = !on; swarm.draw(); }
    pstatus.disabled = on ? !idle : link === 'mac';
    pstatus.classList.toggle('dim', link === 'mac');
    pstatus.innerHTML = I.mac + (on ? 'Connected' + (idle ? I.down : '') : link === 'mac' ? 'Waiting for Mac' : 'Connect');
    pstatus.setAttribute('aria-label', on ? 'Connected to Mac' : link === 'mac' ? 'Waiting for Mac' : 'Connect to Mac');
    if (!on || !idle) pmenu.hidden = true;
    const [icon, text] = phase === 'finishing' ? ['', 'Transcribing…'] : idle ? ['', 'Hold anywhere to read'] : mode === 'lock' ? [I.lock, 'Tap anywhere to stop'] : [I.up, 'Slide up to lock'];
    guide.firstChild.innerHTML = icon; guide.lastChild.textContent = text;
    if (idle || mode === 'lock' || phase === 'finishing') { guide.classList.remove('up'); guide.style.setProperty('--p', 0); }
    finger.classList.toggle('on', phase === 'reading' && mode === 'hold' && free);
    wakeGlow();
  }
  pstatus.onclick = () => { takeOver(); if (link === 'on') pmenu.hidden = !pmenu.hidden; else setLink('on'); };
  pmenu.onclick = () => setLink('phone');
  document.addEventListener('pointerdown', (e) => {
    if (!pmenu.hidden && !e.target.closest('.phead')) pmenu.hidden = true;
    if (!menu.hidden && !e.target.closest('#menu, #status-item')) closeMenu();
  });

  function setLink(l) {
    stop(); clearTimeout(followT); closeReview();
    link = l; lastSaid = ''; caption.textContent = '';
    setPhase('idle'); render();
  }

  /* ---------- Menu bar ---------- */
  const item = $('#status-item'), menu = $('#menu');
  function closeMenu() { menu.hidden = true; item.setAttribute('aria-expanded', 'false'); }
  item.onclick = (e) => {
    if (!menu.hidden) return closeMenu();
    takeOver();
    const status = link === 'mac' ? 'Connect your iPhone' : link === 'phone' ? 'Open LipSync on your iPhone' : phase === 'reading' ? 'Reading' : phase === 'finishing' ? 'Transcribing' : review ? 'Check the last phrase' : 'Ready';
    const b = (k, t, ok = true) => `<button role="menuitem" data-m="${k}" ${ok ? '' : 'disabled'}>${t}</button>`;
    menu.innerHTML = b('', status, false) + '<hr>' + (phase === 'idle' ? b('start', 'Start Reading', link === 'on') : b('stop', 'Stop Reading', phase === 'reading' && mode === 'lock'))
      + (phase === 'reading' ? b('discard', 'Discard Reading') : '') + '<hr>' + b('open', 'Open LipSync');
    menu.hidden = false; item.setAttribute('aria-expanded', 'true');
    if (e.detail === 0) menu.querySelector('button:not(:disabled)').focus();
  };
  menu.onclick = (e) => {
    const k = e.target.dataset.m; if (!k) return;
    closeMenu();
    if (k === 'start') begin('lock', true);
    if (k === 'stop') finish();
    if (k === 'discard') cancel();
    if (k === 'open') { if (stacked.matches) $('#workspace').scrollIntoView({ block: 'center' }); else { win.hidden = false; drawThumb(); } }
  };
  menu.onkeydown = (e) => {
    if (e.key === 'Escape') { closeMenu(); item.focus(); }
    if (e.key === 'ArrowDown' || e.key === 'ArrowUp') {
      e.preventDefault();
      const all = [...menu.querySelectorAll('button:not(:disabled)')], i = all.indexOf(document.activeElement);
      all[(i + (e.key === 'ArrowDown' ? 1 : all.length - 1)) % all.length].focus();
    }
  };
  pill.onclick = () => {
    if (phase === 'reading') { if (mode === 'lock' || free) { takeOver(); finish(); } }
    else if (review) begin('lock', true, where);
  };

  /* ---------- Mac window ---------- */
  side.innerHTML = ['history', 'shortcuts', 'learning', 'settings'].map((k) => `<button data-go="${k}">${I[k]}${k[0].toUpperCase() + k.slice(1)}</button>`).join('');
  function setSidebar(open) {
    win.dataset.sidebar = open ? 'open' : 'closed';
    side.inert = !open;
    toggle.setAttribute('aria-expanded', open);
    toggle.setAttribute('aria-label', open ? 'Hide Sidebar' : 'Show Sidebar');
  }
  const narrow = matchMedia('(max-width: 560px), (min-width: 700px) and (max-width: 860px)');
  const stacked = matchMedia('(max-width: 699px)');
  const shut = $('#shut');
  function dock() {
    win.hidden = false; shut.tabIndex = stacked.matches ? -1 : 0;
    if (stacked.matches) ws.prepend(win); else desk.insertBefore(win, pill);
    if (where === ws && !stacked.matches) { where = desk; desk.append(pill, box); }
  }
  dock(); stacked.addEventListener('change', dock);
  shut.onclick = (e) => { takeOver(); win.hidden = true; if (e.detail === 0) item.focus(); };
  setSidebar(!narrow.matches);
  narrow.addEventListener('change', () => setSidebar(!narrow.matches));
  toggle.onclick = () => setSidebar(win.dataset.sidebar !== 'open');
  function go(k) {
    takeOver();
    section = k; confirming = forgetting = false; drawPlate(); render(); pane.scrollTop = 0;
    if (narrow.matches) setSidebar(false);
  }
  side.onclick = (e) => { const b = e.target.closest('[data-go]'); if (b) go(b.dataset.go); };

  function setPhase(p) {
    phase = p; stage.dataset.phase = ws.dataset.phase = p;
    Swarm.speak(p === 'reading');
    drawPill(); drawPlate(); drawPhone();
  }
  function drawPill() {
    const md = phase !== 'idle' ? 'reading' : !box.hidden ? 'learning' : 'hidden';
    pill.dataset.mode = md;
    pillSwarm.on = md === 'reading';
    if (pillSwarm.on) pillSwarm.draw();
    const usable = (phase === 'reading' && mode === 'lock') || (md === 'learning' && !!review);
    pill.tabIndex = usable ? 0 : -1;
    pill.setAttribute('aria-hidden', !usable);
    pill.setAttribute('aria-label', md === 'learning' ? 'Start Reading' : usable ? 'Stop Reading' : 'LipSync');
    pill.style.cursor = usable || (free && phase === 'reading') ? 'pointer' : 'default';
  }

  function drawPlate(returning) {
    plate.classList.remove('back');
    plate.hidden = section === 'settings' && link === 'on';
    const hint = stacked.matches ? `<span class="try">${tried ? '' : touch ? 'Tap to try' : 'Click to try'}</span>` : '';
    if (link !== 'on') { plate.innerHTML = `<b>Connect your iPhone</b>${I.left}`; plate.setAttribute('aria-label', 'Connect your iPhone'); }
    else if (phase === 'idle') {
      plate.innerHTML = review ? `${I.ask}<span>Check the last phrase beside the pill.</span>`
        : (shortcut ? `<span>Hold</span>${KEYS}` : '<span>Hold the iPhone screen to read.</span>') + hint;
      plate.setAttribute('aria-label', review ? 'Check the last phrase beside the pill.' : 'Try a phrase');
      if (returning) { void plate.offsetWidth; plate.classList.add('back'); }
    } else {
      plate.innerHTML = `<span class="draft">${esc(words.slice(0, shown).join(' '))}</span>` + (phase === 'reading' ? WAVE : '<span class="spin"></span>');
      plate.setAttribute('aria-label', phase === 'reading' ? 'Stop reading' : 'Transcribing');
    }
  }

  function drawThumb() {
    const h = pane.clientHeight, all = pane.scrollHeight;
    thumb.hidden = all - h < 2;
    pane.classList.toggle('end', all - h - pane.scrollTop < 2);
    if (thumb.hidden) return;
    const size = Math.max(28, (h * h) / all);
    thumb.style.height = size + 'px';
    thumb.style.transform = `translateY(${(pane.scrollTop / (all - h)) * (h - size)}px)`;
  }
  let thumbT;
  pane.addEventListener('scroll', () => {
    drawThumb(); thumb.classList.add('on');
    clearTimeout(thumbT); thumbT = setTimeout(() => thumb.classList.remove('on'), 900);
  }, { passive: true });
  new ResizeObserver(drawThumb).observe(pane);

  const sw = (id, on, label) => `<button class="switch" id="${id}" role="switch" aria-checked="${on}" aria-label="${label}"></button>`;
  function render(arrived) {
    side.querySelectorAll('button').forEach((b) => b.setAttribute('aria-current', b.dataset.go === section));
    conn.hidden = link !== 'on';
    clearTimeout(landT); pane.classList.remove('landing');
    if (section === 'history') {
      pane.innerHTML = history.length ? history.map((h, i) => `<div class="row${arrived ? (i ? ' shift' : ' in') : ''}"><span>${esc(h.text)}</span><span class="end"><time>${clock(h.at)}</time><span class="acts"><button class="act" data-copy="${i}" aria-label="Copy phrase" title="Copy phrase">${I.copy}</button><button class="act del" data-del="${i}" aria-label="Remove phrase" title="Remove phrase">${I.trash}</button></span></span></div>`).join('')
        : `<div class="empty">${I.quote}<b>No phrases yet</b>Your last 50 phrases stay on this Mac.</div>`;
      if (arrived) {
        pane.style.setProperty('--d', pane.firstChild.offsetHeight + 2 + 'px');
        pane.classList.add('landing'); pane.scrollTop = 0;
        landT = setTimeout(() => {
          pane.classList.remove('landing');
          pane.querySelectorAll('.in, .shift').forEach((r) => r.classList.remove('in', 'shift'));
        }, 650);
      }
    } else if (section === 'shortcuts') {
      pane.innerHTML = `<div class="rules"><header>Insert a quick replacement.</header>${RULES.map(([a, b]) => `<div class="rule"><b>${esc(a)}</b>${I.right}<span>${esc(b)}</span></div>`).join('')}</div>`;
    } else if (section === 'learning') {
      const tryIt = improve && link === 'on' ? '<button class="link" id="try">Try it</button>' : '';
      const hint = !improve && learned.length ? 'Off. LipSync keeps these examples but won’t use them until you turn this on.' : 'LipSync remembers how you mouth these words and favors them only when it sees similar movement again.';
      pane.innerHTML = `<div class="learnset"><div class="pref"><b>Self improvement</b>${sw('improve', improve, 'Self improvement')}</div><p class="hint">${hint}</p><hr>${learned.length ? `<div class="pref"><span>${learned.length} example${learned.length > 1 ? 's' : ''}${tryIt}</span><button class="clear" id="forget">${forgetting ? 'Confirm' : 'Forget All'}</button></div>` : ''}</div>`
        + (learned.length ? learned.map(lesson).join('')
          : `<div class="empty">${I.cap}<b>Nothing learned yet</b><span>${improve ? 'When LipSync is unsure, fix the phrase beside the pill. The words it learns appear here and stay on this Mac.' : 'Turn on Self improvement to teach LipSync how you mouth words. Examples stay on this Mac.'}</span>${tryIt}</div>`);
    } else {
      const st = checked === 'busy' ? 'Checking for updates…' : checked ? `${I.check}${esc(R.name)} is up to date.` : checks ? 'Checks for updates automatically.' : 'Automatic checks are off.';
      pane.innerHTML = `<div class="prefs">
        <div class="pref"><b>Keyboard shortcut</b>${shortcut ? KEYS : ''}${sw('kbd', shortcut, 'Keyboard shortcut')}</div>
        <p class="hint">${shortcut ? 'Hold to read in any app. Release to finish.' : 'Hold the iPhone screen or use the menu bar icon to read.'}</p><hr>
        <div class="pref"><b class="tight">Type at cursor</b><span class="ok">${I.check}Allowed</span></div><hr>
        <div class="pref"><b>History</b><button class="clear" ${history.length ? '' : 'disabled'}>${confirming ? 'Confirm clear' : 'Clear History'}</button></div><hr>
        <div class="pref"><b>Updates</b><button class="plain" id="upd" ${checked === 'busy' ? 'disabled' : ''}>Check for Updates</button></div>
        <p class="hint">${esc(R.name)} ${esc(R.version)}${R.build ? ` (${esc(R.build)})` : ''}</p><p class="hint ok">${st}</p>
        <div class="pref later"><span style="margin-right:auto">Check automatically</span>${sw('checks', checks, 'Check for updates automatically')}</div></div>`;
    }
    drawThumb();
  }

  pane.onclick = async (e) => {
    const b = e.target.closest('button');
    if (!b) {
      const row = e.target.closest('.row');
      pane.querySelectorAll('.row.open').forEach((r) => r !== row && r.classList.remove('open'));
      if (row) row.classList.toggle('open');
      return;
    }
    if (b.dataset.copy) {
      const h = history[b.dataset.copy], row = b.closest('.row');
      try { await navigator.clipboard.writeText(h.text); } catch { return; }
      b.innerHTML = I.check; row.classList.add('copied');
      setTimeout(() => { b.innerHTML = I.copy; row.classList.remove('copied'); }, 1000);
    } else if (b.dataset.del) { const [gone] = history.splice(b.dataset.del, 1); if (review && review.entry === gone) closeReview(); render(); }
    else if (b.dataset.forget) { learned.splice(b.dataset.forget, 1); forgetting = false; render(); }
    else if (b.id === 'forget') { if (forgetting) learned = []; forgetting = !forgetting; render(); }
    else if (b.id === 'try') { if (phase === 'idle') { followUp = null; turn = 0; begin('hold', true, home()); } }
    else if (b.id === 'upd') { checked = 'busy'; render(); setTimeout(() => { checked = 'done'; if (section === 'settings') render(); }, 800); }
    else if (b.classList.contains('switch')) {
      if (b.id === 'improve') { improve = !improve; turn = 0; followUp = null; clearTimeout(followT); forgetting = false; if (!improve) closeReview(); }
      else if (b.id === 'checks') { checks = !checks; if (checked !== 'busy') checked = ''; }
      else { shortcut = !shortcut; drawPlate(); }
      render(); $('#' + b.id).focus({ preventScroll: true });
    }
    else if (b.classList.contains('clear')) { if (confirming) { history = []; closeReview(); } confirming = !confirming; render(); }
  };

  conn.onclick = (e) => {
    takeOver();
    if (touch && e.detail && !conn.classList.contains('armed')) { conn.classList.add('armed'); setTimeout(() => conn.classList.remove('armed'), 3000); return; }
    conn.classList.remove('armed');
    setLink('mac');
  };

  const stop = () => { clearTimeout(tick); clearTimeout(cap); clearTimeout(fin); };

  /* ---------- Correction prompt ---------- */
  function lesson(l, i) {
    const [from, to, sentence] = l;
    const title = to || `Extra “${from}”`, origin = !to ? 'You removed it' : from ? `Misread as “${from}”` : 'Missed earlier';
    const at = to ? (' ' + sentence + ' ').toLowerCase().indexOf(' ' + to.toLowerCase() + ' ') : -1;
    const ctx = at < 0 ? esc(sentence) : `${esc(sentence.slice(0, at))}<b>${esc(sentence.slice(at, at + to.length))}</b>${esc(sentence.slice(at + to.length))}`;
    return `<div class="lesson"><div><b>${esc(title)}</b><small>${esc(origin)}</small><p>${ctx}</p></div><button class="act del" data-forget="${i}" aria-label="Forget example" title="Forget this example">${I.trash}</button></div>`;
  }
  function recall(s) {
    return learned.reduce((t, [from, to]) => {
      if (!from || !to) return t;
      const w = t.split(' '), f = from.split(' '), out = [];
      for (let i = 0; i < w.length; i++) {
        if (f.every((x, j) => i + j < w.length && same(x, w[i + j]))) { out.push(to); i += f.length - 1; } else out.push(w[i]);
      }
      return out.join(' ');
    }, s);
  }
  // Split an edit into the separate short spans that changed, as the app does.
  function diff(from, to) {
    const x = from.split(' '), y = to.split(' ');
    const L = Array.from({ length: x.length + 1 }, () => new Array(y.length + 1).fill(0));
    for (let i = x.length - 1; i >= 0; i--) for (let j = y.length - 1; j >= 0; j--) L[i][j] = same(x[i], y[j]) ? L[i + 1][j + 1] + 1 : Math.max(L[i + 1][j], L[i][j + 1]);
    const out = []; let a = [], b = [], i = 0, j = 0;
    const flush = () => { if (a.length || b.length) out.push([a.join(' '), b.join(' ')]); a = []; b = []; };
    while (i < x.length || j < y.length) {
      if (i < x.length && j < y.length && same(x[i], y[j])) { flush(); i++; j++; }
      else if (j < y.length && (i === x.length || L[i][j + 1] >= L[i + 1][j])) b.push(y[j++]);
      else a.push(x[i++]);
    }
    flush();
    return out;
  }

  // Draws the prompt into `el`. Calls done(kind, corrected) once answered.
  function prompt(el, said, wrong, o) {
    const kbd = (k) => `<kbd>${k}</kbd>`;
    function draw(editing, pick, focus) {
      el.innerHTML = `<header><i></i>${editing ? 'What did you say?' : 'Is this right?'}${editing ? '' : (o.ms ? `<svg class="count" viewBox="0 0 14 14" style="--t:${o.ms}ms" aria-hidden="true"><circle cx="7" cy="7" r="6"/></svg>` : '') + (o.close ? `<button class="act" data-r="close" aria-label="Dismiss" title="Keep the phrase and close">${I.x}</button>` : '')}</header>
        ${editing ? `<textarea rows="1" maxlength="200" autocapitalize="off" aria-label="Corrected phrase">${esc(said)}</textarea>`
          : `<div class="said" title="Click a word to fix it">${said.split(' ').map((w, i) => `<span data-w="${i}"${o.mark && w === wrong ? ' class="wrong"' : ''}>${esc(w)}</span>`).join(' ')}</div>`}
        <div class="rbar">${editing ? '<span>Fix any misread words</span><button class="q" data-r="cancel">Cancel</button><button class="p" data-r="save">Looks right</button>'
          : `<button class="q" data-r="discard">Discard${kbd('⌃⌥⌫')}</button><span></span><button data-r="edit">Edit${kbd('⌃⌥E')}</button><button class="p" data-r="yes">${I.check}Yes${kbd('⌃⌥↩')}</button>`}</div>`;
      if (!editing) {
        el.querySelector('.said').onclick = (e) => draw(true, e.target.dataset.w === undefined ? undefined : +e.target.dataset.w);
        if (focus) el.querySelector('[data-r="edit"]').focus({ preventScroll: true });
        return;
      }
      if (o.edit) o.edit();
      const input = el.querySelector('textarea');
      const fit = () => { input.style.height = 'auto'; input.style.height = input.scrollHeight + 'px'; };
      fit(); input.focus({ preventScroll: true });
      const parts = said.split(' ');
      if (pick === undefined) { const w = parts.indexOf(wrong); if (w >= 0) pick = w; }
      if (pick === undefined) input.setSelectionRange(said.length, said.length);
      else { const at = parts.slice(0, pick).reduce((sum, w) => sum + w.length + 1, 0); input.setSelectionRange(at, at + parts[pick].length); }
      input.oninput = () => {
        fit();
        const v = clean(input.value), changed = !same(v, said);
        el.querySelector('.rbar span').textContent = !v ? 'Type what you said' : changed ? 'LipSync will learn from this' : 'Fix any misread words';
        const save = el.querySelector('.p'); save.disabled = !v; save.textContent = changed ? 'Save' : 'Looks right';
      };
      input.onkeydown = (e) => {
        if (e.key === 'Enter' && !e.isComposing) { e.preventDefault(); if (clean(input.value)) answer('save'); }
        if (e.key === 'Escape') { e.preventDefault(); e.stopPropagation(); answer('cancel'); }
      };
    }
    function answer(k) {
      const keyed = el.contains(document.activeElement);
      if (k === 'close') return o.close && o.close();
      if (k === 'edit') return draw(true);
      if (k === 'cancel') { draw(false, undefined, keyed); return o.back && o.back(); }
      let v = said;
      if (k === 'save') { v = clean(el.querySelector('textarea').value); if (same(v, said)) k = 'yes'; }
      const msg = k === 'discard' ? 'Discarded' : k === 'save' ? 'Correction saved' : 'Got it';
      el.onclick = el.onkeydown = null;
      el.innerHTML = `<div class="res${k === 'discard' ? ' gone' : ''}">${k === 'discard' ? I.trash : I.check}${msg}</div>`;
      if (keyed) el.focus({ preventScroll: true });
      live.textContent = msg;
      o.done(k, v);
    }
    el.onclick = (e) => { const b = e.target.closest('[data-r]'); if (b) answer(b.dataset.r); };
    el.onkeydown = (e) => {
      if (e.key === 'Escape' && o.close) { e.stopPropagation(); answer('close'); }
      if (e.ctrlKey && e.altKey && !el.querySelector('textarea')) {
        const k = { Enter: 'yes', KeyE: 'edit', Backspace: 'discard' }[e.code];
        if (k) { e.preventDefault(); answer(k); }
      }
    };
    draw(false);
  }

  function closeReview() {
    if (box.hidden) return;
    const keyed = box.contains(document.activeElement);
    clearTimeout(reviewT); review = null; box.hidden = true; box.innerHTML = '';
    drawPill(); drawPlate();
    if (keyed) (where === ws ? plate : surface).focus({ preventScroll: true });
  }
  function expire(ms) {
    clearTimeout(reviewT);
    reviewT = setTimeout(() => (box.matches(':hover') || box.contains(document.activeElement) ? expire(3000) : closeReview()), ms);
  }
  function ask(said, entry, from) {
    const ms = Math.min(15, 7 + said.split(' ').length * 0.35) * 1000;
    review = { said, entry }; box.hidden = false;
    prompt(box, said, from[2], {
      ms, close: closeReview, edit: () => clearTimeout(reviewT), back: () => expire(ms),
      done(k, v) {
        if (k === 'discard') { history = history.filter((h) => h !== entry); retype(''); }
        if (k === 'save') {
          const d = diff(said, v).map(([a, b]) => [a, b, v]);
          learned = [...d, ...learned.filter((l) => !d.some((c) => same(c[0], l[0]) && (c[0] || same(c[1], l[1]))))];
          entry.text = expand(v); retype(entry.text);
          followUp = recall(from[1]) !== from[1] ? from[1] : null;
        }
        clearTimeout(reviewT); review = null; render(); drawPlate(); drawPill();
        reviewT = setTimeout(closeReview, 1000);
        // Show right away that the correction stuck.
        if (k === 'save' && followUp) followT = setTimeout(() => { if (improve && followUp) start('hold', true, where); }, 1900);
      },
    });
    expire(ms); drawPill(); drawPlate();
  }

  /* ---------- Reading ---------- */
  // Words arrive in small, uneven bursts, like the real draft.
  const BURSTS = [[1, 280], [2, 440], [1, 240], [3, 520], [2, 360]];
  let burst = 0;
  function step() {
    if (shown < words.length) {
      const [count, gap] = BURSTS[burst++ % BURSTS.length];
      const next = (shown ? ' ' : '') + words.slice(shown, shown + count).join(' ');
      shown = Math.min(words.length, shown + count);
      for (const d of [plate.querySelector('.draft'), caption]) {
        const w = document.createElement('span'); w.textContent = next; d.append(w);
      }
      tick = setTimeout(step, gap);
    } else if (free) { cap = setTimeout(finish, 450); }
  }
  function nextPhrase() {
    script = null;
    if (improve) {
      if (followUp) { const f = followUp; followUp = null; turn = 0; return f; }
      if (turn++ % 2 === 0) {
        for (let i = 0; i < MISREADS.length; i++) {
          const c = MISREADS[m++ % MISREADS.length];
          if (recall(c[0]) === c[0]) { script = c; return c[0]; }
        }
      }
    }
    return SAY[n++ % SAY.length];
  }
  function start(how, isFree, at = desk, point = REST) {
    if (phase !== 'idle' || link !== 'on') return false;
    stop(); clearTimeout(followT); closeReview(); closeMenu();
    // Send off the phrase the demo typed earlier, unless the visitor edited it.
    if (typed && typed.text && field.value === typed.before + typed.text && !typed.before) { post(typed.text); typed = null; setField(''); }
    if (where !== at) { where = at; at.append(pill, box); }
    words = nextPhrase().split(' '); shown = 0; burst = 0; free = isFree; mode = how; G.p = 0;
    caption.textContent = '';
    touchAt(point, G.r < 0.02);
    if (how === 'hold' && !isFree && point[1] > H - 190) guide.classList.add('up');
    setPhase('reading');
    tick = setTimeout(step, 260); cap = setTimeout(finish, 12000);
    return true;
  }
  function lock() { if (phase !== 'reading') return; mode = 'lock'; G.p = 0; drawPill(); drawPhone(); }
  // A real hold ends on release. A quick tap plays the whole phrase.
  function release() {
    if (phase !== 'reading' || free || mode !== 'hold') return;
    if (shown >= Math.min(3, words.length)) return finish();
    free = true; touchAt(REST); drawPill(); drawPhone();
  }
  function finish() {
    if (phase !== 'reading') return;
    stop(); press = null;
    shown = words.length; caption.textContent = words.join(' ');
    setPhase('finishing');
    fin = setTimeout(() => {
      const raw = words.join(' '), said = improve ? recall(raw) : raw, text = expand(said);
      const entry = { text, at: new Date() };
      history = [entry, ...history].slice(0, 50);
      lastSaid = raw; free = false;
      typeAtCursor(text);
      setPhase('idle');
      if (improve && script) ask(said, entry, script); else drawPlate(true);
      if (section !== 'shortcuts' && section !== 'learning') render(section === 'history');
      if (!auto) live.textContent = text;
      if (auto) { played++; rest(); }
    }, reduced ? 150 : 700);
  }
  function cancel() {
    if (phase !== 'reading') return;
    stop(); press = null; free = false; caption.textContent = lastSaid; setPhase('idle');
  }

  // Two phrases on arrival, then one at a time after a long quiet spell.
  function rest() {
    clearTimeout(autoT);
    if (auto && played < SAY.length) autoT = setTimeout(autoplay, played < 2 ? 3200 : 20000);
  }
  function autoplay() { if (!auto) return; if (visible && !document.hidden && !dlg.open) start('hold', true); else autoT = setTimeout(autoplay, 1500); }
  function takeOver() {
    if (!auto) return;
    auto = false; clearTimeout(autoT);
  }
  const home = () => (stacked.matches ? ws : desk);
  function begin(how, isFree, at, point) { takeOver(); tried = true; return start(how, isFree, at, point); }

  /* Hold anywhere, slide up to lock, tap to stop. */
  let press = null, dwell = 0, pending = null;
  const pointOf = (e) => {
    const b = surface.getBoundingClientRect();
    return [((e.clientX - b.left) / b.width) * W, ((e.clientY - b.top) / b.height) * H];
  };
  function down(e, pt) {
    pending = null;
    if (phase === 'reading') { takeOver(); if (mode === 'lock' || free) finish(); return; }
    if (begin('hold', false, desk, pt)) {
      press = { o: pt, id: e.pointerId };
      try { surface.setPointerCapture(e.pointerId); } catch {}
    }
  }
  surface.addEventListener('pointerdown', (e) => {
    if (e.button !== 0 || !e.isPrimary) return;
    const pt = pointOf(e);
    // On touch screens, wait a moment so a scroll that starts here isn't taken as a hold.
    if (e.pointerType === 'touch') { pending = { e, pt }; clearTimeout(dwell); dwell = setTimeout(() => pending && down(e, pt), 140); }
    else down(e, pt);
  });
  surface.addEventListener('pointermove', (e) => {
    if (!press || e.pointerId !== press.id) return;
    const pt = pointOf(e), [ox, oy] = press.o;
    const up = oy - pt[1], travel = up - Math.max(0, Math.abs(pt[0] - ox) - 0.7 * up);
    const dist = Math.min(92, Math.max(30, (oy - 56) * 0.65));
    touchAt(pt);
    if (travel >= dist) { press = null; lock(); return; }
    G.p = Math.max(0, travel / dist); guide.style.setProperty('--p', G.p.toFixed(2));
  });
  // Once a hold has begun on a touch screen, keep the page from scrolling.
  surface.addEventListener('touchmove', (e) => { if (press && e.cancelable) e.preventDefault(); }, { passive: false });
  surface.addEventListener('pointerup', (e) => {
    if (pending) { clearTimeout(dwell); const { pt } = pending; down(e, pt); }
    if (press) { press = null; release(); }
  });
  surface.addEventListener('pointercancel', () => {
    clearTimeout(dwell); pending = null;
    if (press) { press = null; if (shown) release(); else cancel(); }
  });
  surface.addEventListener('contextmenu', (e) => e.preventDefault());
  surface.addEventListener('click', (e) => {
    if (e.detail !== 0) return;
    if (phase === 'reading') { takeOver(); finish(); } else begin('lock', false);
  });

  plate.onclick = () => {
    if (link !== 'on') return setLink('on');
    if (phase === 'reading') { takeOver(); return finish(); }
    if (review) return box.querySelector('.p').focus({ preventScroll: true });
    begin('hold', true, home());
  };
  win.addEventListener('pointerdown', (e) => {
    if (narrow.matches && win.dataset.sidebar === 'open' && e.target.closest('.detail')) { e.stopPropagation(); setSidebar(false); }
  }, true);

  let held = false;
  addEventListener('keydown', (e) => {
    if (dlg.open) return;
    if (shortcut && e.code === 'Space' && e.ctrlKey && e.altKey) { e.preventDefault(); if (!e.repeat && phase === 'idle') held = begin('hold', false, !visible && wsVisible ? ws : desk); }
    else if (e.key === 'Escape' && phase === 'reading') { takeOver(); held = false; cancel(); }
  });
  addEventListener('keyup', (e) => { if (held && /^(Space|Control|Alt)/.test(e.code)) { held = false; release(); } });
  addEventListener('blur', () => { if (held) { held = false; release(); } });

  /* ---------- Feature tiles ---------- */
  const chips = $('#chips'), out = $('#out');
  const pick = (i) => {
    [...chips.children].forEach((c, j) => c.setAttribute('aria-pressed', i === j));
    out.innerHTML = `<span>${esc(RULES[i][1])}</span>`;
  };
  chips.innerHTML = RULES.slice(0, 3).map(([a]) => `<button>${esc(a)}</button>`).join('');
  chips.onclick = (e) => { const i = [...chips.children].indexOf(e.target); if (i >= 0) pick(i); };
  pick(0);

  let sampleN = 0;
  const sample = () => {
    const [said, , wrong] = MISREADS[sampleN++ % MISREADS.length];
    prompt($('#sample'), said, wrong, { mark: true, done: () => setTimeout(sample, 1600) });
  };
  sample();

  const pairing = $('#pairing');
  const CODES = ['482 915', '575 734', '621 584', '309 467'];
  let codeN = 0;
  const setCode = () => { const c = CODES[codeN++ % CODES.length]; $$('[data-code]').forEach((e) => { e.textContent = c; }); };
  setCode();
  let pairT;
  pairing.onclick = (e) => {
    const b = e.target.closest('[data-pair]'); if (!b) return;
    const allow = b.dataset.pair === 'allow';
    pairing.dataset.step = allow ? 'done' : 'code';
    pairing.querySelector('.ask').inert = pairing.querySelector('.setup .when-code').inert = allow;
    live.textContent = allow ? 'iPhone connected' : 'Check the code';
    if (!allow) return setCode();
    clearTimeout(pairT);
    pairT = setTimeout(() => { setCode(); pairing.dataset.step = 'code'; pairing.querySelectorAll('[inert]').forEach((x) => { x.inert = false; }); }, 5000);
  };

  /* ---------- Sizing and light ---------- */
  const hero = $('.hero'), mac = $('#mac');
  function fitPhone() {
    let h;
    if (stacked.matches) h = Math.min(440, Math.max(360, innerHeight - 470), innerWidth * 1.15);
    else h = Math.min(mac.offsetHeight * 0.94, (stage.clientWidth * 0.3) / 376 * 776);
    phone.style.setProperty('--z', (h / 776).toFixed(4));
  }
  fitPhone();
  new ResizeObserver(fitPhone).observe(stage);
  new ResizeObserver(fitPhone).observe(mac);
  addEventListener('resize', fitPhone);

  new IntersectionObserver(([e]) => { wsVisible = e.isIntersecting; }).observe(ws);
  const canvas = $('#light');
  setPhase('idle'); render(); fitField();
  if (!params.has('still') && !reduced) { auto = true; autoT = setTimeout(autoplay, 1000); }
  const gl = window.createLight(canvas);
  if (!gl) { canvas.classList.add('no-gl'); new IntersectionObserver(([e]) => { visible = e.isIntersecting; }).observe(stage); return; }

  const s = { uTime: 8, uLive: 0, uIntro: reduced || params.has('still') ? 1 : 0, win: [0, 0, 1, 1], copy: [0, 0, 1, 1] };
  let last = performance.now(), raf = 0, slow = 0, lit = true;
  function size() {
    const c = canvas.getBoundingClientRect(), w = c.width, h = c.height;
    gl.resize(w, h);
    const a = mac.getBoundingClientRect(), b = phone.getBoundingClientRect();
    const l = Math.min(a.left, b.left) - c.left, r = Math.max(a.right, b.right) - c.left, t = Math.min(a.top, b.top) - c.top, bt = Math.max(a.bottom, b.bottom) - c.top;
    s.win = [(l + r) / 2, t, (r - l) / 2, bt - t];
    const wide = innerWidth >= 1180, top = $('.brand').getBoundingClientRect(), end = (wide ? $('.facts') : $('#meta')).getBoundingClientRect();
    s.copy = [end.right - c.left, top.top - c.top, end.bottom - c.top, wide ? 1 : 0];
    gl.draw(s);
  }
  function frame(now) {
    raf = 0;
    const gap = Math.max(0, (now - last) / 1000);
    const target = phase === 'reading' ? 1 : phase === 'finishing' ? 0.5 : 0;
    const moving = Math.abs(target - s.uLive) > 0.01 || s.uIntro < 1;
    // The slow drift needs few frames.
    if (!moving && gap < (s.uLive > 0.5 ? 0.03 : 0.08)) { raf = requestAnimationFrame(frame); return; }
    last = now;
    const dt = Math.min(0.2, gap);
    // Trade resolution for frame rate on slow GPUs.
    if (moving) {
      slow = gap > 0.06 ? slow + 1 : Math.max(0, slow - 1);
      if (slow > 8 && gl.degrade()) { slow = 0; size(); }
    }
    // Ease in over about 0.8s and out over about 1.5s.
    s.uLive += (target - s.uLive) * (1 - Math.exp(-dt * (target > s.uLive ? 3.5 : 2)));
    if (!reduced) {
      // One unit of uTime moves a fold edge at most 10px.
      s.uTime += dt * (0.15 + s.uLive * 0.65);
      s.uIntro = Math.min(1, s.uIntro + dt * 1.4);
    }
    gl.draw(s);
    if (lit && (!reduced || Math.abs(s.uLive - target) > 0.01)) raf = requestAnimationFrame(frame);
  }
  const wake = () => { if (!raf) { last = performance.now(); raf = requestAnimationFrame(frame); } };
  new ResizeObserver(size).observe(hero);
  new ResizeObserver(size).observe(phone);
  new IntersectionObserver(([e]) => { lit = e.isIntersecting; if (lit) wake(); }).observe(hero);
  new IntersectionObserver(([e]) => { visible = e.intersectionRatio > 0.4; }, { threshold: [0, 0.4, 0.6] }).observe(stage);
  new MutationObserver(wake).observe(stage, { attributes: true });
  size(); wake();
})();
