(function () {
  const R = window.RELEASE, D = R.download, Q = R.requirements;
  const $ = (s) => document.querySelector(s);
  const esc = (s) => String(s).replace(/[&<>"']/g, (c) => `&#${c.charCodeAt(0)};`);
  const reduced = matchMedia('(prefers-reduced-motion: reduce)').matches;
  const params = new URLSearchParams(location.search);
  const day = (d) => new Date(d + 'T12:00:00Z').toLocaleDateString('en-US', { month: 'short', day: 'numeric', year: 'numeric', timeZone: 'UTC' });

  /* ---------- Release info ---------- */
  if (R.highlight) $('#news span').textContent = R.highlight; else $('#news').hidden = true;
  $('#meta').innerHTML = [`Version ${R.version}`, D.size, Q.mac].filter(Boolean).map((x) => `<span>${esc(x)}</span>`).join('&nbsp;· ');
  $('#log').innerHTML = R.changelog.map((e) => `<li class="entry"><header><h3>Version ${esc(e.version)}</h3><time datetime="${esc(e.date)}">${day(e.date)}</time></header><ul>${e.notes.map((n) => `<li>${esc(n)}</li>`).join('')}</ul></li>`).join('');
  $('#req').innerHTML = [['Mac', Q.mac], ...Q.list].map(([k, v]) => `<div><dt>${esc(k)}</dt><dd>${esc(v)}</dd></div>`).join('');
  $('#footer').textContent = `${R.name} ${R.version}`;

  const dl = $('#download'), dlg = $('#soon');
  if (D.url) { dl.href = D.url; dl.setAttribute('download', ''); } else {
    dl.setAttribute('role', 'button'); dl.setAttribute('aria-haspopup', 'dialog');
    dl.addEventListener('click', (e) => { e.preventDefault(); dlg.showModal(); });
    dl.addEventListener('keydown', (e) => { if (e.key === ' ') { e.preventDefault(); dlg.showModal(); } });
  }
  if (D.notify) { $('#notify').href = D.notify; $('#notify').hidden = false; }
  $('#close').onclick = () => dlg.close();
  dlg.addEventListener('click', (e) => {
    const b = dlg.getBoundingClientRect();
    if (e.target === dlg && (e.clientX < b.left || e.clientX > b.right || e.clientY < b.top || e.clientY > b.bottom)) dlg.close();
  });

  /* ---------- Demo ---------- */
  const svg = (d, s = 16) => `<svg viewBox="0 0 16 16" width="${s}" height="${s}" aria-hidden="true">${d}</svg>`;
  const I = {
    history: svg('<circle cx="8" cy="8" r="6.3"/><path d="M8 4.5V8H5.3"/>'),
    shortcuts: svg('<path d="M6 6h4v4H6zM6 6V4.3A1.7 1.7 0 1 0 4.3 6H6zm4 0h1.7A1.7 1.7 0 1 0 10 4.3V6zm0 4v1.7a1.7 1.7 0 1 0 1.7-1.7H10zM6 10H4.3A1.7 1.7 0 1 0 6 11.7V10z"/>'),
    settings: svg('<path d="M6.23 3.00L6.71 0.92L9.29 0.92L9.77 3.00L11.44 3.97L13.49 3.34L14.78 5.57L13.21 7.03L13.21 8.97L14.78 10.43L13.49 12.66L11.44 12.03L9.77 13.00L9.29 15.08L6.71 15.08L6.23 13.00L4.56 12.03L2.51 12.66L1.22 10.43L2.79 8.97L2.79 7.03L1.22 5.57L2.51 3.34L4.56 3.97Z"/><circle cx="8" cy="8" r="2.35"/>'),
    copy: svg('<rect x="5.5" y="5.5" width="8" height="8" rx="1.8"/><path d="M10.5 5.5V4.3a1.8 1.8 0 0 0-1.8-1.8H4.3a1.8 1.8 0 0 0-1.8 1.8v4.4a1.8 1.8 0 0 0 1.8 1.8h1.2"/>', 14),
    trash: svg('<path d="M2.8 4.3h10.4M6.3 4.3V2.8h3.4v1.5M4.2 4.3l.6 9h6.4l.6-9M6.8 7v3.8M9.2 7v3.8"/>', 14),
    check: svg('<path d="m3.5 8.5 3 3 6-7"/>', 13),
    x: svg('<path d="m4 4 8 8m0-8-8 8"/>', 11),
    right: svg('<path d="M3 8h10M9 4l4 4-4 4"/>', 11),
    left: '<svg class="arrow" viewBox="0 0 19 12" width="19" height="12" aria-hidden="true"><path d="M18 6H5m4-4L5 6l4 4"/></svg>',
    quote: svg('<path d="M3 3.5v9M6.5 5h7M6.5 8h7M6.5 11h4.5"/>', 26),
  };
  const KEYS = `<span class="key" aria-label="Control Option Space">${svg('<path d="m3.5 10 4.5-5 4.5 5"/>', 12)}<svg viewBox="0 0 18 16" width="14" height="12" aria-hidden="true"><path d="M1.5 4h4l6 8.5h5M12 4h4.5"/></svg>Space</span>`;

  const RULES = [
    ['minimize lines', 'prioritize organizational minimalism, without comments, and make the diff short with every line being important.'],
    ['ship it', 'Looks good to me. Merge when the checks pass.'],
    ['review this', 'Review this diff for bugs and missing tests. List the most serious issues first.'],
    ['confirm', 'Sounds good!'],
  ];
  const SAY = [
    'add a dark mode toggle to settings',
    'fix the crash when the list is empty',
    'can you review my pull request today',
    'minimize lines',
    'write tests for the login flow',
    'make the header stick when you scroll',
    'the deploy is done and looks good',
  ];
  const clock = (d) => d.toLocaleTimeString('en-US', { hour: 'numeric', minute: '2-digit' });
  const ago = (m) => new Date(Date.now() - m * 60000);
  let history = [
    { text: 'why is the build failing on main', at: ago(2) },
    { text: 'remove the old payment code', at: ago(6) },
    { text: 'Looks good to me. Merge when the checks pass.', at: ago(11) },
    { text: 'add a loading state to the save button', at: ago(17) },
    { text: 'i pushed a fix can you take a look', at: ago(25) },
  ];

  const stage = $('#stage'), win = $('#win'), side = $('#side'), toggle = $('#toggle'), conn = $('#conn');
  const plate = $('#plate'), pane = $('#pane'), pill = $('#pill'), live = $('#live');
  const L = { pulse: 0, done: 0 };
  let section = 'history', phase = 'idle', connected = true, shortcut = true, improve = false, confirming = false;
  let review = null, reviewT, learned = [], managing = false, forgetting = false;
  let n = 0, words = [], shown = 0, tick, cap, fin, back, landT, auto = false, autoT, played = 0;

  side.innerHTML = ['history', 'shortcuts', 'settings'].map((k) => `<button data-go="${k}">${I[k]}${k[0].toUpperCase() + k.slice(1)}</button>`).join('');

  function setSidebar(open) {
    win.dataset.sidebar = open ? 'open' : 'closed';
    side.inert = !open;
    toggle.setAttribute('aria-expanded', open);
    toggle.setAttribute('aria-label', open ? 'Hide Sidebar' : 'Show Sidebar');
  }
  const narrow = matchMedia('(max-width: 560px)');
  setSidebar(!narrow.matches);
  narrow.addEventListener('change', () => setSidebar(!narrow.matches));
  toggle.onclick = () => setSidebar(win.dataset.sidebar !== 'open');
  side.onclick = (e) => {
    const b = e.target.closest('[data-go]'); if (!b) return;
    section = b.dataset.go; confirming = forgetting = managing = false; drawPlate(); render();
    if (narrow.matches) setSidebar(false);
  };

  function setPhase(p) {
    phase = p; stage.dataset.phase = p;
    const label = !connected ? 'Connect your iPhone' : p === 'reading' ? 'Stop Reading' : p === 'finishing' ? 'Transcribing' : 'Start Reading';
    pill.setAttribute('aria-label', label); pill.title = label;
    plate.setAttribute('aria-label', label);
  }

  function drawPlate(returning) {
    plate.classList.remove('back');
    if (!connected) plate.innerHTML = `<b>Connect your iPhone</b>${I.left}`;
    else if (phase === 'idle') {
      plate.innerHTML = review ? '<span>Check the last phrase beside the pill.</span>' : shortcut ? `<span>Hold</span>${KEYS}` : '<span>Hold the iPhone screen to read.</span>';
      if (returning) { void plate.offsetWidth; plate.classList.add('back'); }
    } else {
      const text = words.slice(0, shown).join(' ');
      plate.innerHTML = `<span class="draft">${esc(text)}</span>` + (phase === 'reading' ? '<span class="wave"><i></i><i></i><i></i><i></i><i></i></span>' : '<span class="spin"></span>');
    }
  }

  function render(arrived) {
    plate.hidden = section === 'settings';
    side.querySelectorAll('button').forEach((b) => b.setAttribute('aria-current', b.dataset.go === section));
    conn.hidden = !connected;
    clearTimeout(landT); pane.classList.remove('landing');
    if (section === 'history') {
      pane.innerHTML = history.length ? history.map((h, i) => `<div class="row${arrived ? (i ? ' shift' : ' in') : ''}"><span>${esc(h.text)}</span><span class="end"><time>${clock(h.at)}</time><span class="acts"><button class="act" data-copy="${i}" aria-label="Copy phrase" title="Copy phrase">${I.copy}</button><button class="act del" data-del="${i}" aria-label="Remove phrase" title="Remove phrase">${I.trash}</button></span></span></div>`).join('')
        : `<div class="empty">${I.quote}<b>No phrases yet</b>Your last 50 phrases stay on this Mac.</div>`;
      if (arrived) {
        pane.style.setProperty('--d', pane.firstChild.offsetHeight + 2 + 'px');
        pane.scrollTop = 0; pane.classList.add('landing');
        landT = setTimeout(() => pane.classList.remove('landing'), 450);
      }
    } else if (section === 'shortcuts') {
      pane.innerHTML = `<div class="rules"><header>Insert a quick replacement.</header>${RULES.map(([a, b]) => `<div class="rule"><b>${esc(a)}</b>${I.right}<span>${esc(b)}</span></div>`).join('')}</div>`;
    } else {
      pane.innerHTML = `<div class="prefs">
        <div class="pref"><b>Keyboard shortcut</b>${shortcut ? KEYS : ''}<button class="switch" id="kbd" role="switch" aria-checked="${shortcut}" aria-label="Keyboard shortcut"></button></div>
        <p class="hint">${shortcut ? 'Hold to read in any app. Release to finish.' : 'Click the pill or hold the iPhone screen to read.'}</p><hr>
        <div class="pref"><b class="tight">Type at cursor</b><span class="ok">${I.check}Allowed</span></div><hr>
        <div class="pref"><b>Self improvement</b><button class="switch" id="improve" role="switch" aria-checked="${improve}" aria-label="Self improvement"></button></div>
        <p class="hint">When LipSync is unsure, check the phrase beside the pill. Your corrections help with similar words next time and stay on this Mac.</p>${improve || (managing && learned.length) ? `<div class="learned">${learned.length ? `<div class="pref"><span class="hint">${learned.length} correction${learned.length > 1 ? 's' : ''}</span><button class="clear" id="forget">${forgetting ? 'Confirm clear' : 'Clear All'}</button></div>` + learned.map(lesson).join('') : '<p class="hint">No corrections yet</p>'}</div>` : learned.length ? '<button class="manage">Manage Saved Corrections</button>' : ''}<hr>
        <div class="pref"><b>History</b><button class="clear" ${history.length ? '' : 'disabled'}>${confirming ? 'Confirm clear' : 'Clear History'}</button></div>
        <small>${esc(R.name)} ${esc(R.version)}${R.build ? ` (${esc(R.build)})` : ''}</small></div>`;
    }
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
    else if (b.classList.contains('manage')) { managing = true; render(); }
    else if (b.classList.contains('switch')) {
      if (b.id === 'improve') { improve = !improve; managing = forgetting = false; if (!improve) closeReview(); } else shortcut = !shortcut;
      render(); $('#' + b.id).focus({ preventScroll: true });
    }
    else if (b.classList.contains('clear')) { if (confirming) { history = []; closeReview(); } confirming = !confirming; render(); }
  };

  conn.onclick = () => { stop(); closeReview(); connected = false; setPhase('idle'); drawPlate(); render(); };

  const stop = () => { clearInterval(tick); clearTimeout(cap); clearTimeout(fin); clearTimeout(back); stage.classList.remove('done'); };
  /* Optional Self improvement prompt beside the pill. */
  const box = $('#review');
  const clean = (s) => s.trim().split(/\s+/).join(' ');
  const expand = (s) => (RULES.find((r) => r[0] === s) || [s, s])[1];
  function lesson([from, to], i) {
    const body = from && to ? `<s>${esc(from)}</s>${I.right}<b>${esc(to)}</b>` : to ? `<em>Add</em><b>${esc(to)}</b>` : `<em>Leave out</em><s>${esc(from)}</s>`;
    return `<div class="lesson">${body}<button class="act del" data-forget="${i}" aria-label="Remove correction" title="Remove correction">${I.trash}</button></div>`;
  }
  function recall(s) {
    return learned.reduce((t, [from, to]) => (from && to ? ` ${t} `.split(` ${from} `).join(` ${to} `).trim() : t), s);
  }
  function closeReview() {
    clearTimeout(reviewT); review = null; box.hidden = true; box.innerHTML = '';
    stage.classList.remove('asking');
    if (phase === 'idle') drawPlate();
  }
  function expire(ms) {
    clearTimeout(reviewT);
    reviewT = setTimeout(() => (box.matches(':hover') || box.contains(document.activeElement) ? expire(4000) : closeReview()), ms || Math.min(15, 7 + review.said.split(' ').length * 0.35) * 1000);
  }
  function ask(said, entry) {
    review = { said, entry }; stage.classList.add('asking'); box.hidden = false;
    drawReview(false); drawPlate(); expire();
  }
  function drawReview(editing) {
    box.innerHTML = `<header><i></i>${editing ? 'What did you say?' : 'Is this right?'}${editing ? '' : `<button class="act" data-r="close" aria-label="Dismiss" title="Keep the phrase and close">${I.x}</button>`}</header>
      <textarea rows="1" maxlength="200" aria-label="${editing ? 'Corrected phrase' : 'Phrase'}" ${editing ? '' : 'readonly tabindex="-1" title="Click a word to fix it"'}>${esc(review.said)}</textarea>
      <div class="rbar">${editing ? '<span>Fix any misread words</span><button class="q" data-r="cancel">Cancel</button><button class="p" data-r="save">Looks right</button>'
        : `<button class="q" data-r="discard">Discard</button><span></span><button data-r="edit">Edit</button><button class="p" data-r="yes">${I.check}Yes</button>`}</div>`;
    const input = box.querySelector('textarea');
    const fit = () => { input.style.height = 'auto'; input.style.height = input.scrollHeight + 'px'; };
    fit();
    if (!editing) { input.onclick = () => drawReview(true); return; }
    clearTimeout(reviewT); input.focus({ preventScroll: true });
    input.setSelectionRange(input.value.length, input.value.length);
    input.oninput = () => {
      fit();
      const v = clean(input.value), changed = v !== review.said;
      box.querySelector('.rbar span').textContent = !v ? 'Type what you said' : changed ? 'LipSync will learn from this' : 'Fix any misread words';
      const save = box.querySelector('.p'); save.disabled = !v; save.textContent = changed ? 'Save' : 'Looks right';
    };
    input.onkeydown = (e) => {
      if (e.key === 'Enter' && !e.isComposing) { e.preventDefault(); if (clean(input.value)) answer('save'); }
      if (e.key === 'Escape') { e.preventDefault(); answer('cancel'); }
    };
  }
  // Keep only the span that changed, as the app does.
  function diff(from, to) {
    const x = from.split(' '), y = to.split(' ');
    let i = 0, j = 0;
    while (i < x.length && i < y.length && x[i] === y[i]) i++;
    while (j < x.length - i && j < y.length - i && x[x.length - 1 - j] === y[y.length - 1 - j]) j++;
    return [x.slice(i, x.length - j).join(' '), y.slice(i, y.length - j).join(' ')];
  }
  function answer(k) {
    if (!review) return;
    const keyed = box.contains(document.activeElement);
    if (k === 'close') { closeReview(); if (keyed) pill.focus({ preventScroll: true }); return; }
    if (k === 'edit') return drawReview(true);
    if (k === 'cancel') { drawReview(false); if (keyed) box.querySelector('[data-r="edit"]').focus({ preventScroll: true }); return expire(); }
    const { said, entry } = review;
    let msg = 'Got it';
    if (k === 'discard') { history = history.filter((h) => h !== entry); msg = 'Discarded'; }
    if (k === 'save') {
      const v = clean(box.querySelector('textarea').value);
      if (v !== said) {
        const d = diff(said, v);
        learned = [d, ...learned.filter((l) => l[0] !== d[0] || l[1] !== d[1])];
        entry.text = expand(v); msg = 'Correction saved';
      }
    }
    const h = box.offsetHeight;
    closeReview(); render(); live.textContent = msg;
    if (keyed) pill.focus({ preventScroll: true });
    box.innerHTML = `<div class="res${k === 'discard' ? ' gone' : ''}" style="min-height:${h - 32}px">${k === 'discard' ? I.trash : I.check}${msg}</div>`; box.hidden = false;
    reviewT = setTimeout(closeReview, 900);
  }
  box.onclick = (e) => { const b = e.target.closest('[data-r]'); if (b) answer(b.dataset.r); };
  box.onkeydown = (e) => { if (e.key === 'Escape' && !e.defaultPrevented) answer('close'); };

  let free = false;
  function step() {
    if (shown < words.length) {
      const w = document.createElement('span'); w.textContent = (shown ? ' ' : '') + words[shown++];
      const d = plate.querySelector('.draft'); if (d) d.append(w);
      L.pulse = 1;
    } else if (free) { clearInterval(tick); clearTimeout(cap); cap = setTimeout(finish, 500); }
  }
  function start(isFree) {
    if (phase !== 'idle' || !connected) return false;
    stop(); if (!box.hidden) closeReview();
    words = SAY[n++ % SAY.length].split(' '); shown = 0; free = isFree;
    setPhase('reading'); drawPlate();
    tick = setInterval(step, 280); cap = setTimeout(finish, 7500);
    return true;
  }
  function finish() {
    if (phase !== 'reading') return;
    stop(); shown = words.length; setPhase('finishing'); drawPlate();
    fin = setTimeout(() => {
      const said = improve ? recall(words.join(' ')) : words.join(' '), text = expand(said);
      history = [{ text, at: new Date() }, ...history].slice(0, 50);
      setPhase('idle'); drawPlate(true);
      if (section !== 'shortcuts') render(section === 'history');
      if (!auto) live.textContent = text;
      stage.classList.add('done'); L.done = 1;
      back = setTimeout(() => stage.classList.remove('done'), 1200);
      if (improve) { stage.classList.remove('done'); ask(said, history[0]); }
      if (auto && ++played < SAY.length) autoT = setTimeout(autoplay, 3200);
    }, reduced ? 150 : 650);
  }
  function cancel() { if (phase !== 'reading') return; stop(); setPhase('idle'); drawPlate(); }
  function autoplay() { if (!auto) return; if (visible && !document.hidden) start(true); else autoT = setTimeout(autoplay, 1500); }
  function takeOver() { if (!auto) return; auto = false; clearTimeout(autoT); }

  // Click to play a whole phrase, or press and hold.
  let t0 = 0, pressing = false;
  for (const el of [plate, pill]) {
    el.addEventListener('pointerdown', (e) => {
      if (e.button !== 0) return;
      takeOver();
      if (!connected) { connected = true; setPhase('idle'); drawPlate(); render(); return; }
      if (phase === 'reading') return finish();
      if (start(false)) { pressing = true; t0 = performance.now(); el.setPointerCapture(e.pointerId); }
    });
    const up = () => {
      if (!pressing) return; pressing = false;
      if (phase !== 'reading') return;
      if (performance.now() - t0 > 450) finish(); else free = true;
    };
    el.addEventListener('pointerup', up); el.addEventListener('pointercancel', up);
    el.addEventListener('contextmenu', (e) => e.preventDefault());
    el.addEventListener('click', (e) => {
      if (e.detail !== 0) return;
      takeOver();
      if (!connected) { connected = true; setPhase('idle'); drawPlate(); render(); }
      else if (phase === 'reading') finish(); else start(true);
    });
  }
  win.addEventListener('pointerdown', (e) => {
    takeOver();
    if (narrow.matches && win.dataset.sidebar === 'open' && e.target.closest('.detail')) { e.stopPropagation(); setSidebar(false); }
  }, true);

  let held = false;
  addEventListener('keydown', (e) => {
    if (dlg.open) return;
    if (shortcut && e.code === 'Space' && e.ctrlKey && e.altKey) { e.preventDefault(); if (!e.repeat) { takeOver(); held = start(false); } }
    else if (e.key === 'Escape' && phase === 'reading') { takeOver(); held = false; cancel(); }
  });
  addEventListener('keyup', (e) => { if (held && /^(Space|Control|Alt)/.test(e.code)) { held = false; finish(); } });
  addEventListener('blur', () => { if (held) { held = false; finish(); } });

  /* ---------- Light ---------- */
  const canvas = $('#light'), hero = $('.hero');
  let visible = true;
  setPhase('idle'); drawPlate(); render();
  if (!params.has('still') && !reduced) { auto = true; autoT = setTimeout(autoplay, 1000); }
  const gl = window.createLight(canvas);
  if (!gl) { canvas.classList.add('no-gl'); return; }

  const s = { uTime: 8, uLive: 0, uPulse: 0, uDone: 0, uIntro: reduced || params.has('still') ? 1 : 0, uScale: 300, uTop: 0.5, uClimb: 1, uWide: 1, cx: 0, cy: 0, tx: 0, ty: 0 };
  let mx = null, my = null, last = performance.now(), raf = 0, slow = 0;
  function size() {
    const w = hero.clientWidth, h = hero.clientHeight;
    gl.resize(w, h);
    const small = w < 760;
    s.cx = w / 2; s.cy = stage.offsetTop + 90;
    s.uScale = small ? 250 : Math.max(280, Math.min(380, h * 0.38));
    s.uTop = 90 / s.uScale + 0.2;
    s.uClimb = small ? 0.2 : 1.9 * Math.min(1, Math.max(0, (w - 800) / 500));
    s.uWide = Math.max(0.95, Math.min(2.1, w / s.uScale / 2.1));
    if (mx === null) { s.tx = s.cx; s.ty = s.cy; }
    gl.draw(s);
  }
  function frame(now) {
    raf = 0;
    const gap = Math.max(0, (now - last) / 1000); last = now;
    const dt = Math.min(0.1, gap);
    // Trade resolution for frame rate on slow GPUs.
    slow = gap > 0.045 ? slow + 1 : Math.max(0, slow - 1);
    if (slow > 8 && gl.degrade()) { slow = 0; size(); }
    const target = phase === 'reading' ? 1 : phase === 'finishing' ? 0.5 : 0;
    const ease = (a, b, r) => a + (b - a) * (1 - Math.exp(-dt * r));
    if (!reduced) {
      s.uTime += dt * (1 + s.uLive * 1.6);
      s.uIntro = Math.min(1, s.uIntro + dt * 0.8);
      if (mx !== null) { s.tx = ease(s.tx, mx, 5); s.ty = ease(s.ty, my, 5); }
    }
    s.uLive = ease(s.uLive, target, 4);
    L.pulse = ease(L.pulse, 0, 5); L.done = ease(L.done, 0, 1.6);
    s.uPulse = reduced ? 0 : L.pulse; s.uDone = L.done;
    gl.draw(s);
    if (visible && (!reduced || Math.abs(s.uLive - target) > 0.01 || L.done > 0.01)) raf = requestAnimationFrame(frame);
  }
  const wake = () => { if (!raf) { last = performance.now(); raf = requestAnimationFrame(frame); } };
  new ResizeObserver(size).observe(hero);
  new IntersectionObserver(([e]) => { visible = e.isIntersecting; if (visible) wake(); }).observe(hero);
  new MutationObserver(wake).observe(stage, { attributes: true });
  hero.addEventListener('pointermove', (e) => { const b = hero.getBoundingClientRect(); mx = e.clientX - b.left; my = e.clientY - b.top; });
  size(); wake();
})();
