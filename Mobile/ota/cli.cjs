#!/usr/bin/env node
'use strict';
// scripts/ota. See docs/ota.md.
const fs = require('fs');
const path = require('path');
const readline = require('readline');
const { spawnSync } = require('child_process');
const { parseArgs } = require('util');
const S = require('./lib/settings.cjs');
const keys = require('./lib/keys.cjs');
const build = require('./lib/build.cjs');
const server = require('./lib/server.cjs');
const { Channel, promote, RESERVED } = require('./lib/release.cjs');
const { DirStore, GitHubStore, run } = require('./lib/store.cjs');

const HELP = `Over-the-air updates for the LipSync iPhone app. See docs/ota.md.

  scripts/ota publish lab|release [-m "message"]   Build, sign and publish this commit
  scripts/ota promote [--id ID]                    Ship the current lab update to release
  scripts/ota rollback lab|release [--embedded | --to ID]
                                                   Return to the previous good update
  scripts/ota status [lab|release]                 Show what is live and recent history
  scripts/ota keygen [lab|release] [--upload]      Create signing keys without printing them
  scripts/ota doctor                               Check that publishing is set up
  scripts/ota fingerprint [--check | --record | --bump]

Options
  --runtime N      Target runtime N (rollback, promote, status; publish needs a matching checkout)
  --dry-run        Build and sign with a throwaway key; nothing is uploaded
  --local          Sign on this machine with the keys from keygen
  --remote         Run on GitHub Actions (the default when available)
  --yes, -y        Skip the confirmation for release
  --extra JSON     Extra values for the app, in UpdateStatus.extra
  --allow-dirty    Publish uncommitted changes to lab
  --force          Publish even if the bundle is unchanged

Testing
  scripts/ota serve                 Start a local update server with throwaway keys
  scripts/ota <command> --test      Act on that server
  scripts/ota fault <${server.FAULTS.join('|')}>
`;

const CHECKLIST = `Before releasing an iPhone update (Apple DPLA 3.3.1(B), App Review 2.5.2):
  [ ] It stays within LipSync's advertised purpose as a lip-reading companion.
  [ ] It uses only public APIs.
  [ ] It adds no storefront and no way to load other code.
  [ ] It never evaluates remote or Mac-supplied strings as code.
  [ ] It has no hidden switches that change behavior for App Review.
  [ ] Data it stores can still be read by older versions.
`;

const log = (line = '') => console.log(line);
const inActions = () => process.env.GITHUB_ACTIONS === 'true';
const warn = (line) => console.error(inActions() ? `::warning::${line}` : `warning: ${line}`);

function git(...args) {
  return run('git', ['-C', S.layout().root, ...args], { allowFail: true });
}

// ---------------------------------------------------------------- keys

const keyPath = (ch, dir = S.layout().keys) => path.join(dir, `${ch}.key`);
const hasLocalKey = (ch) => !!process.env[S.SECRETS[ch]] || fs.existsSync(keyPath(ch));

function requireCert(ch) {
  const found = S.readCertificate(ch);
  if (!found) S.fail(`No ${ch} certificate at Mobile/certs/${ch}.crt. Run scripts/ota keygen.`);
  return found.cert;
}

function loadSigner(ch) {
  if (S.isTest()) return server.testSigner(ch);
  const cert = requireCert(ch);
  const name = S.SECRETS[ch];
  let text = process.env[name], what = name;
  if (!text) {
    if (inActions() || !fs.existsSync(keyPath(ch))) S.fail(`No ${ch} signing key. Set ${name} or restore ${keyPath(ch)}.`);
    what = keyPath(ch);
    if (fs.statSync(what).mode & 0o077) warn(`${what} is readable by other users. Run chmod 600 on it.`);
    text = fs.readFileSync(what, 'utf8');
  }
  return keys.signer(keys.parsePrivateKey(text, what), cert, `${what} for ${ch}`);
}

function realish(p) {
  let head = path.resolve(p); const tail = [];
  while (!fs.existsSync(head)) { tail.unshift(path.basename(head)); head = path.dirname(head); }
  return path.join(fs.realpathSync(head), ...tail);
}

function sourceRepo() {
  if (process.env.GITHUB_REPOSITORY) return process.env.GITHUB_REPOSITORY;
  const m = /github\.com[:/]([\w.-]+\/[\w.-]+?)(?:\.git)?$/.exec(git('remote', 'get-url', 'origin').text);
  return m ? m[1] : 'cawd/lipsync';
}

function keygen(args, opts) {
  if (S.isTest()) S.fail('Test keys are created by scripts/ota serve');
  if (inActions()) S.fail('Run keygen on your own computer so you keep a backup');
  const channels = args[0] ? [S.channel(args[0])] : S.CHANNELS;
  const l = S.layout();
  const dir = realish(opts.dir || l.keys);
  const inside = path.relative(realish(l.root), dir);
  if (!inside.startsWith('..') && !path.isAbsolute(inside)) S.fail('Keep private keys outside the repository');
  for (let d = dir; d !== path.dirname(d); d = path.dirname(d)) {
    if (fs.existsSync(path.join(d, '.git'))) S.fail(`${dir} is inside a git repository. Choose another --dir.`);
  }
  // Check everything before creating anything.
  const plan = channels.map((ch) => {
    const key = keyPath(ch, dir), cert = S.certPath(ch);
    const hasKey = fs.existsSync(key), hasCert = fs.existsSync(cert);
    if (hasCert && !hasKey) S.fail(`${cert} exists but ${key} doesn't. Restore the key from your backup. Replacing it cuts off installed apps until they get a new App Store build.`);
    if (hasKey && !hasCert) S.fail(`${key} exists but ${cert} doesn't. Restore the certificate from git.`);
    if (hasKey) keys.signer(keys.parsePrivateKey(fs.readFileSync(key, 'utf8'), key), requireCert(ch), key);
    return { ch, key, cert, exists: hasKey };
  });
  fs.mkdirSync(dir, { recursive: true, mode: 0o700 });
  fs.mkdirSync(l.certs, { recursive: true });
  for (const { ch, key, cert, exists } of plan) {
    if (exists) { log(`${ch}: keys already exist and match`); continue; }
    log(`${ch}: generating a key…`);
    const made = keys.generate(`LipSync OTA ${ch}`);
    keys.writeSecret(key, made.privatePem);
    fs.writeFileSync(cert, made.certPem, { flag: 'wx' });
    log(`${ch}: private key saved to ${key}`);
    log(`${ch}: public certificate saved to ${path.relative(l.root, cert)}`);
  }
  S.assertDistinct();
  const repo = sourceRepo();
  const upload = (p) => `gh secret set ${S.SECRETS[p.ch]} -R ${repo} < '${p.key}'`;
  let uploaded = false;
  if (opts.upload) {
    for (const p of plan) {
      const result = run('gh', ['secret', 'set', S.SECRETS[p.ch], '-R', repo], { input: fs.readFileSync(p.key), allowFail: true });
      if (!result.ok) S.fail(`Could not store ${S.SECRETS[p.ch]} in ${repo}. Check \`gh auth status\` and rerun with --upload.`);
      log(`Stored ${S.SECRETS[p.ch]} as a secret in ${repo}`);
    }
    uploaded = true;
  }
  log('\nNext:');
  if (!uploaded) {
    log('  1. Store the keys as GitHub secrets: scripts/ota keygen --upload');
    log('     or one at a time:');
    for (const p of plan) log(`       ${upload(p)}`);
  }
  log(`  ${uploaded ? 1 : 2}. Back up ${dir} offline, for example in a password manager.`);
  log(`  ${uploaded ? 2 : 3}. Commit Mobile/certs/*.crt and ship an App Store build that contains them.`);
}

// ---------------------------------------------------------------- context

function context() {
  if (S.isTest()) {
    server.ensureTestKeys();
    return { store: server.testStore(), signer: loadSigner, cert: (ch) => S.readCertificate(ch).cert, log };
  }
  S.assertDistinct();
  return { store: new GitHubStore(S.releasesRepo()), signer: loadSigner, cert: requireCert, log };
}

function dryContext(ch) {
  const dir = path.join(S.layout().root, '.build/ota-dry-run');
  fs.rmSync(dir, { recursive: true, force: true });
  const signer = keys.throwawaySigner();
  const repo = S.releasesRepo();
  return { dir, store: new DirStore(dir, () => S.githubBase(repo, ch)), signer: () => signer, cert: () => signer.cert, log };
}

function workflowAvailable() {
  return run('gh', ['api', `repos/${sourceRepo()}/contents/.github/workflows/ota.yml`, '--jq', '.name'], { allowFail: true }).ok;
}

/** True when this command should run on GitHub Actions. */
function useRemote(ch, opts) {
  if (opts.local && opts.remote) S.fail('Choose --local or --remote');
  if (inActions() || S.isTest() || opts['dry-run'] || opts.local) return false;
  if (opts.remote || !hasLocalKey(ch)) return true;
  if (opts['allow-dirty'] || opts.extra || opts.force) return false;
  return workflowAvailable();
}

function dispatch(action, ch, opts) {
  if (opts['allow-dirty'] || opts.extra || opts.force) S.fail('--allow-dirty, --extra and --force need --local');
  const repo = sourceRepo();
  if (!run('gh', ['auth', 'status'], { allowFail: true }).ok) {
    S.fail('Sign in with `gh auth login` to run this on GitHub Actions.' +
      (action === 'publish' && ch === 'release' ? ' You can also push a tag: git tag ota-v1.2.3 && git push origin ota-v1.2.3' : ''));
  }
  let ref = 'main';
  if (action === 'publish') {
    ref = git('symbolic-ref', '--short', '-q', 'HEAD').text;
    if (!ref) S.fail('Check out a branch first');
    const head = git('rev-parse', 'HEAD').text;
    const remote = git('ls-remote', 'origin', `refs/heads/${ref}`).text.split(/\s/)[0];
    if (remote !== head) S.fail(`${ref} on GitHub doesn't match this checkout. Push or pull first.`);
    if (dirty()) S.fail('Commit and push your changes first');
  }
  const fields = { action, channel: ch, publish: 'true' };
  if (opts.message) fields.message = opts.message;
  if (opts.runtime) fields.runtime = String(S.parseRuntime(opts.runtime));
  if (opts.embedded) fields.target = 'embedded';
  if (opts.to || opts.id) fields.target = opts.to || opts.id;
  const started = new Date(Date.now() - 5000).toISOString();
  run('gh', ['workflow', 'run', 'ota.yml', '-R', repo, '--ref', ref, ...Object.entries(fields).flatMap(([k, v]) => ['-f', `${k}=${v}`])]);
  log(`Started ${action} for ${ch} on GitHub Actions.`);
  for (let i = 0; i < 15; i++) {
    spawnSync('sleep', ['2']);
    const found = run('gh', ['run', 'list', '-R', repo, '--workflow', 'ota.yml', '--event', 'workflow_dispatch',
      '--created', `>=${started}`, '--limit', '1', '--json', 'databaseId', '--jq', '.[0].databaseId // empty'], { allowFail: true }).text;
    if (found) {
      const watched = spawnSync('gh', ['run', 'watch', found, '-R', repo, '--exit-status'], { stdio: 'inherit' });
      if (watched.status !== 0) S.fail(`The run failed. See gh run view ${found} -R ${repo} --log-failed`);
      return;
    }
  }
  log(`Follow it at https://github.com/${repo}/actions/workflows/ota.yml`);
}

async function confirm(question, opts) {
  if (opts.yes || opts['dry-run'] || inActions() || S.isTest() || !process.stdin.isTTY) return;
  const rl = readline.createInterface({ input: process.stdin, output: process.stdout });
  const answer = await new Promise((r) => rl.question(`${question} [y/N] `, r));
  rl.close();
  if (!/^y(es)?$/i.test(answer.trim())) S.fail('Cancelled');
}

const dirty = () => !!git('status', '--porcelain', '--', 'Mobile', 'Shared', 'Phone').text;
const short = (id) => id.slice(0, 8);
function describe(e) {
  const when = new Date(e.time).toISOString().replace('T', ' ').slice(0, 16) + 'Z';
  const what = e.embedded ? 'embedded' : (e.info.kind || 'publish');
  const commit = e.info.commit ? ` ${e.info.commit.slice(0, 7)}` : '';
  return `${short(e.id)}  ${when}  ${what.padEnd(8)}${commit}  ${e.info.message || ''}`.trimEnd();
}
const targetRuntime = (opts) => (opts.runtime ? S.parseRuntime(opts.runtime) : S.readRuntime().runtime);

// ---------------------------------------------------------------- fingerprint

function writeRuntime(data) { fs.writeFileSync(S.layout().runtime, JSON.stringify(data, null, 2) + '\n'); }

async function checkFingerprint({ strict }) {
  const recorded = S.readRuntime();
  if (!recorded.fingerprint) {
    const text = 'No native fingerprint is recorded in Mobile/runtime.json. Run scripts/ota fingerprint --record.';
    if (strict) S.fail(text);
    warn(text);
    return '';
  }
  const { hash } = await build.fingerprint();
  if (hash !== recorded.fingerprint) {
    S.fail(`Native code changed since runtime ${recorded.runtime} was recorded. Installed apps can't run this safely. ` +
      'Run scripts/ota fingerprint --bump and ship a new App Store build. ' +
      `If runtime ${recorded.runtime} has never shipped, use --record --force.`);
  }
  return hash;
}

async function fingerprintCommand(opts) {
  const recorded = S.readRuntime();
  if (opts.check) {
    if (await checkFingerprint({ strict: false })) log(`Native fingerprint matches runtime ${recorded.runtime}`);
    return;
  }
  const { hash, sources } = await build.fingerprint();
  if (opts.sources) for (const s of sources) log(`${s.hash.slice(0, 12)}  ${s.id}`);
  if (opts.bump) {
    if (hash === recorded.fingerprint && !opts.force) S.fail('Native code has not changed. Add --force to bump anyway.');
    writeRuntime({ runtime: recorded.runtime + 1, fingerprint: hash });
    log(`Runtime is now ${recorded.runtime + 1}. Commit Mobile/runtime.json and ship a new App Store build.`);
  } else if (opts.record) {
    if (recorded.fingerprint && recorded.fingerprint !== hash && !opts.force) {
      S.fail(`Runtime ${recorded.runtime} already has a fingerprint. Use --bump, or --record --force if it never shipped.`);
    }
    writeRuntime({ runtime: recorded.runtime, fingerprint: hash });
    log(`Recorded the fingerprint for runtime ${recorded.runtime}. Commit Mobile/runtime.json.`);
  } else {
    log(`runtime ${recorded.runtime}\nrecorded ${recorded.fingerprint || '(none)'}\ncurrent  ${hash}`);
  }
}

// ---------------------------------------------------------------- commands

function extraInfo(text) {
  if (!text) return {};
  let value;
  try { value = JSON.parse(text); } catch { S.fail('--extra must be JSON'); }
  if (!value || typeof value !== 'object' || Array.isArray(value)) S.fail('--extra must be a JSON object');
  const clash = Object.keys(value).find((k) => RESERVED.includes(k));
  if (clash) S.fail(`--extra cannot set "${clash}"`);
  return value;
}

async function publishCommand(args, opts) {
  const ch = S.channel(args[0] || S.fail('Name a channel: scripts/ota publish lab|release'));
  const runtime = targetRuntime(opts);
  const here = S.readRuntime().runtime;
  if (runtime !== here) S.fail(`This checkout is runtime ${here}. Check out a branch for runtime ${runtime} to publish to it.`);
  const extra = extraInfo(opts.extra);
  const trial = opts['dry-run'] || S.isTest();
  if (ch === 'release') log(CHECKLIST);
  if (useRemote(ch, opts)) {
    if (ch === 'release') await confirm('Publish to every iPhone?', opts);
    return dispatch('publish', ch, opts);
  }
  const isDirty = dirty();
  if (isDirty && !trial && (ch === 'release' || !opts['allow-dirty'])) {
    S.fail(ch === 'release' ? 'Commit your changes before publishing to release' : 'Commit your changes first, or add --allow-dirty');
  }
  const ctx = opts['dry-run'] ? dryContext(ch) : context();
  ctx.signer(ch);
  ctx.store.check();
  S.assertPatched();
  build.requireDeps(process.env);
  const fingerprint = await checkFingerprint({ strict: !trial });
  if (ch === 'release') await confirm('Publish to every iPhone?', opts);
  const update = build.exportUpdate(ch);
  if (update.expoClient.runtimeVersion !== S.runtimeVersion(ch, runtime)) S.fail('app.config.ts reports a different runtime version');
  const target = new Channel(ctx, ch, runtime).load();
  const { assetHash } = require('./lib/feed.cjs');
  if (!opts.force && target.current && !target.current.embedded && target.current.json.launchAsset.hash === assetHash(update.bundle)) {
    log(`${target.rv} already runs this bundle (${short(target.current.id)}). Nothing to publish.`);
    return;
  }
  const info = { ...extra, message: (opts.message || git('log', '-1', '--format=%s').text).slice(0, 200), commit: git('rev-parse', 'HEAD').text };
  if (fingerprint) info.fingerprint = fingerprint;
  if (isDirty && !S.isTest()) info.dirty = true;
  if (opts.version) info.version = opts.version;
  const entry = target.publish(update, info);
  report(opts['dry-run'] ? `Dry run written to ${ctx.dir}` : `Published to ${target.rv}`, entry, target);
}

function report(title, entry, target) {
  log(`\n${title}\n  ${describe(entry)}\n  ${target.base}/${S.feedName(target.rv)}`);
  if (process.env.GITHUB_STEP_SUMMARY) {
    fs.appendFileSync(process.env.GITHUB_STEP_SUMMARY, `### ${title}\n\n\`${describe(entry).replace(/`/g, "'")}\`\n`);
  }
}

async function promoteCommand(args, opts) {
  if (args[0] && args[0] !== 'release') S.fail('Promotion goes from lab to release: scripts/ota promote');
  const runtime = targetRuntime(opts);
  log(CHECKLIST);
  if (useRemote('release', opts)) {
    await confirm('Promote the lab update to every iPhone?', opts);
    return dispatch('promote', 'release', opts);
  }
  const ctx = context();
  ctx.signer('release');
  ctx.store.check();
  const from = new Channel(ctx, 'lab', runtime).load();
  const to = new Channel(ctx, 'release', runtime).load();
  const source = opts.id ? from.find(opts.id) : from.current;
  if (source) {
    log(`Promoting ${describe(source)}`);
    await confirm('Promote this to every iPhone?', opts);
  }
  report(`Promoted to ${to.rv}`, promote(from, to, { id: opts.id, message: opts.message }), to);
}

async function rollbackCommand(args, opts) {
  const ch = S.channel(args[0] || S.fail('Name a channel: scripts/ota rollback lab|release'));
  if (opts.embedded && opts.to) S.fail('Choose --embedded or --to');
  const runtime = targetRuntime(opts);
  if (useRemote(ch, opts)) {
    if (ch === 'release') await confirm('Roll back the release update?', opts);
    return dispatch('rollback', ch, opts);
  }
  const ctx = context();
  ctx.signer(ch);
  ctx.store.check();
  const target = new Channel(ctx, ch, runtime).load();
  if (ch === 'release' && target.current) await confirm(`Roll back ${describe(target.current)}?`, opts);
  const { entry, target: previous } = target.rollback({ embedded: opts.embedded, to: opts.to, message: opts.message });
  if (!previous && !opts.embedded && !opts.to) log('No earlier good update is kept, so returning to the embedded bundle.');
  report(`Rolled back ${target.rv}`, entry, target);
}

async function statusCommand(args, opts) {
  const runtime = targetRuntime(opts);
  for (const ch of args[0] ? [S.channel(args[0])] : S.CHANNELS) {
    const rv = S.runtimeVersion(ch, runtime);
    if (!S.isTest() && !fs.existsSync(S.certPath(ch))) { log(`${rv}: off (no certificate)`); continue; }
    try {
      const target = new Channel(context(), ch, runtime).load();
      log(`${rv}: ${target.current ? '' : 'nothing published'}`);
      for (const e of target.history) log(`  ${e.id === target.current.id ? '*' : ' '} ${describe(e)}`);
    } catch (e) {
      if (S.isTest() || !(e instanceof S.Failure)) throw e;
      // Without gh access, read the public feed.
      const res = await fetch(`${S.githubBase(S.releasesRepo(), ch)}/${S.feedName(rv)}`);
      if (res.status === 404) { log(`${rv}: nothing published`); continue; }
      if (!res.ok) throw e;
      const entry = require('./lib/feed.cjs').expect(require('./lib/feed.cjs').decode(Buffer.from(await res.arrayBuffer()), requireCert(ch)), ch, rv);
      log(`${rv}:\n  * ${describe(entry)}`);
    }
  }
}

function missing(ch, action) {
  const need = [];
  for (const c of action === 'promote' ? ['release', 'lab'] : [ch]) {
    try { requireCert(c); } catch (e) { need.push(e.message); }
  }
  try { S.assertDistinct(); } catch (e) { need.push(e.message); }
  if (!process.env[S.SECRETS[ch]]) need.push(`secret ${S.SECRETS[ch]}`);
  else { try { loadSigner(ch); } catch (e) { if (fs.existsSync(S.certPath(ch))) need.push(e.message); } }
  if (!process.env.RELEASES_TOKEN) need.push('secret RELEASES_TOKEN');
  else { try { new GitHubStore(S.releasesRepo()).check(); } catch (e) { need.push(e.message); } }
  if (action === 'publish' && !S.readRuntime().fingerprint) need.push('a recorded fingerprint (scripts/ota fingerprint --record)');
  return need;
}

/** For CI: decides whether publishing can go ahead. */
function preflight(args, opts) {
  const ch = S.channel(args[0]);
  const need = missing(ch, opts.action || 'publish');
  if (process.env.GITHUB_OUTPUT) fs.appendFileSync(process.env.GITHUB_OUTPUT, `ready=${need.length ? 'false' : 'true'}\n`);
  if (!need.length) { log(`Ready to publish ${ch} updates.`); return 0; }
  const title = `${opts.soft ? 'Skipping' : 'Cannot run'} ${ch} ${opts.action || 'publish'}`;
  console.log(`::${opts.soft ? 'warning' : 'error'}::${title}: ${need.join('; ')}. See docs/ota.md.`);
  if (process.env.GITHUB_STEP_SUMMARY) {
    fs.appendFileSync(process.env.GITHUB_STEP_SUMMARY, `### ${title}\n\n${need.map((n) => `- ${n}`).join('\n')}\n\nSee \`docs/ota.md\`.\n`);
  }
  return opts.soft ? 0 : 1;
}

function doctor() {
  let ok = true;
  const check = (label, fn) => {
    try { log(`ok    ${label}${fn() || ''}`); } catch (e) { ok = false; log(`todo  ${label}: ${e.message}`); }
  };
  for (const ch of S.CHANNELS) {
    check(`${ch} certificate`, () => ` (valid until ${new Date(requireCert(ch).validTo).toISOString().slice(0, 10)})`);
    if (hasLocalKey(ch)) check(`${ch} local key`, () => { loadSigner(ch); });
    else log(`info  no local ${ch} key; commands run on GitHub Actions`);
  }
  check('separate keys', () => { S.assertDistinct(); });
  check('expo-updates patch', () => { S.assertPatched(); });
  check('fingerprint', () => { const r = S.readRuntime(); if (!r.fingerprint) S.fail('run scripts/ota fingerprint --record'); return ` (runtime ${r.runtime})`; });
  check(S.releasesRepo(), () => { new GitHubStore(S.releasesRepo()).check(); });
  check('GitHub workflow', () => { if (!workflowAvailable()) S.fail('ota.yml is not on the default branch, or gh is signed out'); });
  return ok ? 0 : 1;
}

/** Checks that need no secrets, network or dependencies. */
function lint() {
  const l = S.layout();
  S.readRuntime();
  S.releasesRepo();
  for (const ch of S.CHANNELS) {
    const found = S.readCertificate(ch);
    if (found && Date.parse(found.cert.validTo) - Date.now() < 365 * 864e5) warn(`${ch} certificate expires within a year`);
  }
  S.assertDistinct();
  if (fs.existsSync(l.certs)) {
    for (const name of fs.readdirSync(l.certs)) {
      if (!['release.crt', 'lab.crt', 'README.md', '.DS_Store'].includes(name)) S.fail(`Unexpected file Mobile/certs/${name}`);
    }
  }
  const patches = path.join(l.mobile, 'patches');
  const found = fs.existsSync(patches) ? fs.readdirSync(patches).filter((n) => /^expo-updates\+.*\.patch$/.test(n)) : [];
  if (found.length !== 1) S.fail('Expected one Mobile/patches/expo-updates+<version>.patch');
  const lock = path.join(l.mobile, 'package-lock.json');
  if (fs.existsSync(lock)) {
    const version = JSON.parse(fs.readFileSync(lock, 'utf8')).packages?.['node_modules/expo-updates']?.version;
    if (version && found[0] !== `expo-updates+${version}.patch`) S.fail(`${found[0]} does not match expo-updates ${version}. Recreate the patch.`);
  }
  log('OTA configuration is valid');
}

function serve() {
  server.ensureTestKeys();
  const port = S.testPort();
  server.createServer().on('error', (e) => { console.error(`error: ${e.message}`); process.exit(1); }).listen(port, '127.0.0.1', () => {
    log(`Serving test updates on http://127.0.0.1:${port} (fault: ${server.getFault()})`);
    log('Build the simulator app with LIPSYNC_OTA_TEST=1, then run scripts/ota publish lab --test');
  });
}

const OPTIONS = {
  message: { type: 'string', short: 'm' }, runtime: { type: 'string' }, id: { type: 'string' }, to: { type: 'string' },
  extra: { type: 'string' }, dir: { type: 'string' }, action: { type: 'string' }, version: { type: 'string' },
  yes: { type: 'boolean', short: 'y' }, help: { type: 'boolean', short: 'h' },
};
for (const name of ['embedded', 'dry-run', 'local', 'remote', 'test', 'upload', 'check', 'record', 'bump', 'force',
  'allow-dirty', 'soft', 'sources']) OPTIONS[name] = { type: 'boolean' };

const COMMANDS = {
  publish: publishCommand, promote: promoteCommand, rollback: rollbackCommand, status: statusCommand,
  keygen, doctor, lint, serve, preflight,
  fingerprint: (_, o) => fingerprintCommand(o),
  fault: (a) => { if (a[0]) server.setFault(a[0]); log(`fault: ${server.getFault()}`); },
};

async function main(argv) {
  let parsed;
  try { parsed = parseArgs({ args: argv, options: OPTIONS, allowPositionals: true }); } catch (e) { S.fail(`${e.message}\n\n${HELP}`); }
  const { values: opts, positionals: [name, ...args] } = parsed;
  if (!name || name === 'help' || opts.help) { log(HELP); return 0; }
  if (!Object.hasOwn(COMMANDS, name)) S.fail(`Unknown command "${name}"\n\n${HELP}`);
  if (opts.test) process.env.LIPSYNC_OTA_TEST = '1';
  if (opts['dry-run'] && name !== 'publish') S.fail('--dry-run only applies to publish');
  return (await COMMANDS[name](args, opts)) || 0;
}

if (require.main === module) {
  main(process.argv.slice(2)).then((code) => { process.exitCode = code; }, (e) => {
    const text = e instanceof S.Failure ? e.message : (e.stack || String(e));
    console.error(inActions() ? `::error::${text}` : `error: ${text}`);
    process.exitCode = 1;
  });
}
module.exports = { main };
