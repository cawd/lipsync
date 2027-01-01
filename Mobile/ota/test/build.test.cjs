'use strict';
const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('fs');
const path = require('path');
const build = require('../lib/build.cjs');
const { temp, write, project, REPO } = require('./helpers.cjs');

function tree(files) {
  const root = temp();
  for (const [f, d] of Object.entries(files)) write(path.join(root, f), d);
  return { LIPSYNC_OTA_ROOT: root };
}

test('build tools get no secrets or development switches', () => {
  const env = { ...tree({ 'Config/release.env': 'LIPSYNC_BUNDLE_ID_PREFIX=com.x\nLIPSYNC_APP_STORE_URL=https://r\n' }),
    OTA_PRIVATE_KEY: 'k', RELEASES_TOKEN: 't', GH_TOKEN: 't', LIPSYNC_OTA: 'off', EXPO_PUBLIC_LIPSYNC_PREVIEW: 'x', LIPSYNC_OTA_TEST: '1', KEEP: '1' };
  const lab = build.buildEnv('lab', env);
  for (const k of ['OTA_PRIVATE_KEY', 'RELEASES_TOKEN', 'GH_TOKEN', 'LIPSYNC_OTA', 'EXPO_PUBLIC_LIPSYNC_PREVIEW', 'LIPSYNC_APP_STORE_URL']) assert.equal(lab[k], undefined, k);
  assert.equal(lab.LIPSYNC_CHANNEL, 'lab');
  assert.equal(lab.LIPSYNC_OTA_TEST, '1');
  assert.equal(lab.KEEP, '1');
  assert.equal(lab.LIPSYNC_BUNDLE_ID_PREFIX, 'com.x');
  assert.equal(build.buildEnv('release', env).LIPSYNC_APP_STORE_URL, 'https://r');
});

test('exports are read and checked', () => {
  const dir = temp();
  const meta = (ios) => write(path.join(dir, 'metadata.json'), JSON.stringify({ fileMetadata: { ios } }));
  write(path.join(dir, 'b.hbc'), Buffer.from('c61fbc03c103191f00', 'hex'));
  write(path.join(dir, 'assets/abc'), 'img');
  meta({ bundle: 'b.hbc', assets: [{ path: 'assets/abc', ext: 'png' }] });
  assert.equal(build.readExport(dir).assets[0].key, 'abc');
  meta({ bundle: '../outside' });
  assert.throws(() => build.readExport(dir), /escapes/);
  meta({ bundle: 'assets/abc' });
  assert.throws(() => build.readExport(dir), /Hermes/);
  meta(undefined);
  assert.throws(() => build.readExport(dir), /no iOS bundle/);
});

test('only build-time channel switches block promotion', () => {
  const env = tree({ 'Mobile/src/a.ts': 'process.env.EXPO_PUBLIC_LIPSYNC_PREVIEW', 'Mobile/src/a.test.ts': 'process.env.LIPSYNC_CHANNEL' });
  assert.equal(build.promotionBlocker(env), null);
  write(path.join(env.LIPSYNC_OTA_ROOT, 'Mobile/src/deep/b.tsx'), 'process.env.LIPSYNC_CHANNEL');
  assert.match(build.promotionBlocker(env), /b\.tsx reads LIPSYNC_CHANNEL/);
});

test('native inputs follow prepare-native.sh', () => {
  const env = tree({
    'Mobile/scripts/prepare-native.sh': '# Phone/Skipped.swift\ncp Shared/*.swift Phone/A.swift "$root"/Phone/{B,C}.swift \\\n Phone/Fx/*.metal Config/X.plist "$out/"\nfor f in Mac/Dir; do :; done\n',
    'Shared/S.swift': '', 'Shared/.DS_Store': '', 'Phone/Core/K.swift': '', 'Phone/A.swift': '', 'Phone/B.swift': '', 'Phone/C.swift': '',
    'Phone/Skipped.swift': '', 'Phone/Fx/s.metal': '', 'Phone/Fx/sub/t.metal': '', 'Config/X.plist': '', 'Mac/Dir/D.swift': '', 'Mac/Dir/notes.txt': '',
  });
  assert.deepEqual(build.nativeInputs(env), ['Config/X.plist', 'Mac/Dir/D.swift', 'Phone/A.swift', 'Phone/B.swift', 'Phone/C.swift', 'Phone/Core/K.swift', 'Phone/Fx/s.metal', 'Shared/S.swift']);
});

test('every Swift file named in the real prepare-native.sh is fingerprinted', () => {
  const script = fs.readFileSync(path.join(REPO, 'Mobile/scripts/prepare-native.sh'), 'utf8');
  const inputs = build.nativeInputs({ LIPSYNC_OTA_ROOT: REPO });
  for (const [f] of script.matchAll(/(?:Shared|Phone)\/[\w/]+\.swift/g)) assert.ok(inputs.includes(f), f);
});

test('the fingerprint ignores machine-specific settings', async () => {
  const p = project({ certs: false });
  const base = (await build.fingerprint(p.env)).hash;
  p.file('Config/release.local.env', 'LIPSYNC_APP_STORE_URL=https://x\nLIPSYNC_BUNDLE_ID_PREFIX=com.local\n');
  p.file('Shared/.DS_Store', 'x');
  p.file('Mobile/patches/.DS_Store', 'x');
  p.file('Mobile/patches/.gitkeep', '');
  const noisy = { ...p.env, LIPSYNC_CHANNEL: 'lab', LIPSYNC_APP_STORE_URL: 'https://y', APPLE_TEAM_ID: 'T', EXPO_USE_COMMUNITY_AUTOLINKING: '1', NODE_ENV: 'test', GITHUB_ACTIONS: 'true' };
  assert.equal((await build.fingerprint(noisy)).hash, base);
  p.file('Mobile/src/App.tsx', 'changed js');
  assert.equal((await build.fingerprint(p.env)).hash, base);
  p.file('Shared/Core.swift', 'changed');
  const native = (await build.fingerprint(p.env)).hash;
  assert.notEqual(native, base);
  p.file('Mobile/patches/expo-updates+1.0.0.patch', 'changed');
  assert.notEqual((await build.fingerprint(p.env)).hash, native);
});

test('missing dependencies are explained', () => {
  assert.throws(() => build.requireDeps(tree({})), /npm ci/);
});
