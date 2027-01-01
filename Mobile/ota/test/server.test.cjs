'use strict';
const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('fs');
const path = require('path');
const server = require('../lib/server.cjs');
const feed = require('../lib/feed.cjs');
const S = require('../lib/settings.cjs');
const { Channel } = require('../lib/release.cjs');
const { temp, write, update } = require('./helpers.cjs');

const env = server.testEnv({ LIPSYNC_OTA_ROOT: temp() });
write(path.join(env.LIPSYNC_OTA_ROOT, 'Mobile/runtime.json'), '{"runtime":1,"fingerprint":""}');
server.ensureTestKeys(env);
const ctx = { store: server.testStore(env), signer: (ch) => server.testSigner(ch, env), cert: (ch) => S.readCertificate(ch, env).cert, log() {} };
const channel = new Channel(ctx, 'lab', 1).load();
const entry = channel.publish(update('a'), {});
const logs = [];
let http, base;
test.before(async () => {
  http = server.createServer(env, (l) => logs.push(l));
  await new Promise((r) => http.listen(0, '127.0.0.1', r));
  base = `http://127.0.0.1:${http.address().port}`;
});
test.after(() => { http.closeAllConnections(); http.close(); });

const FEED = '/ota-lab/manifest-lab-1.multipart';
const get = async (p = FEED, o) => { const r = await fetch(base + p, o); return { r, body: Buffer.from(await r.arrayBuffer()) }; };
const bodyOf = (buf) => JSON.parse(buf.toString().split('\r\n\r\n')[1].split('\r\n--')[0]);
const cert = () => ctx.cert('lab');

test('test keys are private and reused', () => {
  const before = cert().fingerprint256;
  server.ensureTestKeys(env);
  assert.equal(cert().fingerprint256, before);
  assert.equal(fs.statSync(path.join(S.layout(env).test, 'keys/lab.key')).mode & 0o777, 0o600);
  assert.throws(() => server.testSigner('lab', { LIPSYNC_OTA_ROOT: temp() }), /No test keys/);
});

test('serves through a redirect as octet-stream, like GitHub', async () => {
  const hop = await get(FEED, { redirect: 'manual' });
  assert.equal(hop.r.status, 302);
  const { r, body } = await get();
  assert.equal(r.headers.get('content-type'), 'application/octet-stream');
  assert.equal(feed.decode(body, cert()).id, entry.id);
  assert.equal((await get(FEED, { method: 'HEAD' })).body.length, 0);
});

test('unknown paths, hidden files and writes are refused', async () => {
  fs.writeFileSync(path.join(ctx.store.folder('lab'), '.hidden'), 'x');
  for (const p of ['/ota-lab/nope', '/ota-lab/.hidden', '/ota-beta/x', '/ota-lab/..%2f..%2fkeys%2flab.key', '/']) {
    assert.equal((await get(p)).r.status, 404, p);
  }
  assert.equal((await get(FEED, { method: 'POST' })).r.status, 404);
});

test('leaked identifying headers are logged', async () => {
  await get(FEED, { headers: { 'EAS-Client-ID': 'x' } });
  assert.match(logs.at(-1), /LEAKED eas-client-id/);
});

test('each fault breaks the feed as described', async () => {
  const withFault = async (f, p) => { server.setFault(f, env); return (await get(p)).body; };
  assert.throws(() => server.setFault('boom', env), /Unknown fault/);
  let b = await withFault('bad-signature');
  assert.throws(() => feed.decode(b, cert()), /signature is invalid/);
  b = await withFault('unsigned');
  assert.throws(() => feed.decode(b, cert()), /not signed/);
  b = await withFault('wrong-channel');
  assert.equal(bodyOf(b).metadata.channel, 'release');
  assert.equal(bodyOf(b).runtimeVersion, 'lab-1');
  b = await withFault('wrong-runtime');
  assert.throws(() => feed.expect(feed.decode(b, cert()), 'lab', 'lab-1'), /lab-2/);
  b = await withFault('no-hash');
  assert.equal(bodyOf(b).launchAsset.hash, undefined);
  const asset = entry.assets[0];
  b = await withFault('tampered-asset', `/ota-lab/${asset.name}`);
  assert.notEqual(feed.assetHash(b), asset.hash);
  assert.equal(feed.assetHash(ctx.store.get('lab', asset.name)), asset.hash, 'stored bytes stay intact');
  assert.equal(feed.decode((await get()).body, cert()).id, entry.id);
  server.setFault('none', env);
});

test('faults also apply to directives', async () => {
  channel.rollback({ embedded: true });
  for (const f of server.FAULTS) {
    server.setFault(f, env);
    assert.equal((await get()).r.status, 200, f);
  }
  server.setFault('wrong-channel', env);
  assert.equal(bodyOf((await get()).body).extra.channel, 'release');
  server.setFault('none', env);
});
