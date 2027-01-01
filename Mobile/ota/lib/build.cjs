'use strict';
// Exports the JavaScript bundle and fingerprints the native code.
const fs = require('fs');
const os = require('os');
const path = require('path');
const crypto = require('crypto');
const { spawnSync } = require('child_process');
const { createRequire } = require('module');
const S = require('./settings.cjs');
const source = require('./source.cjs');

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

function expo(args, channel, env, capture, more = {}) {
  const mobile = requireDeps(env);
  const result = spawnSync(process.execPath, [path.join(mobile, 'node_modules/expo/bin/cli'), ...args], {
    cwd: mobile, env: { ...buildEnv(channel, env), ...more }, encoding: 'utf8', maxBuffer: 64 * 1024 * 1024,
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

const sha256 = (data) => crypto.createHash('sha256').update(data).digest('hex');

function hermesCompiler(mobile) {
  const req = createRequire(path.join(mobile, 'package.json'));
  const rn = path.dirname(req.resolve('react-native/package.json'));
  const bin = process.platform === 'darwin' ? 'osx-bin/hermesc' : 'linux64-bin/hermesc';
  const places = [path.join(rn, 'sdks/hermesc', bin)];
  try { places.unshift(path.join(path.dirname(createRequire(path.join(rn, 'package.json')).resolve('hermes-compiler/package.json')), 'hermesc', bin)); } catch { /* older layout */ }
  return places.find((p) => fs.existsSync(p)) || S.fail('Cannot find the Hermes compiler in Mobile/node_modules');
}

/**
 * Expo compiles Hermes from a random temporary path, which ends up in the bytecode.
 * This stand-in compiles from a fixed relative path and records the source hash.
 */
function hermesShim(dir, mobile) {
  const shim = path.join(dir, 'build/bin/hermesc');
  const log = path.join(dir, 'sources');
  fs.mkdirSync(path.dirname(shim), { recursive: true });
  const quote = (s) => `'${s.replace(/'/g, "'\\''")}'`;
  fs.writeFileSync(shim, `#!/bin/sh\nexec ${quote(process.execPath)} ${quote(`${shim}.cjs`)} "$@"\n`, { mode: 0o755 });
  fs.writeFileSync(`${shim}.cjs`, `const fs = require('fs'), path = require('path'), crypto = require('crypto');
const args = process.argv.slice(2);
const input = args.find((a) => a.endsWith('.js'));
const cwd = path.dirname(input);
const local = args.map((a) => (path.isAbsolute(a) && path.dirname(a) === cwd ? path.basename(a) : a));
fs.appendFileSync(${JSON.stringify(log)}, crypto.createHash('sha256').update(fs.readFileSync(input)).digest('hex') + '\\n');
const r = require('child_process').spawnSync(${JSON.stringify(hermesCompiler(mobile))}, local, { cwd, stdio: 'inherit' });
process.exit(r.status === null ? 1 : r.status);
`);
  return log;
}

/** Identifies what an update contains, independent of how it was compiled. */
function contentHash(code, assets) {
  const list = assets.map((a) => `${a.key}.${a.ext}:${sha256(a.data)}`).sort();
  return sha256(JSON.stringify([code, ...new Set(list)]));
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
  const mobile = requireDeps(env);
  const work = fs.mkdtempSync(path.join(os.tmpdir(), 'lipsync-export-'));
  const dir = path.join(work, 'out'), shim = path.join(work, 'hermes');
  try {
    const expoClient = expoConfig(channel, env);
    const log = hermesShim(shim, mobile);
    expo(['export', '--platform', 'ios', '--output-dir', dir], channel, env, false, { REACT_NATIVE_OVERRIDE_HERMES_DIR: shim });
    const build = { ...readExport(dir), expoClient };
    if (!fs.existsSync(log)) S.fail('Expo did not use the Hermes compiler wrapper in Mobile/ota/lib/build.cjs. Update it for this Expo version.');
    build.content = contentHash(fs.readFileSync(log, 'utf8').trim(), build.assets);
    if (channel === 'lab') {
      const blocked = promotionBlocker(env);
      build.promotion = { expoClient: expoConfig('release', env), ...(blocked ? { blocked } : {}) };
    }
    return build;
  } finally { fs.rmSync(work, { recursive: true, force: true }); }
}

/** Hands an export from the build job to the signing job. */
function saveExport(dir, build, extra) {
  fs.rmSync(dir, { recursive: true, force: true });
  fs.mkdirSync(dir, { recursive: true });
  fs.writeFileSync(path.join(dir, 'bundle.hbc'), build.bundle);
  const assets = build.assets.map((a, i) => { fs.writeFileSync(path.join(dir, `asset-${i}`), a.data); return { ext: a.ext, key: a.key }; });
  fs.writeFileSync(path.join(dir, 'export.json'), JSON.stringify({ ...extra, content: build.content, expoClient: build.expoClient, promotion: build.promotion, assets }));
}

function loadExport(dir, channel) {
  const read = (name) => {
    const file = path.join(dir, name);
    if (!fs.lstatSync(file, { throwIfNoEntry: false })?.isFile()) S.fail(`The build output has no ${name}`);
    return fs.readFileSync(file);
  };
  const meta = JSON.parse(read('export.json').toString());
  const bundle = read('bundle.hbc');
  if (!bundle.subarray(0, 8).equals(HERMES_MAGIC)) S.fail('The exported bundle is not Hermes bytecode');
  if (!/^[0-9a-f]{64}$/.test(meta.content || '') || !/^[0-9a-f]{40,64}$/.test(meta.fingerprint || '')) S.fail('The build output is malformed');
  if (meta.channel !== channel || meta.expoClient?.ios?.infoPlist?.LipSyncChannel !== channel) S.fail(`The build output is not for ${channel}`);
  if (!Array.isArray(meta.assets)) S.fail('The build output is malformed');
  const assets = meta.assets.map((a, i) => {
    if (!/^[\w-]{1,128}$/.test(a.key || '') || !/^\w{0,20}$/.test(a.ext ?? 'x!')) S.fail('The build output has a malformed asset');
    return { data: read(`asset-${i}`), ext: a.ext, key: a.key };
  });
  return { bundle, assets, content: meta.content, expoClient: meta.expoClient, promotion: channel === 'lab' ? meta.promotion : undefined, fingerprint: meta.fingerprint };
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

/** Files Git tracks, or null outside a repository. Stray local files don't count. */
function trackedFiles(root) {
  const result = spawnSync('git', ['-C', root, 'ls-files', '-z', '--cached', '--', 'Mobile', 'Shared', 'Phone', 'Config', 'Mac', 'Engine'],
    { encoding: 'utf8', maxBuffer: 64 * 1024 * 1024 });
  if (result.status !== 0) return null;
  return new Set(result.stdout.split('\0').filter(Boolean));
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
const NATIVE_DIR = 'Mobile/modules/lipsync/ios';

/** Drops settings that only change how the binary looks or introduces itself. */
function trimConfig(config) {
  for (const k of ['backgroundColor', 'primaryColor', 'userInterfaceStyle', 'splash', 'icon', 'android', 'web', 'githubUrl']) delete config[k];
  if (config.ios) {
    for (const k of ['icon', 'backgroundColor', 'userInterfaceStyle', 'splash', 'appleTeamId', 'appStoreUrl']) delete config.ios[k];
    const plist = config.ios.infoPlist || {};
    for (const k of Object.keys(plist)) {
      // Whether a permission exists matters; its wording doesn't.
      if (/UsageDescription$/.test(k)) plist[k] = true;
      if (['LipSyncAppStoreURL', 'CFBundleDisplayName', 'CFBundleName'].includes(k)) delete plist[k];
    }
  }
  if (Array.isArray(config.plugins)) {
    config.plugins = config.plugins.map((p) => (Array.isArray(p) && p[0] === 'expo-splash-screen' ? p[0] : p));
  }
  return config;
}

/** Repository files that shape the native side of the app. */
function fingerprintFiles(env = process.env) {
  const { root } = S.layout(env);
  const tracked = trackedFiles(root);
  const counts = (f) => (!tracked || tracked.has(f)) && fs.existsSync(path.join(root, f)) && !JUNK.test(path.basename(f));
  const own = walk(root, NATIVE_DIR).filter((f) => counts(f) && !f.startsWith(`${NATIVE_DIR}/Generated/`));
  const inputs = nativeInputs(env).filter(counts);
  const script = 'Mobile/scripts/prepare-native.sh';
  const text = fs.existsSync(path.join(root, script)) ? fs.readFileSync(path.join(root, script), 'utf8') : '';
  const code = (f) => source.normalize(fs.readFileSync(path.join(root, f), 'utf8'));
  // Shared/ is copied wholesale, so keep only what the phone code can reach.
  const pooled = inputs.filter((f) => /^Shared\/[^/]+\.swift$/.test(f) && !text.includes(f));
  const roots = [...own, ...inputs.filter((f) => !pooled.includes(f))].filter((f) => f.endsWith('.swift'));
  const used = roots.length ? source.reachable(roots.map(code), pooled.map((f) => [f, code(f)])) : new Set(pooled);
  return [...new Set([...own, ...inputs.filter((f) => !pooled.includes(f) || used.has(f)),
    ...walk(root, 'Mobile/patches'), script, 'Mobile/modules/lipsync/expo-module.config.json'])].filter(counts).sort();
}

async function computeFingerprint(env) {
  const { root, mobile } = S.layout(env);
  const fp = createRequire(path.join(mobile, 'package.json'))('@expo/fingerprint');
  const files = fingerprintFiles(env);
  const extraSources = files.map((f) => ({
    type: 'contents', id: `lipsync:${f}`, reasons: ['lipsync'],
    contents: sha256(source.essence(f, fs.readFileSync(path.join(root, f)))),
  }));
  const tracked = trackedFiles(root);
  const strays = tracked ? walk(root, 'Mobile/plugins').filter((f) => !tracked.has(f)).map((f) => escapeGlob(f.slice(7))) : [];
  const K = fp.SourceSkips;
  const sourceSkips = ['ExpoConfigVersions', 'ExpoConfigRuntimeVersionIfString', 'ExpoConfigNames', 'ExpoConfigAndroidPackage',
    'ExpoConfigIosBundleIdentifier', 'ExpoConfigEASProject', 'ExpoConfigAssets', 'ExpoConfigExtraSection',
    'PackageJsonScriptsAll', 'GitIgnore', 'EasJson', 'Easignore', 'AutolinkingConfigPaths'].reduce((m, k) => m | K[k], 0);
  const pending = new Map();
  const fileHookTransform = (src, chunk, end) => {
    if (src.type === 'contents') {
      return src.id === 'expoConfig' ? JSON.stringify(trimConfig(JSON.parse(String(chunk)))) : chunk;
    }
    if (!/\.[cm]?[jt]s$/.test(src.filePath)) return chunk;
    const parts = pending.get(src.filePath) || [];
    if (chunk) parts.push(Buffer.from(chunk));
    pending.set(src.filePath, parts);
    if (!end) return null;
    pending.delete(src.filePath);
    return source.essence(src.filePath, Buffer.concat(parts));
  };
  const result = await fp.createFingerprintAsync(mobile, {
    platforms: ['ios'], silent: true, hashAlgorithm: 'sha256', extraSources, preset: 'balanced', sourceSkips, fileHookTransform,
    ignorePaths: ['ios/**/*', 'android/**/*', 'modules/lipsync/ios', 'modules/lipsync/ios/**/*', 'patches', 'patches/**/*',
      'ota/**/*', 'certs/**/*', 'runtime.json', '**/._*', '**/*.sw[a-p]', '**/*~', ...strays],
  });
  const sources = result.sources.filter((s) => s.hash)
    .map((s) => ({ id: s.type === 'package' ? `package:${s.name}` : (s.filePath || s.id), hash: s.hash }))
    .sort((a, b) => (a.id < b.id ? -1 : a.id > b.id ? 1 : a.hash < b.hash ? -1 : 1));
  return { hash: sha256(JSON.stringify(sources)), sources };
}

if (require.main === module) {
  computeFingerprint(process.env).then((r) => console.log(`\n${JSON.stringify(r)}`), (e) => { console.error(e.message); process.exit(1); });
}

module.exports = { buildEnv, expoConfig, exportUpdate, readExport, promotionBlocker, nativeInputs, fingerprint, fingerprintFiles, saveExport, loadExport, contentHash, fingerprintEnv, requireDeps };
