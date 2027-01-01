'use strict';
// Exports the JavaScript bundle and fingerprints the native code.
const fs = require('fs');
const os = require('os');
const path = require('path');
const crypto = require('crypto');
const { spawnSync } = require('child_process');
const { createRequire } = require('module');
const S = require('./settings.cjs');

const HERMES_MAGIC = Buffer.from('c61fbc03c103191f', 'hex');

/** Environment for build tools, without secrets or development switches. */
function buildEnv(channel, env = process.env) {
  const out = { ...env, LIPSYNC_CHANNEL: channel, CI: '1', EXPO_NO_TELEMETRY: '1', EXPO_NO_DOTENV: '1', NODE_ENV: 'production' };
  for (const key of Object.keys(out)) {
    // EXPO_PUBLIC_* values are inlined into the bundle, which promote ships unchanged to release.
    if (/^OTA_|TOKEN|SECRET|PASSWORD|PRIVATE_KEY|^LIPSYNC_OTA$|^EXPO_PUBLIC_/.test(key)) delete out[key];
  }
  const prefix = S.setting('LIPSYNC_BUNDLE_ID_PREFIX', env);
  if (prefix) out.LIPSYNC_BUNDLE_ID_PREFIX = prefix;
  const store = S.setting(channel === 'lab' ? 'LIPSYNC_LAB_APP_STORE_URL' : 'LIPSYNC_APP_STORE_URL', env);
  if (store) out.LIPSYNC_APP_STORE_URL = store; else delete out.LIPSYNC_APP_STORE_URL;
  return out;
}

function requireDeps(env) {
  const { mobile } = S.layout(env);
  if (!fs.existsSync(path.join(mobile, 'node_modules/expo/bin/cli'))) S.fail('Dependencies are missing. Run `npm ci` in Mobile/.');
  const [major, minor] = process.versions.node.split('.').map(Number);
  if (major < 22 || (major === 22 && minor < 13)) S.fail(`Expo needs Node 22.13 or newer, found ${process.versions.node}`);
  return mobile;
}

function expo(args, channel, env, capture) {
  const mobile = requireDeps(env);
  const result = spawnSync(process.execPath, [path.join(mobile, 'node_modules/expo/bin/cli'), ...args], {
    cwd: mobile, env: buildEnv(channel, env), encoding: 'utf8', maxBuffer: 64 * 1024 * 1024,
    stdio: capture ? 'pipe' : ['ignore', 'inherit', 'inherit'],
  });
  if (result.status !== 0) S.fail(`expo ${args[0]} failed${capture ? `: ${(result.stderr || result.stdout || '').trim()}` : ''}`);
  return result.stdout;
}

function expoConfig(channel, env = process.env) {
  const config = JSON.parse(expo(['config', '--type', 'public', '--json'], channel, env, true));
  if (config.ios?.infoPlist?.LipSyncChannel !== channel) S.fail(`app.config.ts did not select the ${channel} channel`);
  return config;
}

function readExport(dir) {
  const meta = JSON.parse(fs.readFileSync(path.join(dir, 'metadata.json'), 'utf8')).fileMetadata?.ios;
  if (!meta?.bundle) S.fail('The export has no iOS bundle');
  const read = (rel) => {
    const file = path.resolve(dir, rel);
    if (!file.startsWith(path.resolve(dir) + path.sep)) S.fail(`Export path escapes its folder: ${rel}`);
    return fs.readFileSync(file);
  };
  const bundle = read(meta.bundle);
  if (!bundle.subarray(0, 8).equals(HERMES_MAGIC)) S.fail('The exported bundle is not Hermes bytecode');
  return {
    bundle,
    assets: (meta.assets || []).map((a) => ({ data: read(a.path), ext: a.ext, key: path.basename(a.path) })),
  };
}

function sources(dir, out = []) {
  if (!fs.existsSync(dir)) return out;
  if (fs.statSync(dir).isFile()) { out.push(dir); return out; }
  for (const item of fs.readdirSync(dir, { withFileTypes: true })) {
    const file = path.join(dir, item.name);
    if (item.isDirectory()) { if (item.name !== 'node_modules' && item.name !== '__tests__') sources(file, out); }
    else if (/\.[cm]?[jt]sx?$/.test(item.name) && !/\.(test|spec)\./.test(item.name)) out.push(file);
  }
  return out;
}

/** Why a lab bundle might behave differently on release. */
function promotionBlocker(env = process.env) {
  const { mobile } = S.layout(env);
  const files = ['index.ts', 'index.js', 'src', 'modules/lipsync/src'].flatMap((f) => sources(path.join(mobile, f)));
  for (const file of files) {
    const text = fs.readFileSync(file, 'utf8');
    // The build strips every EXPO_PUBLIC_ variable, so both channels get the same bundle.
    const hit = /process\.env(?:\.|\[['"`])(LIPSYNC_\w+)/.exec(text);
    if (hit) return `${path.relative(mobile, file)} reads ${hit[1]} at build time`;
  }
  return null;
}

function exportUpdate(channel, env = process.env) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'lipsync-export-'));
  try {
    const expoClient = expoConfig(channel, env);
    expo(['export', '--platform', 'ios', '--output-dir', dir], channel, env, false);
    const build = { ...readExport(dir), expoClient };
    if (channel === 'lab') {
      const blocked = promotionBlocker(env);
      build.promotion = { expoClient: expoConfig('release', env), ...(blocked ? { blocked } : {}) };
    }
    return build;
  } finally { fs.rmSync(dir, { recursive: true, force: true }); }
}

const NATIVE_FILE = /\.(swift|metal|h|m|mm|c|cc|cpp|hpp|plist|entitlements|xcconfig|strings|xcstrings|json|modulemap)$/;
const JUNK = /^(\.DS_Store|\._.*|\.gitkeep|.*\.sw[a-p]|.*~)$/;

function walk(root, rel, out = []) {
  const full = path.join(root, rel);
  if (!fs.existsSync(full)) return out;
  if (fs.statSync(full).isFile()) { out.push(rel); return out; }
  for (const name of fs.readdirSync(full).sort()) if (!JUNK.test(name)) walk(root, `${rel}/${name}`, out);
  return out;
}

function globToRegExp(glob) {
  const body = glob.replace(/[.+?^${}()|[\]\\]/g, '\\$&').replace(/\*\*\/?/g, '\0').replace(/\*/g, '[^/]*').replace(/\0/g, '(?:.*/)?');
  return new RegExp(`^${body}$`);
}

/** Expands {a,b} alternatives in a shell word. */
function braces(word) {
  const m = /\{([^{}]*,[^{}]*)\}/.exec(word);
  if (!m) return [word];
  return m[1].split(',').flatMap((alt) => braces(word.slice(0, m.index) + alt + word.slice(m.index + m[0].length)));
}

/** Native inputs outside Mobile/, taken from scripts/prepare-native.sh so the lists can't drift. */
function nativeInputs(env = process.env) {
  const { root, mobile } = S.layout(env);
  const script = path.join(mobile, 'scripts/prepare-native.sh');
  const patterns = new Set(['Shared/*.swift', 'Phone/Core/*.swift']);
  if (fs.existsSync(script)) {
    const text = fs.readFileSync(script, 'utf8').split('\n').filter((l) => !/^\s*#/.test(l)).join('\n');
    for (const m of text.matchAll(/(?<![\w.-])((?:Shared|Phone|Config|Mac|Engine)\/[\w./*{},-]*)/g)) {
      for (const p of braces(m[1])) patterns.add(p.replace(/[/,]+$/, ''));
    }
  }
  const files = new Set();
  for (const pattern of patterns) {
    if (pattern.includes('*')) {
      const base = path.posix.dirname(pattern.slice(0, pattern.indexOf('*')) + 'x');
      const re = globToRegExp(pattern);
      for (const f of walk(root, base)) if (re.test(f)) files.add(f);
    } else {
      const full = path.join(root, pattern);
      if (!fs.existsSync(full)) continue;
      if (fs.statSync(full).isFile()) files.add(pattern);
      // A bare folder may only feed a loop, so take its native sources.
      else for (const f of walk(root, pattern)) if (NATIVE_FILE.test(f) && !f.includes('.mlpackage/')) files.add(f);
    }
  }
  return [...files].sort();
}

/** Files Git ignores on purpose, such as generated sources. Global excludes are left out so machines agree. */
function ignoredFiles(root) {
  const result = spawnSync('git', ['-C', root, 'ls-files', '-z', '--others', '--ignored', '--exclude-per-directory=.gitignore',
    '--directory', '--', 'Mobile', 'Shared', 'Phone', 'Config'], { encoding: 'utf8', maxBuffer: 64 * 1024 * 1024 });
  if (result.status !== 0) return [];
  return result.stdout.split('\0').filter((f) => f && !/(^|\/)node_modules\/$/.test(f));
}

/** A fixed environment, so a Mac and a Linux runner agree and both channels share one hash. */
function fingerprintEnv(env = process.env) {
  const { root } = S.layout(env);
  const clean = {};
  for (const key of ['PATH', 'HOME', 'TMPDIR', 'TMP', 'TEMP', 'USER', 'LOGNAME', 'SHELL', 'SYSTEMROOT']) {
    if (env[key] !== undefined) clean[key] = env[key];
  }
  const out = {
    ...clean, PATH: [path.dirname(process.execPath), clean.PATH].filter(Boolean).join(path.delimiter),
    TZ: 'UTC', NODE_ENV: 'production', CI: '1',
    EXPO_NO_TELEMETRY: '1', EXPO_NO_DOTENV: '1',
    LIPSYNC_OTA_ROOT: root, LIPSYNC_CHANNEL: 'release', LIPSYNC_OTA: 'off', LIPSYNC_RELEASES_REPO: 'cawd/lipsync-releases',
  };
  const prefix = S.committedSetting('LIPSYNC_BUNDLE_ID_PREFIX', { LIPSYNC_OTA_ROOT: root });
  if (prefix) out.LIPSYNC_BUNDLE_ID_PREFIX = prefix;
  return out;
}

async function fingerprint(env = process.env) {
  const mobile = requireDeps(env);
  const { root } = S.layout(env);
  const child = spawnSync(process.execPath, [__filename, root], {
    cwd: mobile, env: fingerprintEnv(env), encoding: 'utf8', maxBuffer: 64 * 1024 * 1024,
  });
  if (child.status !== 0) S.fail(`Fingerprinting failed: ${(child.stderr || child.stdout || String(child.error)).trim()}`);
  return JSON.parse(child.stdout.trim().split('\n').pop());
}

const escapeGlob = (p) => p.replace(/[*?[\]{}()!+@]/g, '\\$&');

async function computeFingerprint(env) {
  const { root, mobile } = S.layout(env);
  const fp = createRequire(path.join(mobile, 'package.json'))('@expo/fingerprint');
  const ignored = ignoredFiles(root);
  const isIgnored = (f) => ignored.some((i) => f === i || (i.endsWith('/') && f.startsWith(i)));
  const extra = [...new Set([...nativeInputs(env), ...walk(root, 'Mobile/patches'), 'Mobile/scripts/prepare-native.sh',
    'Mobile/modules/lipsync/src/contract.ts', 'Mobile/modules/lipsync/expo-module.config.json'])]
    .filter((f) => fs.existsSync(path.join(root, f)) && !isIgnored(f));
  const extraSources = extra.map((f) => ({
    type: 'contents', id: `lipsync:${f}`, reasons: ['lipsync'],
    contents: crypto.createHash('sha256').update(fs.readFileSync(path.join(root, f))).digest('hex'),
  }));
  const generated = ignored.flatMap((i) => {
    const rel = escapeGlob(path.posix.relative('Mobile', i.replace(/\/$/, '')));
    return i.endsWith('/') ? [rel, `${rel}/**/*`] : [rel];
  });
  const result = await fp.createFingerprintAsync(mobile, {
    platforms: ['ios'], silent: true, hashAlgorithm: 'sha256', extraSources, preset: 'balanced',
    ignorePaths: ['ios/**/*', 'android/**/*', '**/modules/lipsync/ios/Generated/**/*', '**/modules/lipsync/ios/Generated',
      'ota/**/*', 'certs/**/*', 'runtime.json', '**/._*', '**/*.sw[a-p]', '**/*~', ...generated],
  });
  return {
    hash: result.hash,
    sources: result.sources.filter((s) => s.hash).map((s) => ({ id: s.filePath || s.id || s.name, hash: s.hash })),
  };
}

if (require.main === module) {
  computeFingerprint(process.env).then((r) => console.log(`\n${JSON.stringify(r)}`), (e) => { console.error(e.message); process.exit(1); });
}

module.exports = { buildEnv, expoConfig, exportUpdate, readExport, promotionBlocker, nativeInputs, fingerprint, fingerprintEnv, requireDeps };
