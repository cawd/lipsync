(function () {
  const R = window.RELEASE, D = R.download, Q = R.requirements;
  const $ = (s) => document.querySelector(s);
  const $$ = (s) => [...document.querySelectorAll(s)];
  const esc = (s) => String(s).replace(/[&<>"']/g, (c) => `&#${c.charCodeAt(0)};`);
  const touch = matchMedia('(hover: none) and (pointer: coarse)').matches;
  const day = (d) => new Date(d + 'T12:00:00Z').toLocaleDateString('en-US', { month: 'short', day: 'numeric', year: 'numeric', timeZone: 'UTC' });

  /* ---------- Release info ---------- */
  $('#req').innerHTML = Q.list.map(([k, v]) => `<div><dt>${esc(k)}</dt><dd>${esc(v)}</dd></div>`).join('');
  const older = $('#older');
  const showRelease = () => {
    $('#meta').innerHTML = [D.url && `v${R.version}`, ...Q.summary].filter(Boolean).map((x) => `<span>${esc(x)}</span>`).join(' ');
    $('#log').innerHTML = R.changelog.map((e) => `<li class="entry"><header><h3>v${esc(e.version)}</h3><time datetime="${esc(e.date)}">${day(e.date)}</time></header><ul>${e.notes.map(([lead, detail]) => `<li>${lead ? `<b>${esc(lead)}</b> ` : ''}${esc(detail)}</li>`).join('')}</ul></li>`).join('');
    older.hidden = R.changelog.length <= 2;
  };
  showRelease();
  older.onclick = () => {
    const all = $('#log').classList.toggle('all');
    older.setAttribute('aria-expanded', all);
    older.textContent = all ? 'Show fewer releases' : 'Show earlier releases';
  };

  // Pick up releases published since release.js was written.
  const order = (v) => String(v).split('.').map(Number);
  const newer = (a, b) => { const x = order(a), y = order(b); for (let i = 0; i < 3; i++) if (x[i] !== y[i]) return x[i] > y[i]; return false; };
  const isVersion = (v) => typeof v === 'string' && /^\d+\.\d+\.\d+$/.test(v);
  const isEntry = (e) => e && isVersion(e.version) && /^\d{4}-\d\d-\d\d$/.test(e.date) && Array.isArray(e.notes)
    && e.notes.every((n) => Array.isArray(n) && n.length === 2 && n.every((t) => typeof t === 'string'));
  if (R.feed && D.url && window.fetch) {
    fetch(R.feed, { headers: { Accept: 'application/json' } })
      .then((r) => (r.ok ? r.json() : null))
      .then((live) => {
        if (!live || !isVersion(live.version) || !newer(live.version, R.version)) return;
        const fresh = (Array.isArray(live.changelog) ? live.changelog : []).filter((e) => isEntry(e) && newer(e.version, R.version));
        R.changelog = [...fresh.sort((a, b) => (newer(a.version, b.version) ? -1 : 1)), ...R.changelog];
        R.version = live.version;
        R.build = /^\d+$/.test(String(live.build)) ? String(live.build) : '';
        D.size = typeof live.download?.size === 'string' ? live.download.size : '';
        showRelease();
      })
      .catch(() => {});
  }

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

  const svg = (d, s = 16) => `<svg viewBox="0 0 16 16" width="${s}" height="${s}" aria-hidden="true">${d}</svg>`;
  const I = {
    trash: svg('<path d="M2.8 4.3h10.4M6.3 4.3V2.8h3.4v1.5M4.2 4.3l.6 9h6.4l.6-9M6.8 7v3.8M9.2 7v3.8"/>', 14),
    check: svg('<path d="m3.5 8.5 3 3 6-7"/>', 13),
    lock: '<svg viewBox="0 0 16 20" width="16" height="20" aria-hidden="true"><path d="M4 9V6a4 4 0 0 1 8 0v3" stroke-width="2.2"/><rect class="f" x="1" y="8" width="14" height="11" rx="2.5"/></svg>',
  };
  $$('[data-icon]').forEach((e) => { e.innerHTML = I[e.dataset.icon]; });

  const RULES = [
    ['review this', 'Review this diff for bugs and missing tests. List the most serious issues first.'],
    ['ship it', 'Looks good to me. Merge when the checks pass.'],
    ['minimize lines', 'prioritize organizational minimalism, without comments, and make the diff short with every line being important.'],
  ];
  const clean = (s) => s.trim().split(/\s+/).join(' ');
  const same = (a, b) => a.toLowerCase() === b.toLowerCase();
  const live = $('#live');
  $$('[data-swarm]').forEach((c) => Swarm.add(c, 'phone', { t: 5.1, a: 0.38, open: 0.2, live: 1 }));

  // The background light behind the still picture in the hands-free tile.
  (function () {
    const g = $('#glow2').getContext('2d'), W = 360, H = 760, r = Math.hypot(W, H) * 1.24;
    g.setTransform(0.5, 0, 0, 0.5, 0, 0);
    const blob = (x, y, rad, stops, a) => {
      const grad = g.createRadialGradient(x, y, 0, x, y, rad);
      for (const [t, c] of stops) grad.addColorStop(t, `rgba(${c})`);
      g.globalAlpha = a; g.fillStyle = grad; g.fillRect(0, 0, W, H);
    };
    blob(W * 0.7, H * 0.79, r, [[0, '54,38,117,1'], [0.22, '33,23,77,1'], [0.45, '10,15,43,1'], [0.68, '5,8,23,1'], [1, '0,0,0,1']], 1);
    blob(0, H * 0.99, r * 0.53, [[0, '66,112,201,1'], [0.23, '26,92,163,.89'], [0.57, '13,77,156,.35'], [1, '13,77,156,0']], 0.56);
  })();

  // The correction prompt. Calls done() once answered.
  function prompt(el, said, wrong, done) {
    function draw(editing, pick, focus) {
      el.innerHTML = `<header><i></i>${editing ? 'What did you say?' : 'Is this right?'}</header>
        ${editing ? `<textarea rows="1" maxlength="200" autocapitalize="off" aria-label="Corrected phrase">${esc(said)}</textarea>`
          : `<div class="said" title="Click a word to fix it">${said.split(' ').map((w, i) => `<span data-w="${i}"${w === wrong ? ' class="wrong"' : ''}>${esc(w)}</span>`).join(' ')}</div>`}
        <div class="rbar">${editing ? '<span>Fix any misread words</span><button class="q" data-r="cancel">Cancel</button><button class="p" data-r="save">Looks right</button>'
          : `<button class="q" data-r="discard">Discard</button><span></span><button data-r="edit">Edit</button><button class="p" data-r="yes">${I.check}Yes</button>`}</div>`;
      if (!editing) {
        el.querySelector('.said').onclick = (e) => draw(true, e.target.dataset.w === undefined ? undefined : +e.target.dataset.w);
        if (focus) el.querySelector('[data-r="edit"]').focus({ preventScroll: true });
        return;
      }
      const input = el.querySelector('textarea');
      const fit = () => { input.style.height = 'auto'; input.style.height = input.scrollHeight + 'px'; };
      fit(); input.focus({ preventScroll: true });
      const parts = said.split(' ');
      if (pick === undefined) pick = parts.indexOf(wrong);
      const at = parts.slice(0, pick).reduce((sum, w) => sum + w.length + 1, 0);
      input.setSelectionRange(at, at + parts[pick].length);
      input.oninput = () => {
        fit();
        const v = clean(input.value), changed = !same(v, said);
        el.querySelector('.rbar span').textContent = !v ? 'Type what you said' : changed ? 'LipSync will learn from this' : 'Fix any misread words';
        const save = el.querySelector('.p'); save.disabled = !v; save.textContent = changed ? 'Save' : 'Looks right';
      };
      input.onkeydown = (e) => {
        if (e.key === 'Enter' && !e.isComposing) { e.preventDefault(); if (clean(input.value)) answer('save'); }
        if (e.key === 'Escape') { e.preventDefault(); answer('cancel'); }
      };
    }
    function answer(k) {
      const keyed = el.contains(document.activeElement);
      if (k === 'edit') return draw(true);
      if (k === 'cancel') return draw(false, undefined, keyed);
      if (k === 'save' && same(clean(el.querySelector('textarea').value), said)) k = 'yes';
      const msg = k === 'discard' ? 'Discarded' : k === 'save' ? 'Correction saved' : 'Got it';
      el.onclick = null;
      el.innerHTML = `<div class="res${k === 'discard' ? ' gone' : ''}">${k === 'discard' ? I.trash : I.check}${msg}</div>`;
      if (keyed) el.focus({ preventScroll: true });
      live.textContent = msg;
      done();
    }
    el.onclick = (e) => { const b = e.target.closest('[data-r]'); if (b) answer(b.dataset.r); };
    draw(false);
  }

  /* ---------- Feature tiles ---------- */
  const chips = $('#chips'), out = $('#out');
  const pick = (i) => {
    [...chips.children].forEach((c, j) => c.setAttribute('aria-pressed', i === j));
    out.innerHTML = `<span>${esc(RULES[i][1])}</span>`;
  };
  chips.innerHTML = RULES.slice(0, 3).map(([a]) => `<button>${esc(a)}</button>`).join('');
  chips.onclick = (e) => { const i = [...chips.children].indexOf(e.target); if (i >= 0) pick(i); };
  pick(0);

  const MISREADS = [['fix the memory leek in the worker', 'leek'], ['add a test for the sing up form', 'sing'], ['add a unit test for the passer', 'passer']];
  let sampleN = 0;
  const sample = () => {
    const [said, wrong] = MISREADS[sampleN++ % MISREADS.length];
    prompt($('#sample'), said, wrong, () => setTimeout(sample, 1600));
  };
  sample();
})();
