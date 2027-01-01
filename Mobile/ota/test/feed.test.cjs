'use strict';
const test = require('node:test');
const assert = require('node:assert/strict');
const crypto = require('crypto');
const fs = require('fs');
const path = require('path');
const { spawnSync } = require('child_process');
const feed = require('../lib/feed.cjs');
const keys = require('../lib/keys.cjs');
const S = require('../lib/settings.cjs');
const { keypair, temp } = require('./helpers.cjs');

const id = '0f8fad5b-d9cb-469f-a165-70867728950e';
const stamp = { id, time: 1_800_000_000_000, channel: 'lab', runtimeVersion: 'lab-1', info: { message: 'héllo' } };
const data = Buffer.from('bundle');
const asset = { hash: feed.assetHash(data), key: 'k', url: `https://x/ota-lab/${feed.assetName(data, 'hbc')}` };
const manifest = (over = {}) => ({ ...feed.manifest({ ...stamp, launchAsset: asset, assets: [], expoClient: {} }), ...over });
const signed = (body = manifest(), part = 'manifest') => feed.encode(part, body, keypair('lab'));
const edit = (buf, a, b) => Buffer.from(buf.toString().replace(a, b));

test('a signed manifest round-trips in the Expo format', () => {
  const buf = signed();
  const text = buf.toString();
  assert.ok(text.startsWith('--lipsync-ota\r\ncontent-disposition: form-data; name="manifest"\r\n'));
  assert.ok(text.endsWith('\r\n--lipsync-ota--\r\n'));
  const sig = /expo-signature: sig="([^"]+)", keyid="main"/.exec(text)[1];
  const body = text.split('\r\n\r\n')[1].split('\r\n--')[0];
  assert.ok(crypto.verify('sha256', Buffer.from(body), { key: keypair('lab').cert.publicKey, padding: crypto.constants.RSA_PKCS1_PADDING }, Buffer.from(sig, 'base64')));
  const e = feed.decode(buf, keypair('lab').cert);
  assert.equal(e.id, id);
  assert.equal(e.time, stamp.time);
  assert.equal(e.info.message, 'héllo');
  assert.equal(e.embedded, false);
  assert.equal(e.assets[0].hash.length, 43);
});

test('a signed rollback directive round-trips', () => {
  const e = feed.decode(signed(feed.directive(stamp), 'directive'), keypair('lab').cert);
  assert.equal(e.embedded, true);
  assert.equal(e.origin, 'embedded');
  assert.equal(e.channel, 'lab');
});

test('tampering and wrong keys are rejected', () => {
  const buf = signed(), cert = keypair('lab').cert;
  assert.throws(() => feed.decode(edit(buf, 'héllo', 'hello'), cert), /signature is invalid/);
  assert.throws(() => feed.decode(buf, keypair('release').cert), /signature is invalid/);
  assert.throws(() => feed.decode(edit(buf, /expo-signature:.*\r\n/, ''), cert), /not signed/);
  assert.throws(() => feed.decode(edit(buf, 'keyid="main"', 'keyid="other"'), cert), /not signed/);
  assert.throws(() => feed.decode(buf.subarray(0, -4), cert), /Not a LipSync/);
  assert.throws(() => feed.decode(Buffer.from('nope'), cert), /Not a LipSync/);
  assert.throws(() => feed.decode(edit(buf, 'name="manifest"', 'name="extensions"'), cert), /no manifest/);
  assert.throws(() => feed.decode(edit(buf, '\r\n--lipsync-ota--', '\r\n--lipsync-ota\r\nx\r\n--lipsync-ota--'), cert), /exactly one part/);
  assert.throws(() => feed.encode('manifest', manifest(), { privateKey: keypair('lab').privateKey, cert: keypair('release').cert }), /invalid signature/);
});

test('malformed or misbound manifests are rejected', () => {
  const bad = (body, re, part) => assert.throws(() => feed.decode(signed(body, part)), re);
  bad(manifest({ launchAsset: { url: asset.url } }), /no URL or hash/);
  bad(manifest({ launchAsset: { ...asset, url: 'https://x/../evil' } }), /Unexpected asset/);
  bad(manifest({ assets: {} }), /malformed/);
  bad(manifest({ id: 'x' }), /no valid id/);
  bad(manifest({ createdAt: 'soon' }), /no valid id/);
  bad(manifest({ metadata: { channel: 'release' } }), /not bound/);
  bad(null, /JSON object/);
  bad({ type: 'noUpdateAvailable' }, /Unsupported directive/, 'directive');
  assert.throws(() => signed(manifest({ pad: 'x'.repeat(feed.MAX_FEED) })), /larger than 1 MiB/);
  const e = feed.decode(signed());
  assert.throws(() => feed.expect(e, 'lab', 'lab-2'), /Expected an update for lab-2/);
  assert.throws(() => feed.expect(e, 'release', 'release-1'), /Expected/);
});

test('asset names are content hashes with a safe extension', () => {
  assert.match(feed.assetName(data, '.png'), /^[0-9a-f]{64}\.png$/);
  assert.match(feed.assetName(data, '../x'), /\.bin$/);
  assert.match(feed.assetName(data, undefined), /\.bin$/);
});

test('certificates are self-signed code signing certificates', () => {
  const { cert, certPem } = keypair('lab');
  assert.ok(cert.keyUsage.includes('1.3.6.1.5.5.7.3.3'));
  assert.equal(cert.ca, false);
  const pair = crypto.generateKeyPairSync('rsa', { modulusLength: 2048 });
  const long = new crypto.X509Certificate(keys.certificate(pair, 'long', 40)); // GeneralizedTime after 2049
  assert.ok(new Date(long.validTo).getUTCFullYear() >= 2050);
  const old = keys.certificate(pair, 'old', 1, new Date(Date.now() - 3 * 365 * 864e5));
  assert.throws(() => S.parseCertificate(old, 'old'), /expired/);
  assert.throws(() => S.parseCertificate('junk', 'junk'), /not a PEM/);
  assert.throws(() => S.parseCertificate(certPem + keypair('lab').privatePem, 'both'), /private key/);
  const r = spawnSync('openssl', ['x509', '-noout', '-text'], { input: certPem, encoding: 'utf8' });
  if (!r.error) {
    assert.equal(r.status, 0);
    assert.match(r.stdout, /Digital Signature/);
    assert.match(r.stdout, /Code Signing/);
  }
});

test('private keys parse in several encodings without echoing input', () => {
  const k = keypair('lab');
  for (const text of [k.privatePem, k.privatePem.replace(/\n/g, '\\n'), Buffer.from(k.privatePem).toString('base64')]) {
    assert.ok(keys.signer(keys.parsePrivateKey(text, 'K'), k.cert));
  }
  assert.throws(() => keys.parsePrivateKey('hunter2-secret', 'K'), (e) => !e.message.includes('hunter2') && /K is not/.test(e.message));
  const ec = crypto.generateKeyPairSync('ec', { namedCurve: 'P-256' }).privateKey.export({ type: 'pkcs8', format: 'pem' });
  assert.throws(() => keys.parsePrivateKey(ec, 'K'), /not an RSA/);
  assert.throws(() => keys.signer(k.privateKey, keypair('release').cert), /does not match/);
});

test('secrets are written privately and never overwritten', () => {
  const file = path.join(temp(), 'a/b.key');
  keys.writeSecret(file, 'one');
  assert.equal(fs.statSync(file).mode & 0o777, 0o600);
  assert.throws(() => keys.writeSecret(file, 'two'));
  assert.equal(fs.readFileSync(file, 'utf8'), 'one');
});
