'use strict';
// Reduces source files to what can affect behavior, for the native fingerprint.

/** Removes comments and insignificant whitespace. String contents are kept. */
function normalize(text, kind = 'swift') {
  let out = '';
  let i = 0;
  const n = text.length;
  const nested = kind === 'swift';
  while (i < n) {
    const c = text[i], d = text[i + 1];
    if (c === '/' && d === '/') {
      while (i < n && text[i] !== '\n') i++;
      continue;
    }
    if (c === '/' && d === '*') {
      let depth = 1;
      i += 2;
      while (i < n && depth) {
        if (nested && text[i] === '/' && text[i + 1] === '*') { depth++; i += 2; }
        else if (text[i] === '*' && text[i + 1] === '/') { depth--; i += 2; }
        else i++;
      }
      if (out && !/\s$/.test(out)) out += ' ';
      continue;
    }
    if (kind === 'swift' && c === '#') {
      const raw = /^(#+)"/.exec(text.slice(i, i + 12));
      if (raw) {
        const triple = text.startsWith('"""', i + raw[1].length);
        const close = (triple ? '"""' : '"') + raw[1];
        const end = text.indexOf(close, i + raw[0].length);
        const stop = end < 0 ? n : end + close.length;
        out += text.slice(i, stop);
        i = stop;
        continue;
      }
    }
    if (c === '"' || (c === "'" && kind !== 'swift') || (c === '`' && kind === 'js')) {
      const quote = kind === 'swift' && text.startsWith('"""', i) ? '"""' : c;
      let j = i + quote.length;
      while (j < n && !text.startsWith(quote, j)) {
        if (text[j] === '\\') j++;
        else if (text[j] === '\n' && quote.length === 1 && quote !== '`') break;
        j++;
      }
      const stop = Math.min(n, j + quote.length);
      out += text.slice(i, stop);
      i = stop;
      continue;
    }
    if (/\s/.test(c)) {
      let j = i, newline = false, indent = false;
      while (j < n && /\s/.test(text[j])) {
        if (text[j] === '\n') { newline = true; indent = false; } else indent = true;
        j++;
      }
      if (newline) { out = out.replace(/ +$/, ''); if (out && !out.endsWith('\n')) out += '\n'; }
      // One leading space keeps top-level declarations recognizable.
      if (out && (newline ? indent : !out.endsWith(' '))) out += ' ';
      i = j;
      continue;
    }
    out += c;
    i++;
  }
  return out.trim();
}

function normalizeShell(text) {
  return text.split('\n').map((l) => l.trim()).filter((l) => l && !l.startsWith('#')).join('\n');
}

/** Content to hash for a file, or the raw bytes when the type is unknown. */
function essence(name, data) {
  if (/\.swift$/.test(name)) return normalize(data.toString(), 'swift');
  if (/\.(h|m|mm|c|cc|cpp|hpp|metal)$/.test(name)) return normalize(data.toString(), 'c');
  if (/\.[cm]?[jt]sx?$/.test(name)) return normalize(data.toString(), 'js');
  if (/\.(sh|rb|podspec)$/.test(name)) return normalizeShell(data.toString());
  if (/\.json$/.test(name)) {
    try { return JSON.stringify(JSON.parse(data.toString())); } catch { return data; }
  }
  return data;
}

const MODS = '(?:(?:@\\w+(?:\\([^)]*\\))?|public|internal|package|open|final|indirect|nonisolated)\\s+)*';
const DECL = new RegExp(`^${MODS}(struct|enum|class|actor|protocol|typealias|func|let|var|extension)\\s+([A-Za-z_][\\w.]*)`, 'gm');

function declared(code) {
  const names = new Set();
  for (const m of code.matchAll(DECL)) {
    if (m[1] !== 'extension') { names.add(m[2]); continue; }
    // An extension is used through its members.
    const rest = code.slice(m.index + m[0].length);
    const end = rest.search(/^\}/m);
    const body = end < 0 ? rest : rest.slice(0, end);
    for (const x of body.matchAll(/^\s*(?:(?:@\w+(?:\([^)]*\))?|public|internal|static|class|mutating|nonisolated|final|override)\s+)*(?:func|var|let|struct|enum|class|typealias|case)\s+([A-Za-z_]\w*)/gm)) names.add(x[1]);
    if (/\binit[?!]?(?:<[^>]*>)?\(/.test(body) || /^[^:{]*:/.test(body)) {
      names.add(m[2].split('.')[0]);
    }
  }
  return names;
}

const words = (code) => new Set(code.match(/[A-Za-z_]\w*/g) || []);

/**
 * The candidate Swift files reachable from the root files. Errs toward inclusion:
 * a file with no recognizable declaration is always kept.
 */
function reachable(roots, candidates) {
  const pending = new Map();
  const kept = new Set();
  const seen = new Set();
  const visit = (code) => { for (const w of words(code)) seen.add(w); };
  roots.forEach(visit);
  for (const [file, code] of candidates) {
    const names = declared(code);
    if (!names.size) { kept.add(file); visit(code); } else pending.set(file, { code, names });
  }
  for (let grew = true; grew;) {
    grew = false;
    for (const [file, { code, names }] of pending) {
      if ([...names].some((x) => seen.has(x))) {
        kept.add(file);
        pending.delete(file);
        visit(code);
        grew = true;
      }
    }
  }
  return kept;
}

module.exports = { normalize, essence, reachable };
