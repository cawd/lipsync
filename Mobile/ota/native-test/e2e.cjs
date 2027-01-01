#!/usr/bin/env node
'use strict';
// End-to-end OTA checks on an iOS simulator. Run through e2e.sh.
//   node e2e.cjs <simulator udid> <path to .app>
const assert = require('assert');
const crypto = require('crypto');
const fs = require('fs');
const os = require('os');
const path = require('path');
const { execFileSync } = require('child_process');
const S = require('../lib/settings.cjs');
const build = require('../lib/build.cjs');
const server = require('../lib/server.cjs');
const { Channel } = require('../lib/release.cjs');

const [udid, app] = process.argv.slice(2);
const env = server.testEnv();
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const simctl = (args, extra = {}) => execFileSync('xcrun', ['simctl', ...args], { encoding: 'utf8', env: { ...process.env, ...extra }, stdio: ['ignore', 'pipe', 'pipe'] }).trim();
const plist = (key) => execFileSync('/usr/libexec/PlistBuddy', ['-c', `Print :${key}`, path.join(app, 'Info.plist')], { encoding: 'utf8' }).trim();

const bundleId = plist('CFBundleIdentifier');
const channel = plist('LipSyncChannel');
const requests = [];
const store = server.testStore(env);
const ctx = { store, signer: (c) => server.testSigner(c, env), cert: (c) => server.testSigner(c, env).cert, log: console.log };
const feed = () => new Channel(ctx, channel, S.readRuntime().runtime).load();
let docs, support, update;

function exportProbe() {
  const { mobile } = S.layout();
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'lipsync-probe-'));
  fs.mkdirSync(path.join(dir, 'assets'));
  execFileSync(process.execPath, ['node_modules/expo/bin/cli', 'export:embed', '--entry-file', path.join(__dirname, 'probe.tsx'),
    '--platform', 'ios', '--dev', 'false', '--bytecode', '--bundle-output', path.join(dir, 'main.hbc'), '--assets-dest', path.join(dir, 'assets')],
  { cwd: mobile, env: build.buildEnv(channel, env), stdio: ['ignore', 'ignore', 'inherit'] });
  const assets = fs.readdirSync(path.join(dir, 'assets'), { recursive: true })
    .map((f) => path.join(dir, 'assets', f)).filter((f) => fs.statSync(f).isFile())
    .map((f) => { const data = fs.readFileSync(f); return { data, ext: path.extname(f).slice(1), key: crypto.createHash('md5').update(data).digest('hex') }; });
  const bundle = fs.readFileSync(path.join(dir, 'main.hbc'));
  fs.rmSync(dir, { recursive: true, force: true });
  return { bundle, assets, expoClient: build.expoConfig(channel, env) };
}

const publish = (message, probe = 'healthy') => feed().publish(update, { message, probe });
const json = (file) => { try { return JSON.parse(fs.readFileSync(file, 'utf8')); } catch { return null; } };
const guard = () => json(path.join(support, 'LipSyncUpdates/guard.json')) || { quarantined: [] };

async function until(what, fn, ms = 30000) {
  const end = Date.now() + ms;
  for (;;) {
    const value = fn();
    if (value) return value;
    if (Date.now() > end) throw new Error(`Timed out waiting for ${what}`);
    await sleep(250);
  }
}

function stop() { try { simctl(['terminate', udid, bundleId]); } catch { /* not running */ } }
const clear = () => { for (const f of fs.readdirSync(docs)) if (f.startsWith('probe-') && f !== 'probe-embedded') fs.rmSync(path.join(docs, f)); };
async function launch(extra = {}) {
  stop();
  clear();
  simctl(['launch', udid, bundleId], extra);
}
const launched = (test, what) => until(what, () => { const l = json(path.join(docs, 'probe-launch.json')); return l && test(l.status) ? l : null; });
const running = (entry) => launched((s) => s.updateId === entry.id, `update "${entry.info.message}"`);
const embedded = () => launched((s) => s.embedded, 'the embedded bundle');

async function command(name) {
  fs.rmSync(path.join(docs, 'probe-reply.json'), { force: true });
  fs.writeFileSync(path.join(docs, 'probe-command'), name);
  return until(`reply to ${name}`, () => json(path.join(docs, 'probe-reply.json')));
}

/** Waits for the launch check to finish, then checks again. */
async function settled() {
  await until('the launch check', () => { const s = requests.length; return s > 0; });
  await sleep(1500);
  return command('check');
}

async function step(name, fn) {
  const start = Date.now();
  requests.length = 0;
  await fn();
  console.log(`ok  ${name} (${((Date.now() - start) / 1000).toFixed(1)}s)`);
}

async function main() {
  fs.rmSync(store.dir, { recursive: true, force: true });
  server.setFault('none', env);
  update = exportProbe();
  assert(update.assets.length > 0, 'probe has an asset');
  const all = [];
  const http = server.createServer(env, (line) => { requests.push(line); all.push(line); });
  await new Promise((r, j) => http.once('error', j).listen(S.testPort(env), '127.0.0.1', r));
  try { simctl(['uninstall', udid, bundleId]); } catch { /* fresh */ }
  simctl(['install', udid, app]);
  const home = simctl(['get_app_container', udid, bundleId, 'data']);
  docs = path.join(home, 'Documents');
  support = path.join(home, 'Library/Application Support');
  fs.mkdirSync(docs, { recursive: true });

  let one, two;
  await step('embedded bundle runs with an empty feed', async () => {
    await launch();
    const l = await embedded();
    assert.strictEqual(l.mocked, false);
    assert.strictEqual(l.status.enabled, true);
    assert.strictEqual(l.status.runtime, feed().rv);
    assert.strictEqual(l.status.rolledBackFrom, null);
    assert.strictEqual((await settled()).state, 'idle');
    assert.deepStrictEqual(await command('apply'), { applied: false });
  });

  for (const fault of ['bad-signature', 'unsigned', 'wrong-channel', 'wrong-runtime', 'no-hash', 'tampered-asset']) {
    await step(`${fault} is rejected`, async () => {
      one = one || publish('one');
      server.setFault(fault, env);
      assert.strictEqual((await command('check')).state, 'error');
      assert.deepStrictEqual(await command('apply'), { applied: false });
    });
  }
  server.setFault('none', env);

  await step('signed update downloads and applies on the next launch', async () => {
    assert.strictEqual((await command('check')).state, 'ready');
    await until('status event', () => (json(path.join(docs, 'probe-events.json')) || []).includes('ready'));
    await launch();
    const { status } = await running(one);
    assert.strictEqual(status.embedded, false);
    assert.strictEqual(status.extra.message, 'one');
    assert(Math.abs(Date.parse(status.createdAt) - one.time) <= 1, 'createdAt');
    assert.strictEqual(guard().trial.id, one.id);
    await until('trial to pass', () => !guard().trial, 15000);
  });

  await step('update applies on return from background', async () => {
    two = publish('two');
    await launch({ SIMCTL_CHILD_LIPSYNC_OTA_APPLY_AFTER: '1' });
    await running(one);
    assert.strictEqual((await command('check')).state, 'ready');
    assert(guard().trial, 'still on trial');
    simctl(['launch', udid, 'com.apple.Preferences']);
    await until('the app to enter the background', () => !guard().trial);
    await sleep(2000);
    simctl(['launch', udid, bundleId]);
    await running(two);
  });

  await step('manual rollback', async () => {
    const { entry } = feed().rollback();
    assert.strictEqual((await command('check')).state, 'ready');
    clear();
    fs.writeFileSync(path.join(docs, 'probe-command'), 'apply');
    const { status } = await running(entry);
    assert.strictEqual(status.extra.rolledBackFrom, two.id);
    one = entry;
  });

  for (const mode of ['crash-load', 'crash-render', 'crash-late', 'fatal', 'silent']) {
    await step(`${mode} update rolls back`, async () => {
      const bad = publish(mode, mode);
      assert.strictEqual((await command('check')).state, 'ready');
      await launch();
      const { status } = await running(one);
      assert.strictEqual(status.rolledBackFrom, bad.id);
      assert(guard().quarantined.includes(bad.id));
      assert.strictEqual((await settled()).state, 'idle');
    });
  }

  await step('two launches killed in the foreground roll back', async () => {
    const bad = publish('killed', 'silent');
    assert.strictEqual((await command('check')).state, 'ready');
    for (let i = 0; i < 2; i++) { await launch(); await running(bad); }
    await launch();
    assert.strictEqual((await running(one)).status.rolledBackFrom, bad.id);
  });

  await step('rollback to embedded', async () => {
    feed().rollback({ embedded: true });
    assert.strictEqual((await command('check')).state, 'ready');
    await launch();
    await embedded();
    assert.strictEqual((await settled()).state, 'idle');
  });

  await step('failing embedded bundle keeps the app alive and recovers', async () => {
    stop();
    fs.writeFileSync(path.join(docs, 'probe-embedded'), 'crash-render');
    await launch();
    assert.strictEqual((await embedded()).mode, 'crash-render');
    await sleep(4000);
    assert(simctl(['spawn', udid, 'launchctl', 'list']).includes(bundleId), 'app is still running');
    if (process.env.LIPSYNC_OTA_SHOT) simctl(['io', udid, 'screenshot', process.env.LIPSYNC_OTA_SHOT]);
    const fix = publish('fix');
    await launch();
    await embedded();
    assert.strictEqual((await settled()).state, 'ready');
    await launch();
    await running(fix);
  });

  assert(!all.some((r) => r.includes('LEAKED')), 'no identifying headers');
  stop();
  http.close();
  http.closeAllConnections();
  console.log('All OTA end-to-end checks passed');
}

main().catch((e) => {
  console.error(e);
  console.error('Recent requests:\n' + requests.slice(-12).join('\n'));
  if (docs) console.error('Guard:', JSON.stringify(guard()), '\nLaunch:', fs.existsSync(path.join(docs, 'probe-launch.json')) ? fs.readFileSync(path.join(docs, 'probe-launch.json'), 'utf8') : 'none');
  process.exit(1);
});
