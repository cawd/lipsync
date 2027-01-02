#!/usr/bin/env node
'use strict';
// scripts/ota. See docs/ota.md.
const fs = require('fs');
const os = require('os');
const path = require('path');
const readline = require('readline');
const { spawnSync } = require('child_process');
const { parseArgs } = require('util');
const S = require('./lib/settings.cjs');
const keys = require('./lib/keys.cjs');
const build = require('./lib/build.cjs');
const server = require('./lib/server.cjs');
const feed = require('./lib/feed.cjs');
const ci = require('./lib/ci.cjs');
const { Channel, promote, checkPromotion, guard, contentOf, buildContent, RESERVED } = require('./lib/release.cjs');
const { DirStore, GitHubStore, PublicStore, Unreachable, run } = require('./lib/store.cjs');

const HELP = `Over-the-air updates for the LipSync iPhone app. See docs/ota.md.

  scripts/ota publish lab|release [-m "message"]   Build, sign and publish this commit
  scripts/ota promote [--id ID]                    Ship the current lab update to release
  scripts/ota rollback lab|release [--embedded | --to ID]
                                                   Return to the previous good update
  scripts/ota status [lab|release]                 Show what is live and recent history
  scripts/ota keygen [lab|release] [--upload]      Create signing keys without printing them
  scripts/ota doctor                               Check that publishing is set up
  scripts/ota fingerprint [--check | --record | --bump | --accept-compatible "reason"]

Options
  --runtime N      Target runtime N (rollback, promote, status; publish needs a matching checkout)
  --dry-run        Show what would happen; nothing is uploaded and no secrets are used
  --local          Sign on this machine with the keys from keygen
  --remote         Run on GitHub Actions (the default when available)
  --yes, -y        Skip the confirmation for release (required without a terminal)
  --extra JSON     Extra values for the app, in UpdateStatus.extra
  --allow-dirty    Publish uncommitted changes to lab
  --force          Override the checks for unchanged, older or rolled-back updates
  --version X.Y.Z  Label the update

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
  [ ] Messages to the Mac stay within what the pairing consent text discloses.
`;

const log = (line = '') => console.log(line);
const inActions = () => process.env.GITHUB_ACTIONS === 'true';
const annotate = (text) => String(text).replace(/%/g, '%25').replace(/\r/g, '%0D').replace(/\n/g, '%0A');
const warn = (line) => console.error(inActions() ? `::warning::${annotate(line)}` : `warning: ${line}`);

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
  if (inside !== '..' && !inside.startsWith(`..${path.sep}`) && !path.isAbsolute(inside)) S.fail('Keep private keys outside the repository');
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
  const recorded = S.readRuntime();
  if (recorded.fingerprint) {
    // Remember the keys, so replacing one later asks for a new runtime.
    const { runtime, fingerprint, keys: known, ...rest } = recorded;
    const next = { runtime, fingerprint, keys: { ...S.keyIds(), ...known }, ...rest };
    if (JSON.stringify(next) !== JSON.stringify(recorded)) fs.writeFileSync(l.runtime, JSON.stringify(next, null, 2) + '\n');
  }
  const repo = sourceRepo();
  const upload = (p) => `gh secret set ${S.SECRETS[p.ch]} -R ${repo} --env ${ci.ENVIRONMENT} < '${p.key}'`;
  let uploaded = false;
  if (opts.upload) {
    // Keys belong only in the environment that is limited to main.
    const rules = run('gh', ['api', `repos/${repo}/environments/${ci.ENVIRONMENT}/deployment-branch-policies`, '--jq', '.branch_policies[].name'], { allowFail: true });
    if (!rules.ok || !rules.text.split('\n').includes('main')) {
      S.fail(`The ${ci.ENVIRONMENT} environment in ${repo} is not set up. Run scripts/setup-ci, which creates it and uploads these keys.`);
    }
    for (const p of plan) {
      const result = run('gh', ['secret', 'set', S.SECRETS[p.ch], '-R', repo, '--env', ci.ENVIRONMENT], { input: fs.readFileSync(p.key), allowFail: true });
      if (!result.ok) S.fail(`Could not store ${S.SECRETS[p.ch]} in ${repo}. Check \`gh auth status\` and rerun with --upload.`);
      log(`Stored ${S.SECRETS[p.ch]} in the ${ci.ENVIRONMENT} environment of ${repo}`);
    }
    uploaded = true;
  }
  log('\nNext:');
  if (!uploaded) {
    log(`  1. Store the keys as GitHub secrets: scripts/ota keygen${opts.dir ? ` --dir '${dir}'` : ''} --upload`);
    log('     or one at a time:');
    for (const p of plan) log(`       ${upload(p)}`);
  }
  log(`  ${uploaded ? 1 : 2}. Back up ${dir} offline, for example in a password manager.`);
  log(`     Then delete ${keyPath('release', dir)} from this computer, where build tools could read it.`);
  log(`  ${uploaded ? 2 : 3}. ${recorded.fingerprint ? 'Commit' : 'Run scripts/ota fingerprint --record, commit'} Mobile/certs/*.crt and Mobile/runtime.json,`);
  log(`     and ship an App Store build that contains them.${S.rotatedKeys(recorded).length ? ' Run scripts/ota fingerprint --bump first.' : ''}`);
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

/** Reads the live feeds without credentials and reports what would change. */
async function preview(channels, runtime, body) {
  const repo = S.releasesRepo();
  const absent = channels.filter((ch) => !fs.existsSync(S.certPath(ch)));
  if (absent.length) {
    log(`Dry run: ${absent.join(' and ')} updates are off because there is no certificate. Nothing would change.`);
    return;
  }
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'lipsync-preview-'));
  try {
    const store = new PublicStore(dir, repo);
    for (const ch of channels) await store.pull(ch, S.runtimeVersion(ch, runtime));
    const ctx = { store, signer: () => keys.throwawaySigner(), cert: requireCert, log };
    body(ctx);
    log('Dry run: nothing was uploaded.');
  } finally { fs.rmSync(dir, { recursive: true, force: true }); }
}

function workflowAvailable() {
  return run('gh', ['api', `repos/${sourceRepo()}/contents/.github/workflows/ota.yml`, '--jq', '.name'], { allowFail: true }).ok;
}

/** True when this command should run on GitHub Actions. */
function useRemote(ch, opts, action = 'publish') {
  if (opts.local && opts.remote) S.fail('Choose --local or --remote');
  if (inActions() || S.isTest() || opts['dry-run'] || opts.local) return false;
  if (opts.remote || !hasLocalKey(ch)) return true;
  const localOnly = opts['allow-dirty'] || opts.extra;
  if (localOnly) {
    if (ch === 'release') S.fail('--extra needs --local');
    return false;
  }
  if (workflowAvailable()) {
    if (!ciReady()) {
      log('GitHub Actions has no signing keys yet, so this is signed on this machine.');
      return false;
    }
    if (ch === 'lab' && action === 'publish' && git('symbolic-ref', '--short', '-q', 'HEAD').text !== 'main') {
      log('GitHub Actions signs only on main, so this is signed on this machine.');
      return false;
    }
    return true;
  }
  if (ch === 'release') S.fail(`Cannot find .github/workflows/ota.yml on the default branch of ${sourceRepo()}. Check gh, or add --local to sign on this machine.`);
  return false;
}

/** True once scripts/setup-ci has stored the keys on GitHub. */
function ciReady() {
  const found = run('gh', ['api', `repos/${sourceRepo()}/actions/variables/LIPSYNC_CI_RELEASE`, '--jq', '.value'], { allowFail: true });
  return found.ok && ['on', 'paused'].includes(found.text);
}

function requireGh() {
  if (!run('gh', ['auth', 'status'], { allowFail: true }).ok) S.fail('Sign in with `gh auth login` to run this on GitHub Actions.');
}

// ---------------------------------------------------------------- provenance

const MAIN = 'refs/remotes/origin/main';
const branchRef = (name) => `refs/remotes/origin/${name}`;
const isCommit = (c) => typeof c === 'string' && /^[0-9a-f]{40,64}$/.test(c);
const within = (commit, ref) => git('merge-base', '--is-ancestor', commit, ref).ok;

function runtimeFileAt(ref) {
  const shown = git('show', `${ref}:Mobile/runtime.json`);
  if (!shown.ok) return null;
  try { const d = JSON.parse(shown.text); S.parseRuntime(d.runtime); return d; } catch { return null; }
}
const runtimeAt = (ref) => runtimeFileAt(ref)?.runtime ?? null;

let fetched = false;
function refreshRefs() {
  if (fetched || inActions()) return;
  fetched = true;
  git('fetch', '-q', '--no-tags', 'origin', `+refs/heads/main:${MAIN}`, `+refs/heads/ota-runtime-*:${branchRef('ota-runtime-*')}`);
}

/** The branch that vouches for commits of a runtime, besides main. */
function maintenanceRef(runtime) {
  const latest = runtimeAt(MAIN);
  const ref = branchRef(ci.maintenance(runtime));
  return latest && runtime < latest && runtimeAt(ref) === runtime ? ref : null;
}

function requireReleased(commit, runtime) {
  refreshRefs();
  if (!isCommit(commit)) S.fail('That update does not name the commit it was built from');
  if (!git('rev-parse', '--verify', '-q', MAIN).ok) S.fail('Cannot find origin/main to check where this commit comes from');
  if (within(commit, MAIN)) return;
  const ref = maintenanceRef(runtime);
  if (ref && within(commit, ref)) return;
  S.fail(`Commit ${commit.slice(0, 7)} is not on main. Release updates come from main, or from ${ci.maintenance(runtime)} for an older runtime.`);
}

function fingerprintsFor(runtime) {
  const here = S.readRuntime();
  let data = here.runtime === runtime ? here : null;
  if (!data) {
    refreshRefs();
    data = [MAIN, branchRef(ci.maintenance(runtime))].map(runtimeFileAt).find((d) => d?.runtime === runtime);
  }
  if (!data?.fingerprint) S.fail(`No fingerprint is recorded for runtime ${runtime}. Push a branch named ${ci.maintenance(runtime)} for it.`);
  return S.compatible(data);
}

const isOlder = (commit, than) => isCommit(commit) && isCommit(than) && within(commit, than);

/** The checks that apply outside rehearsals. */
function policy(runtime, opts) {
  if (S.isTest()) return { force: opts.force };
  return { force: opts.force, fingerprints: fingerprintsFor(runtime), isOlder, allowed: (c) => requireReleased(c, runtime) };
}

function dispatch(action, ch, opts) {
  if (opts['allow-dirty'] || opts.extra) S.fail('--allow-dirty and --extra need --local');
  const repo = sourceRepo();
  requireGh();
  if (!workflowAvailable()) {
    S.fail(`.github/workflows/ota.yml is not on the default branch of ${repo}, or gh cannot read it.` +
      (hasLocalKey(ch) ? ' Use --local to sign on this machine.' : ''));
  }
  let ref = 'main';
  const runtime = targetRuntime(opts);
  if (action === 'publish') {
    ref = git('symbolic-ref', '--short', '-q', 'HEAD').text;
    if (!ref) S.fail('Check out a branch first');
    const head = git('rev-parse', 'HEAD').text;
    const remote = git('ls-remote', 'origin', `refs/heads/${ref}`).text.split(/\s/)[0];
    if (remote !== head) S.fail(`${ref} on GitHub doesn't match this checkout. Push or pull first.`);
    if (dirty()) S.fail('Commit and push your changes first');
    if (ch === 'release' && ref !== 'main' && ref !== ci.maintenance(runtime)) {
      S.fail(`Release updates come from main. Switch to main, or to ${ci.maintenance(runtime)} for an older runtime.`);
    }
    if (ch === 'release' && ref !== 'main') requireReleased(head, runtime);
    if (ch === 'lab' && ref !== 'main') S.fail('GitHub Actions signs updates only on main. Add --local to sign a branch on this machine.');
  }
  // Always name the runtime, so a command from an older branch acts on that runtime.
  const fields = { action, channel: ch, publish: 'true', runtime: String(runtime) };
  if (opts.message) fields.message = opts.message;
  if (opts.version) fields.version = opts.version;
  if (opts.force) fields.force = 'true';
  if (opts.embedded) fields.target = 'embedded';
  if (opts.to || opts.id) fields.target = opts.to || opts.id;
  const started = new Date(Date.now() - 5000).toISOString().replace(/\.\d+Z$/, 'Z');
  const sent = run('gh', ['workflow', 'run', 'ota.yml', '-R', repo, '--ref', ref, ...Object.entries(fields).flatMap(([k, v]) => ['-f', `${k}=${v}`])]);
  log(`Started ${action} for ${S.runtimeVersion(ch, runtime)} on GitHub Actions.`);
  let found = /\/actions\/runs\/(\d+)/.exec(`${sent.text} ${sent.stderr}`)?.[1];
  for (let i = 0; !found && i < 15; i++) {
    spawnSync('sleep', ['2']);
    found = run('gh', ['run', 'list', '-R', repo, '--workflow', 'ota.yml', '--event', 'workflow_dispatch', '--branch', ref,
      '--created', `>=${started}`, '--limit', '1', '--json', 'databaseId', '--jq', '.[0].databaseId // empty'], { allowFail: true }).text;
  }
  if (!found) { log(`Follow it at https://github.com/${repo}/actions/workflows/ota.yml`); return; }
  const watched = spawnSync('gh', ['run', 'watch', found, '-R', repo, '--exit-status'], { stdio: 'inherit' });
  if (watched.status !== 0) S.fail(`The run failed. See gh run view ${found} -R ${repo} --log-failed`);
  // The workflow skips cleanly when setup is missing, which must not look like success here.
  const outcome = run('gh', ['run', 'view', found, '-R', repo, '--json', 'jobs',
    '--jq', `[.jobs[].steps[]? | select(.name == "${ci.STEP}")][0].conclusion // "skipped"`], { allowFail: true });
  if (outcome.ok && outcome.text !== 'success') {
    S.fail(`GitHub Actions skipped this because setup is incomplete. See https://github.com/${repo}/actions/runs/${found} or run scripts/ota doctor.`);
  }
}

async function confirm(question, opts) {
  if (opts.yes || opts['dry-run'] || S.isTest()) return;
  if (!process.stdin.isTTY) S.fail(`${question} Add --yes to confirm without a terminal.`);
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
  const commit = (e.info.commit ? ` ${String(e.info.commit).slice(0, 7)}` : '') + (e.info.version ? ` v${e.info.version}` : '');
  return `${short(e.id)}  ${when}  ${what.padEnd(8)}${commit}  ${e.info.message || ''}`.trimEnd();
}
const targetRuntime = (opts) => (opts.runtime ? S.parseRuntime(opts.runtime) : S.readRuntime().runtime);

// ---------------------------------------------------------------- fingerprint

function writeRuntime({ runtime, accepted }, { hash, sources }) {
  const data = { runtime, fingerprint: hash };
  const keyIds = S.keyIds();
  if (Object.keys(keyIds).length) data.keys = keyIds;
  if (accepted?.length) data.accepted = accepted;
  data.sources = {};
  for (const s of sources) {
    const id = s.id.replace(/^lipsync:/, '');
    data.sources[id] = (data.sources[id] ? `${data.sources[id]},` : '') + s.hash.slice(0, 10);
  }
  fs.writeFileSync(S.layout().runtime, JSON.stringify(data, null, 2) + '\n');
}

function changes(recorded, sources) {
  if (!recorded.sources) return '';
  const now = {};
  for (const s of sources) {
    const id = s.id.replace(/^lipsync:/, '');
    now[id] = (now[id] ? `${now[id]},` : '') + s.hash.slice(0, 10);
  }
  const lines = [];
  for (const id of [...new Set([...Object.keys(recorded.sources), ...Object.keys(now)])].sort()) {
    if (!(id in now)) lines.push(`  removed  ${id}`);
    else if (!(id in recorded.sources)) lines.push(`  added    ${id}`);
    else if (now[id] !== recorded.sources[id]) lines.push(`  changed  ${id}`);
  }
  if (lines.length > 15) lines.splice(15, Infinity, `  and ${lines.length - 15} more`);
  return lines.length ? `\n${lines.join('\n')}` : '';
}

function requireSameKeys(recorded) {
  const rotated = S.rotatedKeys(recorded);
  if (rotated.length) S.fail(`The ${rotated.join(' and ')} signing key changed on runtime ${recorded.runtime}. Run scripts/ota fingerprint --bump.`);
}

/** Compares a computed fingerprint with the recorded one. */
function verifyFingerprint(recorded, current, strict) {
  const problem = (text) => { if (strict) S.fail(text); warn(text); return ''; };
  if (!recorded.fingerprint) {
    return problem('No native fingerprint is recorded in Mobile/runtime.json. Run scripts/ota fingerprint --record.');
  }
  if (current.hash !== recorded.fingerprint) {
    const fix = S.hasCertificates()
      ? 'Run scripts/ota fingerprint --bump and ship a new App Store build, or --accept-compatible "reason" if installed apps can run this.'
      : 'No certificate exists yet, so scripts/ota fingerprint --record updates it.';
    return problem(`Native code changed since runtime ${recorded.runtime} was recorded. ${fix}${changes(recorded, current.sources || [])}`);
  }
  return current.hash;
}

async function checkFingerprint({ strict, always = false }) {
  const recorded = S.readRuntime();
  if (!S.isTest()) requireSameKeys(recorded);
  if (!recorded.fingerprint && !always) return verifyFingerprint(recorded, {}, strict);
  const current = await build.fingerprint();
  const hash = verifyFingerprint(recorded, current, strict);
  // Still compute it in CI, so a broken fingerprint setup shows up early.
  if (always && !recorded.fingerprint) log(`Current native fingerprint: ${current.hash}`);
  return hash;
}

async function fingerprintCommand(opts) {
  const accept = opts['accept-compatible'];
  if ([opts.check, opts.record, opts.bump, accept !== undefined].filter(Boolean).length > 1) {
    S.fail('Choose one of --check, --record, --bump and --accept-compatible');
  }
  if (opts.strict && !opts.check) S.fail('--strict goes with --check');
  const recorded = S.readRuntime();
  const shipped = S.hasCertificates();
  if (opts.check) {
    if (await checkFingerprint({ strict: opts.strict || shipped, always: true })) log(`Native fingerprint matches runtime ${recorded.runtime}`);
    return;
  }
  if ((opts.bump || accept !== undefined) && !recorded.fingerprint) S.fail('No fingerprint is recorded yet. Use --record first.');
  if (accept !== undefined && !accept.trim()) S.fail('Give a reason: --accept-compatible "why installed apps can run this"');
  const current = await build.fingerprint();
  const { hash, sources } = current;
  if (opts.sources) for (const s of sources) log(`${s.hash.slice(0, 12)}  ${s.id}`);
  const same = hash === recorded.fingerprint;
  if (opts.bump) {
    if (same && !opts.force && !S.rotatedKeys(recorded).length) S.fail('Native code has not changed. Add --force to bump anyway.');
    writeRuntime({ runtime: recorded.runtime + 1 }, current);
    log(`Runtime is now ${recorded.runtime + 1}. Commit Mobile/runtime.json and ship a new App Store build.`);
  } else if (accept !== undefined) {
    requireSameKeys(recorded);
    if (same) S.fail('Native code has not changed');
    const accepted = [...(recorded.accepted || []), { fingerprint: recorded.fingerprint, reason: accept.trim() }]
      .filter((a, i, all) => a.fingerprint !== hash && all.findIndex((b) => b.fingerprint === a.fingerprint) === i);
    writeRuntime({ runtime: recorded.runtime, accepted }, current);
    log(`Accepted the change for runtime ${recorded.runtime}.${changes(recorded, sources)}\nCommit Mobile/runtime.json.`);
  } else if (opts.record) {
    requireSameKeys(recorded);
    if (recorded.fingerprint && !same && shipped && !opts.force) {
      S.fail(`Runtime ${recorded.runtime} already has a fingerprint. Use --bump or --accept-compatible "reason", or --record --force if it never shipped.${changes(recorded, sources)}`);
    }
    writeRuntime({ runtime: recorded.runtime, accepted: same ? recorded.accepted : [] }, current);
    log(`Recorded the fingerprint for runtime ${recorded.runtime}. Commit Mobile/runtime.json.`);
  } else {
    log(`runtime ${recorded.runtime}\nrecorded ${recorded.fingerprint || '(none)'}\ncurrent  ${hash}${recorded.fingerprint && !same ? changes(recorded, sources) : ''}`);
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

/** Opens a channel for writing, finishing any interrupted swap first. */
function open(ctx, ch, runtime) {
  const target = new Channel(ctx, ch, runtime).load();
  if (target.repair()) log(`Restored the ${target.rv} feed after an interrupted change.`);
  return target;
}

async function publishCommand(args, opts) {
  const ch = S.channel(args[0] || S.fail('Name a channel: scripts/ota publish lab|release'));
  const runtime = targetRuntime(opts);
  const recorded = S.readRuntime();
  if (runtime !== recorded.runtime) S.fail(`This checkout is runtime ${recorded.runtime}. Check out a branch for runtime ${runtime} to publish to it.`);
  const extra = extraInfo(opts.extra);
  if (opts.version && !/^\d+\.\d+\.\d+(?:[-.][0-9A-Za-z.-]{1,40})?$/.test(opts.version)) S.fail('--version must look like 1.2.3');
  if ((opts.prebuilt || opts.auto) && !inActions()) S.fail('--prebuilt and --auto are for CI');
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
  const commit = git('rev-parse', 'HEAD').text;
  const ctx = opts['dry-run'] ? dryContext(ch) : context();
  ctx.signer(ch);
  if (ch === 'release' && !trial) requireReleased(commit, runtime);
  ctx.store.check();
  let update, fingerprint;
  if (opts.prebuilt) {
    update = build.loadExport(opts.prebuilt, ch);
    requireSameKeys(recorded);
    fingerprint = verifyFingerprint(recorded, { hash: update.fingerprint }, !trial);
  } else {
    S.assertPatched();
    build.requireDeps(process.env);
    fingerprint = await checkFingerprint({ strict: !trial });
  }
  if (ch === 'release') await confirm('Publish to every iPhone?', opts);
  update = update || build.exportUpdate(ch);
  if (update.expoClient.runtimeVersion !== S.runtimeVersion(ch, runtime)) S.fail('app.config.ts reports a different runtime version');
  const target = open(ctx, ch, runtime);
  const content = buildContent(update);
  if (!opts.force && target.current && contentOf(target.current) === content) {
    log(`${target.rv} already runs this bundle (${short(target.current.id)}). Nothing to publish.`);
    return;
  }
  try {
    if (!opts['dry-run']) guard(target, { content, commit, version: opts.version, fingerprint }, policy(runtime, opts));
  } catch (e) {
    // Nobody asked for an automatic run, so a refusal there is only a notice.
    if (opts.auto && e instanceof S.Failure && /--force/.test(e.message)) { warn(`Skipped: ${e.message}`); return; }
    throw e;
  }
  // Only rehearsals copy the commit subject.
  const message = (opts.message || (trial ? git('log', '-1', '--format=%s').text : '')).slice(0, 200);
  const info = { ...extra, message, commit };
  if (fingerprint) info.fingerprint = fingerprint;
  if (isDirty && !S.isTest()) info.dirty = true;
  if (opts.version) info.version = opts.version;
  const entry = target.publish(update, info);
  if (update.promotion?.blocked) warn(`This update can't be promoted: ${update.promotion.blocked}`);
  report(opts['dry-run'] ? `Dry run written to ${ctx.dir}` : `Published to ${target.rv}`, entry, target);
}

function report(title, entry, target) {
  log(`\n${title}\n  ${describe(entry)}\n  ${target.base}/${S.feedName(target.rv)}`);
  if (process.env.GITHUB_STEP_SUMMARY) {
    fs.appendFileSync(process.env.GITHUB_STEP_SUMMARY, `### ${title}\n\n\`${describe(entry).replace(/`/g, "'")}\`\n`);
  }
}

function showSource(e) {
  const subject = isCommit(e.info.commit) ? git('log', '-1', '--format=%s', e.info.commit, '--').text : '';
  log(`Lab update ${e.id}`);
  log(`  published  ${new Date(e.time).toISOString()}`);
  log(`  commit     ${e.info.commit || '(unknown)'}${subject ? `  ${subject}` : ''}`);
  if (e.info.version) log(`  version    ${e.info.version}`);
  log(`  message    ${e.info.message || '(none)'}`);
}

async function promoteCommand(args, opts) {
  if (args[0] && args[0] !== 'release') S.fail('Promotion goes from lab to release: scripts/ota promote');
  const runtime = targetRuntime(opts);
  log(CHECKLIST);
  const rules = () => ({ ...policy(runtime, opts), id: opts.id, message: opts.message });
  if (opts['dry-run']) {
    return preview(['lab', 'release'], runtime, (ctx) => {
      const from = new Channel(ctx, 'lab', runtime).load(), to = new Channel(ctx, 'release', runtime).load();
      const r = rules();
      showSource(checkPromotion(from, to, r));
      report(`Would promote to ${to.rv}`, promote(from, to, r), to);
    });
  }
  const remote = useRemote('release', opts);
  if (remote) requireGh();
  const ctx = context();
  if (!remote) {
    ctx.signer('release');
    ctx.store.check();
  }
  const load = (ch) => (remote ? new Channel(ctx, ch, runtime).load() : open(ctx, ch, runtime));
  const from = load('lab'), to = load('release');
  const r = rules();
  const source = checkPromotion(from, to, r);
  r.id = source.id; // Pin what was shown, whatever lab publishes meanwhile.
  showSource(source);
  await confirm(`Promote ${short(source.id)} to every iPhone?`, opts);
  if (remote) return dispatch('promote', 'release', { ...opts, id: source.id });
  report(`Promoted to ${to.rv}`, promote(from, to, r), to);
}

async function rollbackCommand(args, opts) {
  const ch = S.channel(args[0] || S.fail('Name a channel: scripts/ota rollback lab|release'));
  if (opts.embedded && opts.to) S.fail('Choose --embedded or --to');
  const runtime = targetRuntime(opts);
  const how = { embedded: opts.embedded, to: opts.to, message: opts.message };
  if (opts['dry-run']) {
    return preview([ch], runtime, (ctx) => {
      const target = new Channel(ctx, ch, runtime).load();
      report(`Would roll back ${target.rv}`, target.rollback(how).entry, target);
    });
  }
  if (useRemote(ch, opts, 'rollback')) {
    if (ch === 'release') await confirm('Roll back the release update?', opts);
    return dispatch('rollback', ch, opts);
  }
  const ctx = context();
  ctx.signer(ch);
  ctx.store.check();
  const target = new Channel(ctx, ch, runtime).load();
  if (target.interrupted && target.current.info.kind === 'rollback') {
    // Retrying an interrupted rollback finishes it instead of going back another step.
    target.repair();
    report(`Finished the interrupted rollback of ${target.rv}`, target.current, target);
    return;
  }
  target.repair();
  if (ch === 'release' && target.current) await confirm(`Roll back ${describe(target.current)}?`, opts);
  const { entry, target: previous } = target.rollback(how);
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
      log(target.current ? `${rv}:` : `${rv}: nothing published`);
      for (const e of target.history) log(`  ${e.id === target.current.id ? '*' : ' '} ${describe(e)}`);
    } catch (e) {
      if (S.isTest() || !(e instanceof S.Failure)) throw e;
      // Without gh access, read the public feed.
      const res = await fetch(`${S.githubBase(S.releasesRepo(), ch)}/${S.feedName(rv)}`).catch(() => { throw e; });
      if (res.status === 404) { log(`${rv}: nothing published`); continue; }
      if (!res.ok) throw e;
      const entry = feed.expect(feed.decode(Buffer.from(await res.arrayBuffer()), requireCert(ch)), ch, rv);
      log(`${rv}:\n  * ${describe(entry)}`);
    }
  }
}

/** Separates setup that hasn't happened yet from setup that is wrong. */
function inspect(ch, action, lenient) {
  const need = [], wrong = [];
  // Once a channel is set up, an explicit run that can't proceed is a failure.
  const configured = !lenient && fs.existsSync(S.certPath(ch)) && !!process.env[S.SECRETS[ch]];
  const absent = configured ? wrong : need;
  const attempt = (fn) => { try { fn(); } catch (e) { (e instanceof Unreachable ? absent : wrong).push(e.message); } };
  for (const c of action === 'promote' ? ['release', 'lab'] : [ch]) {
    if (!fs.existsSync(S.certPath(c))) absent.push(`Mobile/certs/${c}.crt (scripts/ota keygen)`);
    else attempt(() => requireCert(c));
  }
  attempt(() => S.assertDistinct());
  if (!process.env[S.SECRETS[ch]]) need.push(`secret ${S.SECRETS[ch]}`);
  else if (fs.existsSync(S.certPath(ch))) attempt(() => loadSigner(ch));
  if (process.env.GH_TOKEN || process.env.GITHUB_TOKEN) attempt(() => new GitHubStore(S.releasesRepo()).check());
  else absent.push('GH_TOKEN');
  attempt(() => requireSameKeys(S.readRuntime()));
  if (action === 'publish' && !S.readRuntime().fingerprint) absent.push('a recorded fingerprint (scripts/ota fingerprint --record)');
  return { need, wrong: [...new Set(wrong)] };
}

/** For CI: decides whether publishing can go ahead. --soft skips when setup is absent. */
function preflight(args, opts) {
  const ch = S.channel(args[0]);
  const action = opts.action || 'publish';
  if (!ci.ACTIONS.includes(action)) S.fail(`Unknown action "${action}"`);
  if (action === 'promote' && ch !== 'release') S.fail('Promotion goes to release');
  const { need, wrong } = inspect(ch, action, opts.auto);
  const all = [...wrong, ...need];
  if (process.env.GITHUB_OUTPUT) fs.appendFileSync(process.env.GITHUB_OUTPUT, `ready=${all.length ? 'false' : 'true'}\n`);
  if (!all.length) { log(`Ready for ${action} on ${ch}.`); return 0; }
  const soft = opts.soft && !wrong.length;
  const title = `${soft ? 'Skipping' : 'Cannot run'} ${ch} ${action}`;
  console.log(`::${soft ? 'warning' : 'error'}::${annotate(`${title}: ${all.join('; ')}. See docs/ota.md.`)}`);
  if (process.env.GITHUB_STEP_SUMMARY) {
    fs.appendFileSync(process.env.GITHUB_STEP_SUMMARY, `### ${title}\n\n${all.map((n) => `- ${n}`).join('\n')}\n\nSee \`docs/ota.md\`.\n`);
  }
  return soft ? 0 : 1;
}

const exportDir = () => path.join(process.env.RUNNER_TEMP || os.tmpdir(), 'lipsync-ota-export');

/** For CI: each job derives the command from the event itself. */
function ciPlanned() {
  const env = process.env;
  const event = env.GITHUB_EVENT_PATH ? JSON.parse(fs.readFileSync(env.GITHUB_EVENT_PATH, 'utf8')) : {};
  return ci.plan({ name: env.GITHUB_EVENT_NAME, ref: env.GITHUB_REF || '', refName: env.GITHUB_REF_NAME || '', inputs: event.inputs,
    actor: env.GITHUB_TRIGGERING_ACTOR || env.GITHUB_ACTOR || '' }, {
    runtime: S.readRuntime().runtime,
    autoChannel: env.LIPSYNC_OTA_AUTO || 'release',
    releasers: S.committedSetting('LIPSYNC_RELEASERS').split(/[\s,]+/).filter(Boolean),
    onMain: () => within('HEAD', MAIN),
    mainRuntime: () => runtimeAt(MAIN),
    onMaintenance: (n) => !!maintenanceRef(n) && within('HEAD', maintenanceRef(n)),
  });
}

function ciPlan() {
  const planned = ciPlanned();
  if (process.env.GITHUB_OUTPUT) {
    fs.appendFileSync(process.env.GITHUB_OUTPUT, `action=${planned.action}\nchannel=${planned.channel}\npublish=${planned.publish}\nauto=${planned.auto}\n`);
  }
  log(`scripts/ota ${planned.args.join(' ')}`);
}

/** For CI: builds without secrets. The signing job checks the result again. */
async function ciBuild() {
  const { action, channel, publish } = ciPlanned();
  if (action !== 'publish') S.fail('Only publish needs a build');
  S.assertPatched();
  const recorded = S.readRuntime();
  requireSameKeys(recorded);
  const current = await build.fingerprint();
  verifyFingerprint(recorded, current, publish);
  build.saveExport(exportDir(), build.exportUpdate(channel), { channel, fingerprint: current.hash });
}

function ciRun() {
  const { action, args } = ciPlanned();
  return main(action === 'publish' ? [...args, '--prebuilt', exportDir()] : args);
}

async function doctor() {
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
  if (S.readRuntime().fingerprint && fs.existsSync(path.join(S.layout().mobile, 'node_modules/expo/bin/cli'))) {
    try { await checkFingerprint({ strict: true }); log('ok    native code matches the fingerprint'); } catch (e) { ok = false; log(`todo  native code: ${e.message}`); }
  }
  check(S.releasesRepo(), () => { new GitHubStore(S.releasesRepo()).check(); });
  check('GitHub workflow', () => { if (!workflowAvailable()) S.fail('ota.yml is not on the default branch, or gh is signed out'); });
  return ok ? 0 : 1;
}

/** Checks that need no secrets, network or dependencies. */
function lint() {
  const l = S.layout();
  S.readRuntime();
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
  'accept-compatible': { type: 'string' }, prebuilt: { type: 'string' },
  yes: { type: 'boolean', short: 'y' }, help: { type: 'boolean', short: 'h' },
};
for (const name of ['embedded', 'dry-run', 'local', 'remote', 'test', 'upload', 'check', 'record', 'bump', 'force',
  'allow-dirty', 'soft', 'sources', 'strict', 'auto']) OPTIONS[name] = { type: 'boolean' };

const COMMANDS = {
  publish: publishCommand, promote: promoteCommand, rollback: rollbackCommand, status: statusCommand,
  keygen, doctor, lint, serve, preflight,
  'self-test': () => {
    const dir = path.join(__dirname, 'test');
    const files = fs.readdirSync(dir).filter((f) => f.endsWith('.test.cjs')).sort().map((f) => path.join(dir, f));
    return spawnSync(process.execPath, ['--test', '--test-reporter=dot', ...files], { stdio: 'inherit' }).status ?? 1;
  },
  'ci-plan': ciPlan,
  'ci-build': ciBuild,
  'ci-run': ciRun,
  fingerprint: (_, o) => fingerprintCommand(o),
  fault: (a) => { if (a[0]) server.setFault(a[0]); log(`fault: ${server.getFault()}`); },
};

const RUN = ['message', 'runtime', 'dry-run', 'local', 'remote', 'test', 'yes'];
// [positional arguments allowed, options allowed]
const USAGE = {
  publish: [1, [...RUN, 'extra', 'version', 'force', 'allow-dirty', 'prebuilt', 'auto']],
  promote: [1, [...RUN, 'id', 'force']],
  rollback: [1, [...RUN, 'embedded', 'to']],
  status: [1, ['runtime', 'test']],
  keygen: [1, ['dir', 'upload']],
  fingerprint: [0, ['check', 'strict', 'record', 'bump', 'accept-compatible', 'force', 'sources']],
  preflight: [1, ['action', 'soft', 'auto']],
  fault: [1, ['test']],
  serve: [0, ['test']],
};

async function main(argv) {
  let parsed;
  try { parsed = parseArgs({ args: argv, options: OPTIONS, allowPositionals: true }); } catch (e) { S.fail(`${e.message}\n\n${HELP}`); }
  const { values: opts, positionals: [name, ...args] } = parsed;
  if (!name || name === 'help' || opts.help) { log(HELP); return 0; }
  if (!Object.hasOwn(COMMANDS, name)) S.fail(`Unknown command "${name}"\n\n${HELP}`);
  const [count, allowed] = USAGE[name] || [0, []];
  if (args.length > count) S.fail(`Unexpected argument "${args[count]}" for ${name}. See scripts/ota --help.`);
  const stray = Object.keys(opts).find((k) => !allowed.includes(k));
  if (stray) S.fail(`--${stray} does not apply to ${name}. See scripts/ota --help.`);
  if (opts.test) process.env.LIPSYNC_OTA_TEST = '1';
  if (opts['dry-run'] && S.isTest() && name !== 'publish') S.fail('--dry-run for promote and rollback reads the public feed. Leave out --test.');
  return (await COMMANDS[name](args, opts)) || 0;
}

if (require.main === module) {
  main(process.argv.slice(2)).then((code) => { process.exitCode = code; }, (e) => {
    const text = e instanceof S.Failure ? e.message : (e.stack || String(e));
    console.error(inActions() ? `::error::${annotate(text)}` : `error: ${text}`);
    process.exitCode = 1;
  });
}
module.exports = { main };
