'use strict';
// Settings shared by the app build (ota/config.ts) and scripts/ota. No dependencies.
const fs = require('fs');
const os = require('os');
const path = require('path');
const crypto = require('crypto');

const CHANNELS = ['release', 'lab'];
const BOUNDARY = 'lipsync-ota';
const KEY_ID = 'main';
const ALGORITHM = 'rsa-v1_5-sha256';
const TEST_PORT = 8787;
const SECRETS = { release: 'OTA_PRIVATE_KEY', lab: 'OTA_LAB_PRIVATE_KEY' };

class Failure extends Error {}
function fail(message) { throw new Failure(message); }

function layout(env = process.env) {
  const root = path.resolve(env.LIPSYNC_OTA_ROOT || path.join(__dirname, '../../..'));
  const mobile = path.join(root, 'Mobile');
  const test = path.resolve(env.LIPSYNC_OTA_TEST_DIR || path.join(root, '.build/ota-test'));
  return {
    root, mobile, test,
    certs: path.join(mobile, 'certs'),
    runtime: path.join(mobile, 'runtime.json'),
    keys: path.resolve(env.LIPSYNC_OTA_KEY_DIR || path.join(os.homedir(), '.config/lipsync/ota')),
  };
}

function channel(name) {
  if (!CHANNELS.includes(name)) fail(`Unknown channel "${name}". Use lab or release.`);
  return name;
}

function readEnvFile(file) {
  const values = {};
  if (!fs.existsSync(file)) return values;
  for (const raw of fs.readFileSync(file, 'utf8').split('\n')) {
    const match = /^([A-Z][A-Z0-9_]*)=(.*)$/.exec(raw.trim());
    if (match) values[match[1]] = match[2].trim().replace(/^["']|["']$/g, '');
  }
  return values;
}

function setting(name, env = process.env, fallback = '') {
  if (env[name]) return env[name];
  const config = path.join(layout(env).root, 'Config');
  return readEnvFile(path.join(config, 'release.local.env'))[name]
    || readEnvFile(path.join(config, 'release.env'))[name] || fallback;
}

/** Only what is committed, so every machine sees the same value. */
function committedSetting(name, env = process.env, fallback = '') {
  return readEnvFile(path.join(layout(env).root, 'Config/release.env'))[name] || fallback;
}

function releasesRepo(env = process.env) {
  const repo = setting('LIPSYNC_RELEASES_REPO', env, 'cawd/lipsync-releases');
  if (!/^[\w.-]+\/[\w.-]+$/.test(repo)) fail(`LIPSYNC_RELEASES_REPO must look like owner/name, got "${repo}"`);
  return repo;
}

function parseRuntime(value) {
  const n = Number(value);
  if (!/^[1-9]\d{0,5}$/.test(String(value)) || !Number.isInteger(n)) fail(`Runtime must be a positive whole number, got "${value}"`);
  return n;
}

function readRuntime(env = process.env) {
  const file = layout(env).runtime;
  let data;
  try { data = JSON.parse(fs.readFileSync(file, 'utf8')); } catch (e) { fail(`Cannot read ${file}: ${e.message}`); }
  if (!data || !Number.isInteger(data.runtime)) fail(`${file}: "runtime" must be a whole number`);
  parseRuntime(data.runtime);
  if (typeof data.fingerprint !== 'string' || !/^([0-9a-f]{40,64})?$/.test(data.fingerprint)) {
    fail(`${file}: "fingerprint" must be a hex hash, or empty before the first one is recorded`);
  }
  const hex = (h) => typeof h === 'string' && /^[0-9a-f]{40,64}$/.test(h);
  if (data.accepted !== undefined && !(Array.isArray(data.accepted) && data.accepted.every((a) => a && hex(a.fingerprint) && typeof a.reason === 'string'))) {
    fail(`${file}: "accepted" must list { fingerprint, reason } entries`);
  }
  for (const k of ['keys', 'sources']) {
    if (data[k] !== undefined && (!data[k] || typeof data[k] !== 'object' || Array.isArray(data[k]))) fail(`${file}: "${k}" must be an object`);
  }
  return data;
}

/** Every fingerprint that may be published under this runtime. */
const compatible = (data) => [data.fingerprint, ...(data.accepted || []).map((a) => a.fingerprint)].filter(Boolean);

/** True once any channel has a real certificate, which is when updates can ship. */
const hasCertificates = (env = process.env) => CHANNELS.some((ch) => fs.existsSync(path.join(layout(env).certs, `${ch}.crt`)));

/** Short identifiers of the committed public keys. */
function keyIds(env = process.env) {
  const out = {};
  for (const ch of CHANNELS) {
    const found = readCertificate(ch, { ...env, LIPSYNC_OTA_TEST: '' });
    if (found) out[ch] = crypto.createHash('sha256').update(found.cert.publicKey.export({ type: 'spki', format: 'der' })).digest('hex').slice(0, 16);
  }
  return out;
}

/** Channels whose key differs from the one this runtime was recorded with. */
function rotatedKeys(data, env = process.env) {
  const now = keyIds(env);
  return Object.keys(data.keys || {}).filter((ch) => now[ch] !== data.keys[ch]);
}

const runtimeVersion = (ch, n) => `${channel(ch)}-${parseRuntime(n)}`;
const tag = (ch) => `ota-${channel(ch)}`;
const feedName = (rv) => `manifest-${rv}.multipart`;
const githubBase = (repo, ch) => `https://github.com/${repo}/releases/download/${tag(ch)}`;

function testPort(env = process.env) {
  const port = Number(env.LIPSYNC_OTA_TEST_PORT || TEST_PORT);
  if (!Number.isInteger(port) || port < 1024 || port > 65535) fail('LIPSYNC_OTA_TEST_PORT must be a port number');
  return port;
}
const testBase = (ch, env = process.env) => `http://127.0.0.1:${testPort(env)}/${tag(ch)}`;
const isTest = (env = process.env) => env.LIPSYNC_OTA_TEST === '1';

function parseCertificate(pem, what) {
  if (/PRIVATE KEY/.test(pem)) fail(`${what} contains a private key. Remove it and replace that key.`);
  let cert;
  try { cert = new crypto.X509Certificate(pem); } catch { fail(`${what} is not a PEM certificate`); }
  if (cert.publicKey.asymmetricKeyType !== 'rsa') fail(`${what} is not an RSA certificate`);
  if (!(cert.keyUsage || []).includes('1.3.6.1.5.5.7.3.3')) fail(`${what} is not a code signing certificate`);
  if (cert.subject !== cert.issuer || !cert.verify(cert.publicKey)) fail(`${what} is not self-signed`);
  const now = Date.now();
  if (now < Date.parse(cert.validFrom) || now > Date.parse(cert.validTo)) fail(`${what} is expired or not yet valid`);
  return cert;
}

function certPath(ch, env = process.env) {
  const l = layout(env);
  return path.join(isTest(env) ? path.join(l.test, 'certs') : l.certs, `${channel(ch)}.crt`);
}

function readCertificate(ch, env = process.env) {
  const file = certPath(ch, env);
  if (!fs.existsSync(file)) return null;
  const pem = fs.readFileSync(file, 'utf8');
  return { file, pem, cert: parseCertificate(pem, file) };
}

function sameKey(a, b) {
  const der = (k) => k.export({ type: 'spki', format: 'der' });
  return der(a).equals(der(b));
}

function assertDistinct(env = process.env) {
  const [a, b] = CHANNELS.map((ch) => {
    try { return readCertificate(ch, env); } catch { return null; }
  });
  if (a && b && sameKey(a.cert.publicKey, b.cert.publicKey)) fail('The release and lab channels must use different keys');
}

function assertPatched(env = process.env) {
  const modules = path.join(layout(env).mobile, 'node_modules/expo-updates');
  if (fs.existsSync(modules) && !fs.existsSync(path.join(modules, 'ios/EXUpdates/LipSyncOTA.swift'))) {
    fail('expo-updates is not patched. Run `npx patch-package` in Mobile/, or recreate the patch for this version.');
  }
}

/** The runtimeVersion and updates fields of the Expo config. */
function updatesConfig(ch, options = {}, env = process.env) {
  channel(ch);
  const rv = runtimeVersion(ch, readRuntime(env).runtime);
  const mode = env.LIPSYNC_OTA || '';
  if (!['', 'off', 'require'].includes(mode)) fail(`LIPSYNC_OTA must be "off" or "require", got "${mode}"`);
  const wanted = options.enabled ?? (mode === 'off' ? false : mode === 'require' ? true : undefined);
  if (wanted === false) return { runtimeVersion: rv, updates: { enabled: false } };
  const found = readCertificate(ch, env);
  if (!found) {
    if (wanted) fail(`Updates are enabled for ${ch} but ${certPath(ch, env)} is missing. Run scripts/ota keygen.`);
    return { runtimeVersion: rv, updates: { enabled: false } };
  }
  assertDistinct(env);
  assertPatched(env);
  if (!isTest(env) && rotatedKeys(readRuntime(env), env).includes(ch)) {
    fail(`The ${ch} signing key changed on runtime ${readRuntime(env).runtime}. Run scripts/ota fingerprint --bump so phones start with a clean update cache.`);
  }
  const base = isTest(env) ? testBase(ch, env) : githubBase(releasesRepo(env), ch);
  return {
    runtimeVersion: rv,
    updates: {
      enabled: true,
      url: `${base}/${feedName(rv)}`,
      checkAutomatically: 'ON_LOAD',
      fallbackToCacheTimeout: 0,
      useEmbeddedUpdate: true,
      // Expo joins this path onto the project root, so it must be relative.
      codeSigningCertificate: path.relative(layout(env).mobile, found.file),
      codeSigningMetadata: { keyid: KEY_ID, alg: ALGORITHM },
      disableAntiBrickingMeasures: false,
      enableBsdiffPatchSupport: false,
      excludeFromBackup: true,
      maxUpdatesToKeep: 3,
    },
  };
}

module.exports = {
  CHANNELS, BOUNDARY, KEY_ID, ALGORITHM, SECRETS, TEST_PORT, Failure, fail, layout, channel, setting, committedSetting,
  releasesRepo, parseRuntime, readRuntime, compatible, hasCertificates, keyIds, rotatedKeys, runtimeVersion, tag, feedName, githubBase, testPort, testBase,
  isTest, parseCertificate, certPath, readCertificate, sameKey, assertDistinct, assertPatched, updatesConfig,
};
