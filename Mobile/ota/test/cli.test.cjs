'use strict';
const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('fs');
const net = require('net');
const path = require('path');
const { spawn, spawnSync } = require('child_process');
const feed = require('../lib/feed.cjs');
const { CLI, REPO, project, keypair, cleanEnv, write } = require('./helpers.cjs');

const fails = (r, re) => { assert.notEqual(r.code, 0, r.out); assert.match(r.out, re); };
const recorded = (p) => { p.ok(['fingerprint', '--record']); p.commit(); return p; };

test('help and usage errors', () => {
  const p = project({ certs: false });
  assert.match(p.ok(['--help']), /scripts\/ota publish/);
  fails(p.ota(['nope']), /Unknown command/);
  fails(p.ota(['publish']), /Name a channel/);
  fails(p.ota(['publish', 'beta']), /Unknown channel/);
  fails(p.ota(['status', '--dry-run']), /--dry-run only/);
  fails(p.ota(['publish', 'lab', '--runtime', '5']), /runtime 1/);
  fails(p.ota(['publish', 'lab', '--extra', '{"kind":1}']), /cannot set/);
  fails(p.ota(['rollback', 'lab', '--embedded', '--to', 'abcd']), /Choose/);
});

test('keygen writes private keys outside the repository and never prints them', () => {
  const p = project({ certs: false });
  const dir = path.join(p.base, 'mykeys');
  fails(p.ota(['keygen', '--dir', path.join(p.root, 'keys')]), /outside the repository/);
  fails(p.ota(['keygen'], { GITHUB_ACTIONS: 'true' }), /own computer/);
  const out = p.ok(['keygen', '--dir', dir]);
  const key = path.join(dir, 'release.key');
  const pem = fs.readFileSync(key, 'utf8');
  assert.equal(fs.statSync(key).mode & 0o777, 0o600);
  assert.ok(!out.includes('PRIVATE KEY-----') && !out.includes(pem.split('\n')[5]));
  assert.match(out, /gh secret set OTA_LAB_PRIVATE_KEY -R o\/src/);
  assert.ok(fs.existsSync(path.join(p.root, 'Mobile/certs/lab.crt')));
  const again = p.ok(['keygen', '--dir', dir, '--upload']);
  assert.match(again, /already exist/);
  assert.equal(fs.readFileSync(key, 'utf8'), pem);
  assert.equal(fs.readFileSync(path.join(p.gh.dir, 'secret-OTA_PRIVATE_KEY'), 'utf8'), pem);
  assert.ok(!again.includes(pem.split('\n')[5]));
  fs.rmSync(key);
  fails(p.ota(['keygen', '--dir', dir]), /Restore the key/);
  assert.ok(!fs.existsSync(key));
});

test('fingerprint --record, --check and --bump', () => {
  const p = project({ certs: false });
  assert.match(p.ok(['fingerprint', '--check']), /Current native fingerprint/);
  fails(p.ota(['fingerprint', '--bump']), /--record first/);
  fails(p.ota(['fingerprint', '--bump', '--check']), /Choose one/);
  p.ok(['fingerprint', '--record']);
  const first = p.runtime();
  assert.match(first.fingerprint, /^[0-9a-f]{64}$/);
  assert.match(p.ok(['fingerprint', '--check']), /matches runtime 1/);
  fails(p.ota(['fingerprint', '--bump']), /has not changed/);
  p.file('Shared/Core.swift', 'changed');
  fails(p.ota(['fingerprint', '--check']), /Native code changed/);
  fails(p.ota(['fingerprint', '--record']), /--bump/);
  p.ok(['fingerprint', '--bump']);
  assert.equal(p.runtime().runtime, 2);
  p.file('Shared/Core.swift', 'again');
  p.ok(['fingerprint', '--record', '--force']);
  assert.equal(p.runtime().runtime, 2);
  assert.match(p.ok(['fingerprint', '--sources']), /lipsync:Shared\/Core\.swift/);
});

test('a dry run needs no keys and uploads nothing', () => {
  const p = project({ certs: false });
  assert.match(p.ok(['publish', 'release', '--dry-run']), /DPLA[\s\S]*Dry run written/);
  assert.ok(fs.existsSync(path.join(p.root, '.build/ota-dry-run/ota-release/manifest-release-1.multipart')));
  assert.match(p.ok(['rollback', 'release', '--dry-run']), /Nothing would change/);
  assert.match(p.ok(['promote', '--dry-run']), /Nothing would change/);
  assert.equal(p.gh.calls().length, 0);
});

test('local publish, promote, rollback and status', () => {
  const p = project();
  fails(p.ota(['publish', 'lab', '--local']), /No native fingerprint/);
  recorded(p);
  assert.match(p.ok(['publish', 'lab', '--local', '--version', '1.0.0']), /Published to lab-1/);
  const first = feed.decode(p.gh.asset('ota-lab', 'manifest-lab-1.multipart'), keypair('lab').cert);
  assert.equal(first.info.message, '', 'commit subjects stay private');
  assert.equal(first.info.version, '1.0.0');
  assert.match(p.ok(['publish', 'lab', '--local']), /Nothing to publish/);
  p.ok(['promote', '--local', '-y']);
  p.file('Mobile/src/App.tsx', 'export default 2;');
  fails(p.ota(['publish', 'lab', '--local']), /--allow-dirty/);
  fails(p.ota(['publish', 'release', '--local', '--allow-dirty']), /Commit your changes/);
  p.ok(['publish', 'lab', '--local', '--allow-dirty', '-m', 'second']);
  fails(p.ota(['promote', '--local']), /uncommitted/);
  p.ok(['rollback', 'lab', '--local']);
  assert.match(p.ok(['rollback', 'release', '--local']), /returning to the embedded/);
  const status = p.ok(['status']);
  assert.match(status, /release-1:\n {2}\* .*embedded/);
  assert.match(status, /lab-1:\n {2}\* .*rollback[\s\S]*second/);
  p.file('Shared/Core.swift', 'changed');
  p.commit();
  fails(p.ota(['publish', 'lab', '--local']), /Native code changed/);
});

test('commands dispatch to GitHub Actions by default', () => {
  const p = project();
  p.git('remote', 'add', 'origin', p.root);
  const sent = () => p.gh.calls().filter((c) => c.args[1] === 'run').at(-1).args.join(' ');
  p.gh.set({ runUrl: 'https://github.com/o/src/actions/runs/77\n' });
  p.ok(['publish', 'release', '-m', 'hi']);
  assert.equal(sent(), 'workflow run ota.yml -R o/src --ref main -f action=publish -f channel=release -f publish=true -f runtime=1 -f message=hi');
  assert.ok(p.gh.calls().some((c) => c.args[1] === 'watch' && c.args[2] === '77'));
  p.ok(['rollback', 'lab', '--embedded', '--runtime', '4']);
  assert.match(sent(), /action=rollback -f channel=lab -f publish=true -f runtime=4 -f target=embedded/);
  p.ok(['promote', '--id', 'abcd']);
  assert.match(sent(), /action=promote -f channel=release .*target=abcd/);
  p.gh.set({ step: 'skipped' });
  fails(p.ota(['rollback', 'lab']), /setup is incomplete/);
  p.gh.set({ step: 'success', watchFails: true });
  fails(p.ota(['rollback', 'lab']), /run failed/);
  p.gh.set({ watchFails: false });
  fails(p.ota(['publish', 'lab', '--remote', '--force']), /--local/);

  p.git('update-ref', 'refs/remotes/origin/main', 'HEAD');
  p.git('checkout', '-q', '-b', 'feature');
  fails(p.ota(['publish', 'release']), /come from main/);
  p.ok(['publish', 'lab']);
  assert.match(sent(), /--ref feature/);
  p.git('checkout', '-q', 'main');
  p.file('Mobile/runtime.json', '{"runtime":2,"fingerprint":""}');
  p.commit();
  p.git('update-ref', 'refs/remotes/origin/main', 'HEAD');
  p.git('checkout', '-q', 'feature');
  p.ok(['publish', 'release']);
  assert.match(sent(), /--ref feature .*runtime=1/);

  p.gh.set({ noWorkflow: true });
  fails(p.ota(['rollback', 'lab', '--remote']), /not on the default branch/);
  p.gh.set({ down: true });
  fails(p.ota(['publish', 'release', '--remote']), /gh auth login.*ota-v/);
});

test('preflight skips absent setup and fails on wrong setup', () => {
  const out = (p) => path.join(p.base, 'out');
  const ci = (p, extra) => ({ GITHUB_ACTIONS: 'true', GITHUB_OUTPUT: out(p), GITHUB_STEP_SUMMARY: path.join(p.base, 'sum'), ...extra });
  const bare = project({ certs: false });
  assert.match(bare.ok(['preflight', 'release', '--soft'], ci(bare)), /::warning::Skipping release publish.*OTA_PRIVATE_KEY.*RELEASES_TOKEN/);
  assert.equal(fs.readFileSync(out(bare), 'utf8'), 'ready=false\n');
  assert.match(fs.readFileSync(path.join(bare.base, 'sum'), 'utf8'), /docs\/ota\.md/);
  fails(bare.ota(['preflight', 'release'], ci(bare)), /::error::/);

  const p = project();
  const secrets = { OTA_PRIVATE_KEY: keypair('release').privatePem, RELEASES_TOKEN: 'tok' };
  p.ok(['preflight', 'release', '--action', 'promote', '--soft'], ci(p, secrets));
  assert.equal(fs.readFileSync(out(p), 'utf8'), 'ready=true\n');
  assert.ok(p.gh.calls().every((c) => c.token === 'tok' && !c.key));
  assert.match(p.ok(['preflight', 'release', '--soft'], ci(p, secrets)), /recorded fingerprint/);
  fails(p.ota(['preflight', 'release', '--action', 'rollback', '--soft'], ci(p, { ...secrets, OTA_PRIVATE_KEY: keypair('lab').privatePem })), /does not match/);
  fails(p.ota(['preflight', 'lab', '--action', 'promote']), /goes to release/);
  p.gh.set({ repo: null });
  assert.match(p.ok(['preflight', 'release', '--action', 'rollback', '--soft'], ci(p, secrets)), /Cannot reach o\/r/);
});

test('the CI steps run a tagged release end to end', () => {
  const p = recorded(project());
  p.git('update-ref', 'refs/remotes/origin/main', 'HEAD');
  const env = { GITHUB_ACTIONS: 'true', GITHUB_EVENT_NAME: 'push', GITHUB_REF: 'refs/tags/ota-v1.2.3', GITHUB_REF_NAME: 'ota-v1.2.3', GITHUB_OUTPUT: path.join(p.base, 'out') };
  p.ok(['ci-plan'], env);
  assert.equal(fs.readFileSync(env.GITHUB_OUTPUT, 'utf8'), 'action=publish\nchannel=release\npublish=true\n');
  fails(p.ota(['ci-run'], env), /No release signing key/);
  p.ok(['ci-run'], { ...env, OTA_PRIVATE_KEY: keypair('release').privatePem, RELEASES_TOKEN: 'tok' });
  assert.equal(feed.decode(p.gh.asset('ota-release', 'manifest-release-1.multipart'), keypair('release').cert).info.version, '1.2.3');
  p.commit('off main');
  fails(p.ota(['ci-plan'], env), /from main/);
});

test('serve and --test commands use only throwaway state', async () => {
  const p = project({ certs: false });
  const probe = net.createServer();
  await new Promise((r) => probe.listen(0, '127.0.0.1', r));
  const port = String(probe.address().port);
  await new Promise((r) => probe.close(r));
  const env = { LIPSYNC_OTA_TEST_PORT: port };
  const child = spawn(process.execPath, [CLI, 'serve'], { env: { ...p.env, ...env } });
  try {
    await new Promise((resolve, reject) => { child.stdout.once('data', resolve); child.once('exit', reject); });
    p.ok(['publish', 'lab', '--test'], env);
    p.ok(['promote', '--test'], env);
    const url = `http://127.0.0.1:${port}/ota-release/manifest-release-1.multipart`;
    const body = async () => Buffer.from(await (await fetch(url)).arrayBuffer());
    const e = feed.decode(await body());
    assert.ok(e.json.launchAsset.url.startsWith(`http://127.0.0.1:${port}/ota-release/`));
    p.ok(['fault', 'unsigned']);
    const broken = await body();
    assert.throws(() => feed.decode(broken), /not signed/);
    p.ok(['fault', 'none']);
    p.ok(['rollback', 'release', '--embedded', '--test'], env);
    assert.ok(feed.decode(await body()).embedded);
    assert.match(p.ok(['status', '--test'], env), /embedded/);
    assert.equal(p.gh.calls().length, 0);
  } finally { child.kill(); }
});

test('lint and doctor', () => {
  const real = spawnSync(process.execPath, [CLI, 'lint'], { env: cleanEnv({ LIPSYNC_OTA_ROOT: REPO }), encoding: 'utf8' });
  assert.equal(real.status, 0, real.stderr);
  const p = recorded(project());
  assert.match(p.ok(['doctor']), /matches the fingerprint/);
  p.file('Mobile/package-lock.json', JSON.stringify({ packages: { 'node_modules/expo-updates': { version: '2.0.0' } } }));
  fails(p.ota(['lint']), /does not match expo-updates 2\.0\.0/);
  fs.rmSync(path.join(p.root, 'Mobile/package-lock.json'));
  write(path.join(p.root, 'Mobile/certs/stray.txt'), 'x');
  fails(p.ota(['lint']), /Unexpected file/);
});
