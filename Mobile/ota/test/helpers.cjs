'use strict';
// Throwaway keys, folders and a fake GitHub for the publisher tests.
const fs = require('fs');
const os = require('os');
const path = require('path');
const crypto = require('crypto');
const { spawnSync } = require('child_process');
const S = require('../lib/settings.cjs');
const keys = require('../lib/keys.cjs');
const { DirStore } = require('../lib/store.cjs');

const CLI = path.join(__dirname, '../cli.cjs');
const REPO = path.resolve(__dirname, '../../..');
const made = [];
process.on('exit', () => { for (const d of made) fs.rmSync(d, { recursive: true, force: true }); });

function temp() {
  const dir = fs.realpathSync(fs.mkdtempSync(path.join(os.tmpdir(), 'ota-test-')));
  made.push(dir);
  return dir;
}

function write(file, data) {
  fs.mkdirSync(path.dirname(file), { recursive: true });
  fs.writeFileSync(file, data);
}

const cache = {};
function keypair(name) {
  if (!cache[name]) {
    const k = keys.generate(`test ${name}`, { bits: 2048, years: 1 });
    cache[name] = { ...k, cert: S.parseCertificate(k.certPem, name) };
  }
  return cache[name];
}

/** An environment with nothing inherited from the caller or from CI. */
function cleanEnv(extra = {}) {
  return {
    PATH: `${path.dirname(process.execPath)}${path.delimiter}${process.env.PATH}`,
    HOME: temp(), TMPDIR: os.tmpdir(),
    GIT_CONFIG_GLOBAL: '/dev/null', GIT_CONFIG_NOSYSTEM: '1',
    GIT_AUTHOR_NAME: 't', GIT_AUTHOR_EMAIL: 't@example.com', GIT_COMMITTER_NAME: 't', GIT_COMMITTER_EMAIL: 't@example.com',
    ...extra,
  };
}

function context(dir = temp()) {
  const clock = { now: 1_800_000_000_000 };
  const logs = [];
  return {
    clock, logs,
    store: new DirStore(dir, (ch) => S.githubBase('o/r', ch)),
    signer: keypair, cert: (ch) => keypair(ch).cert,
    now: () => (clock.now += 1000), log: (l) => logs.push(l),
  };
}

function update(text, assets = [], runtime = 1) {
  return {
    bundle: Buffer.from(`bundle ${text}`),
    assets: assets.map((a) => ({ data: Buffer.from(a), ext: 'png', key: crypto.createHash('md5').update(a).digest('hex') })),
    expoClient: { name: 'LipSync Lab', runtimeVersion: `lab-${runtime}` },
    promotion: { expoClient: { name: 'LipSync', runtimeVersion: `release-${runtime}` } },
  };
}

const FAKE_EXPO = `
const fs = require('fs'), path = require('path');
const args = process.argv.slice(2);
const ch = process.env.LIPSYNC_CHANNEL;
const { runtime } = JSON.parse(fs.readFileSync('runtime.json', 'utf8'));
if (process.env.OTA_PRIVATE_KEY || process.env.OTA_LAB_PRIVATE_KEY || process.env.RELEASES_TOKEN) { console.error('secret leaked'); process.exit(1); }
if (args[0] === 'config') {
  console.log(JSON.stringify({ name: ch, runtimeVersion: ch + '-' + runtime, ios: { infoPlist: { LipSyncChannel: ch } } }));
} else {
  const dir = args[args.indexOf('--output-dir') + 1];
  fs.mkdirSync(dir, { recursive: true });
  const t = fs.mkdtempSync(path.join(require('os').tmpdir(), 'expo-bundler-'));
  fs.writeFileSync(path.join(t, 'index.js'), fs.readFileSync('src/App.tsx'));
  require('child_process').execFileSync(path.join(process.env.REACT_NATIVE_OVERRIDE_HERMES_DIR, 'build/bin/hermesc'), ['-emit-binary', '-out', path.join(t, 'index.hbc'), path.join(t, 'index.js'), '-O']);
  fs.copyFileSync(path.join(t, 'index.hbc'), path.join(dir, 'main.hbc'));
  fs.rmSync(t, { recursive: true });
  fs.writeFileSync(path.join(dir, 'abc123'), 'image');
  fs.writeFileSync(path.join(dir, 'metadata.json'), JSON.stringify({ fileMetadata: { ios: { bundle: 'main.hbc', assets: [{ path: 'abc123', ext: 'png' }] } } }));
}`;

const FAKE_FINGERPRINT = `
const crypto = require('crypto');
exports.SourceSkips = {};
exports.createFingerprintAsync = async (root, o) => {
  const h = (v) => crypto.createHash('sha256').update(v).digest('hex');
  const sources = o.extraSources.map((s) => ({ ...s, hash: h(s.contents) }));
  const env = Object.entries(process.env).filter(([k]) => /^(LIPSYNC_(?!OTA_ROOT)|EXPO_|APPLE_|NODE_ENV)/.test(k)).sort();
  sources.push({ type: 'contents', id: 'env', hash: h(JSON.stringify(env)) });
  return { hash: h(JSON.stringify(sources.map((s) => [s.id, s.hash]))), sources };
};`;

/** A scratch repository with a fake Expo and a fake gh. */
function project({ certs = true, fingerprint = '' } = {}) {
  const base = temp();
  const root = path.join(base, 'repo');
  const ghDir = path.join(base, 'gh');
  const bin = path.join(base, 'bin');
  const env = cleanEnv({ LIPSYNC_OTA_ROOT: root, LIPSYNC_OTA_KEY_DIR: path.join(base, 'keys'), FAKE_GH_DIR: ghDir, GITHUB_REPOSITORY: 'o/src', RUNNER_TEMP: base });
  env.PATH = `${bin}${path.delimiter}${env.PATH}`;
  const file = (rel, data) => write(path.join(root, rel), data);
  file('.gitignore', '.build/\nnode_modules/\n');
  file('Config/release.env', 'LIPSYNC_RELEASES_REPO=o/r\nLIPSYNC_BUNDLE_ID_PREFIX=com.example\n');
  file('Shared/Core.swift', 'struct Core {}\n');
  file('Mobile/package.json', '{}');
  file('Mobile/runtime.json', JSON.stringify({ runtime: 1, fingerprint }));
  file('Mobile/patches/expo-updates+1.0.0.patch', 'patch');
  file('Mobile/src/App.tsx', 'export default 1;');
  file('Mobile/node_modules/expo/bin/cli', FAKE_EXPO);
  file('Mobile/node_modules/@expo/fingerprint/index.js', FAKE_FINGERPRINT);
  file('Mobile/node_modules/react-native/package.json', '{}');
  for (const b of ['osx-bin', 'linux64-bin']) {
    const h = `Mobile/node_modules/react-native/sdks/hermesc/${b}/hermesc`;
    // Like the real compiler, the output includes the input path as given.
    file(h, `#!/bin/sh\n{ printf '\\306\\037\\274\\003\\301\\003\\031\\037%s' "$4"; cat "$4"; } > "$3"\n`);
    fs.chmodSync(path.join(root, h), 0o755);
  }
  file('Mobile/node_modules/expo-updates/ios/EXUpdates/LipSyncOTA.swift', '');
  fs.mkdirSync(path.join(root, 'Mobile/certs'), { recursive: true });
  if (certs) for (const ch of S.CHANNELS) {
    file(`Mobile/certs/${ch}.crt`, keypair(ch).certPem);
    keys.writeSecret(path.join(env.LIPSYNC_OTA_KEY_DIR, `${ch}.key`), keypair(ch).privatePem);
  }
  write(path.join(ghDir, 'state.json'), JSON.stringify({ next: 0, releases: [], repo: { visibility: 'PUBLIC', viewerPermission: 'WRITE', isEmpty: false } }));
  write(path.join(bin, 'gh'), `#!/bin/sh\nexec "${process.execPath}" "${path.join(__dirname, 'fake-gh.cjs')}" "$@"\n`);
  fs.chmodSync(path.join(bin, 'gh'), 0o755);

  const git = (...args) => {
    const r = spawnSync('git', ['-C', root, ...args], { env, encoding: 'utf8' });
    if (r.status !== 0) throw new Error(r.stderr);
    return r.stdout.trim();
  };
  const commit = (msg = 'private subject') => {
    git('add', '-A'); git('commit', '-q', '--allow-empty', '-m', msg);
    if (git('symbolic-ref', '--short', 'HEAD') === 'main') git('update-ref', 'refs/remotes/origin/main', 'HEAD');
  };
  git('init', '-q', '-b', 'main');
  commit();

  const ota = (args, extra = {}) => {
    const r = spawnSync(process.execPath, [CLI, ...args], { env: { ...env, ...extra }, encoding: 'utf8', cwd: root, timeout: 60000 });
    return { code: r.status, out: r.stdout + r.stderr, stdout: r.stdout };
  };
  const ok = (args, extra) => {
    const r = ota(args, extra);
    if (r.code !== 0) throw new Error(`ota ${args.join(' ')} failed:\n${r.out}`);
    return r.out;
  };
  const gh = {
    dir: ghDir,
    state: () => JSON.parse(fs.readFileSync(path.join(ghDir, 'state.json'), 'utf8')),
    set: (patch) => fs.writeFileSync(path.join(ghDir, 'state.json'), JSON.stringify({ ...gh.state(), ...patch })),
    calls: () => (fs.existsSync(path.join(ghDir, 'calls')) ? fs.readFileSync(path.join(ghDir, 'calls'), 'utf8').trim().split('\n').map((l) => JSON.parse(l)) : []),
    drop: (tag, name) => { const st = gh.state(); const r = st.releases.find((x) => x.tag === tag); r.assets = r.assets.filter((a) => a.name !== name); gh.set(st); },
    asset: (tag, name) => {
      const a = gh.state().releases.find((r) => r.tag === tag)?.assets.find((x) => x.name === name);
      return a ? fs.readFileSync(path.join(ghDir, `blob-${a.id}`)) : null;
    },
  };
  const runtime = () => JSON.parse(fs.readFileSync(path.join(root, 'Mobile/runtime.json'), 'utf8'));
  return { base, root, env, file, git, commit, ota, ok, gh, runtime };
}

module.exports = { CLI, REPO, temp, write, keypair, cleanEnv, context, update, project };
