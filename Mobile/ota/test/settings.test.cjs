'use strict';
const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('fs');
const path = require('path');
const S = require('../lib/settings.cjs');
const { keypair, temp, write } = require('./helpers.cjs');

function root({ certs = [], runtime = { runtime: 3, fingerprint: '' } } = {}) {
  const dir = temp();
  write(path.join(dir, 'Mobile/runtime.json'), JSON.stringify(runtime));
  write(path.join(dir, 'Config/release.env'), '# c\nLIPSYNC_RELEASES_REPO="o/r"\n');
  for (const ch of certs) write(path.join(dir, `Mobile/certs/${ch}.crt`), keypair(ch).certPem);
  return { LIPSYNC_OTA_ROOT: dir };
}

test('updates are off without a certificate', () => {
  assert.deepEqual(S.updatesConfig('lab', {}, root()), { runtimeVersion: 'lab-3', updates: { enabled: false } });
});

test('a certificate turns on signed updates', () => {
  const { runtimeVersion, updates } = S.updatesConfig('release', {}, root({ certs: ['release'] }));
  assert.equal(runtimeVersion, 'release-3');
  assert.equal(updates.enabled, true);
  assert.equal(updates.url, 'https://github.com/o/r/releases/download/ota-release/manifest-release-3.multipart');
  assert.equal(updates.codeSigningCertificate, 'certs/release.crt');
  assert.deepEqual(updates.codeSigningMetadata, { keyid: 'main', alg: 'rsa-v1_5-sha256' });
  assert.equal(updates.checkAutomatically, 'ON_LOAD');
  assert.equal(updates.fallbackToCacheTimeout, 0);
  assert.equal(updates.maxUpdatesToKeep, 3);
});

test('LIPSYNC_OTA forces updates off or required', () => {
  assert.equal(S.updatesConfig('lab', {}, { ...root({ certs: ['lab'] }), LIPSYNC_OTA: 'off' }).updates.enabled, false);
  assert.equal(S.updatesConfig('lab', { enabled: false }, root({ certs: ['lab'] })).updates.enabled, false);
  assert.throws(() => S.updatesConfig('lab', {}, { ...root(), LIPSYNC_OTA: 'require' }), /missing/);
  assert.throws(() => S.updatesConfig('lab', { enabled: true }, root()), /missing/);
  assert.equal(S.updatesConfig('lab', {}, { ...root({ certs: ['lab'] }), LIPSYNC_OTA: 'require' }).updates.enabled, true);
  assert.throws(() => S.updatesConfig('lab', {}, { ...root(), LIPSYNC_OTA: 'on' }), /LIPSYNC_OTA/);
  assert.throws(() => S.updatesConfig('beta', {}, root()), /Unknown channel/);
});

test('shared keys, bad certificates and unpatched expo-updates fail the build', () => {
  const env = root({ certs: ['lab'] });
  write(S.certPath('release', env), keypair('lab').certPem);
  assert.throws(() => S.updatesConfig('lab', {}, env), /different keys/);
  write(S.certPath('release', env), 'junk');
  assert.throws(() => S.updatesConfig('release', {}, env), /not a PEM/);
  fs.mkdirSync(path.join(env.LIPSYNC_OTA_ROOT, 'Mobile/node_modules/expo-updates'), { recursive: true });
  assert.throws(() => S.updatesConfig('lab', {}, env), /not patched/);
});

test('test mode uses the local server and its own certificates', () => {
  const env = { ...root({ certs: ['lab'] }), LIPSYNC_OTA_TEST: '1', LIPSYNC_OTA_TEST_PORT: '9000' };
  assert.equal(S.updatesConfig('lab', {}, env).updates.enabled, false);
  write(S.certPath('lab', env), keypair('other').certPem);
  const { updates } = S.updatesConfig('lab', {}, env);
  assert.equal(updates.url, 'http://127.0.0.1:9000/ota-lab/manifest-lab-3.multipart');
  assert.equal(updates.codeSigningCertificate, '../.build/ota-test/certs/lab.crt');
  assert.throws(() => S.testPort({ LIPSYNC_OTA_TEST_PORT: '80' }), /port/);
});

test('settings and runtime are validated', () => {
  const env = root();
  write(path.join(env.LIPSYNC_OTA_ROOT, 'Config/release.local.env'), 'LIPSYNC_RELEASES_REPO=l/l\n');
  assert.equal(S.releasesRepo(env), 'l/l');
  assert.equal(S.committedSetting('LIPSYNC_RELEASES_REPO', env), 'o/r');
  assert.equal(S.releasesRepo({ ...env, LIPSYNC_RELEASES_REPO: 'e/e' }), 'e/e');
  assert.throws(() => S.releasesRepo({ ...env, LIPSYNC_RELEASES_REPO: 'nope' }), /owner\/name/);
  for (const bad of ['0', '-1', '1.5', 'x', '']) assert.throws(() => S.parseRuntime(bad), /Runtime/);
  assert.throws(() => S.readRuntime(root({ runtime: { runtime: '1', fingerprint: '' } })), /whole number/);
  assert.throws(() => S.readRuntime(root({ runtime: null })), /whole number/);
  assert.throws(() => S.readRuntime(root({ runtime: { runtime: 1, fingerprint: 'zz' } })), /hex/);
  assert.throws(() => S.readRuntime({ LIPSYNC_OTA_ROOT: temp() }), /Cannot read/);
});

test('replacing a recorded key needs a new runtime', () => {
  const env = root({ certs: ['lab'] });
  const keys = S.keyIds(env);
  assert.ok(S.hasCertificates(env));
  write(S.layout(env).runtime, JSON.stringify({ runtime: 3, fingerprint: 'a'.repeat(64), keys, accepted: [{ fingerprint: 'b'.repeat(64), reason: 'r' }] }));
  assert.deepEqual(S.compatible(S.readRuntime(env)), ['a'.repeat(64), 'b'.repeat(64)]);
  write(S.certPath('release', env), keypair('release').certPem);
  assert.deepEqual(S.rotatedKeys(S.readRuntime(env), env), []);
  write(S.certPath('lab', env), keypair('other').certPem);
  assert.deepEqual(S.rotatedKeys(S.readRuntime(env), env), ['lab']);
  assert.throws(() => S.updatesConfig('lab', {}, env), /--bump/);
  assert.throws(() => S.readRuntime(root({ runtime: { runtime: 1, fingerprint: '', accepted: ['x'] } })), /accepted/);
});
