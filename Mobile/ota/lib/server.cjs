'use strict';
// A local stand-in for GitHub Releases, with switches that simulate attacks.
const fs = require('fs');
const http = require('http');
const path = require('path');
const S = require('./settings.cjs');
const feed = require('./feed.cjs');
const keys = require('./keys.cjs');
const { DirStore } = require('./store.cjs');

const FAULTS = ['none', 'bad-signature', 'unsigned', 'wrong-channel', 'wrong-runtime', 'no-hash', 'tampered-asset'];

function testEnv(env = process.env) { return { ...env, LIPSYNC_OTA_TEST: '1' }; }
const keyFile = (ch, env) => path.join(S.layout(env).test, 'keys', `${ch}.key`);

/** Creates throwaway keys for both channels. */
function ensureTestKeys(env = process.env) {
  const e = testEnv(env);
  for (const ch of S.CHANNELS) {
    const cert = S.certPath(ch, e), key = keyFile(ch, e);
    let ok = false;
    try { ok = fs.existsSync(key) && !!keys.signer(keys.parsePrivateKey(fs.readFileSync(key, 'utf8'), key), S.readCertificate(ch, e).cert); } catch { ok = false; }
    if (ok) continue;
    const made = keys.generate(`LipSync OTA test ${ch}`, { bits: 2048, years: 1 });
    fs.rmSync(key, { force: true });
    keys.writeSecret(key, made.privatePem);
    fs.mkdirSync(path.dirname(cert), { recursive: true });
    fs.writeFileSync(cert, made.certPem);
  }
}

function testStore(env = process.env) {
  return new DirStore(path.join(S.layout(env).test, 'releases'), (ch) => S.testBase(ch, env));
}

function testSigner(ch, env = process.env) {
  const found = S.readCertificate(ch, testEnv(env));
  if (!found || !fs.existsSync(keyFile(ch, env))) S.fail('No test keys. Run scripts/ota serve first.');
  return keys.signer(keys.parsePrivateKey(fs.readFileSync(keyFile(ch, env), 'utf8'), 'The test key'), found.cert);
}

const faultFile = (env) => path.join(S.layout(env).test, 'fault');
function setFault(name, env = process.env) {
  if (!FAULTS.includes(name)) S.fail(`Unknown fault "${name}". Use one of: ${FAULTS.join(', ')}`);
  fs.mkdirSync(S.layout(env).test, { recursive: true });
  fs.writeFileSync(faultFile(env), name);
}
function getFault(env = process.env) {
  try { return fs.readFileSync(faultFile(env), 'utf8').trim() || 'none'; } catch { return 'none'; }
}

function breakFeed(data, ch, fault, env) {
  if (fault === 'none' || fault === 'tampered-asset') return data;
  const { part, json } = feed.decode(data);
  const other = ch === 'lab' ? 'release' : 'lab';
  const binding = part === 'manifest' ? { set: (c, r) => { json.metadata.channel = c; json.runtimeVersion = r; } }
    : { set: (c, r) => { json.extra.channel = c; json.extra.runtimeVersion = r; } };
  const rv = part === 'manifest' ? json.runtimeVersion : json.extra.runtimeVersion;
  const n = Number(rv.split('-')[1]);
  switch (fault) {
    case 'bad-signature': return feed.encode(part, json, testSigner(other, env));
    case 'unsigned': return Buffer.from(data.toString().replace(/expo-signature:.*\r\n/, ''));
    case 'wrong-channel': binding.set(other, rv); break;
    case 'wrong-runtime': binding.set(ch, `${ch}-${n + 1}`); break;
    case 'no-hash': if (json.launchAsset) delete json.launchAsset.hash; break;
  }
  return feed.encode(part, json, testSigner(ch, env));
}

function createServer(env = process.env, log = console.log) {
  const store = testStore(env);
  return http.createServer((req, res) => {
    let url;
    try { url = new URL(req.url, 'http://127.0.0.1'); } catch { url = new URL('http://127.0.0.1/'); }
    const leaked = ['eas-client-id', 'expo-fatal-error'].filter((h) => req.headers[h]);
    const send = (status, body, headers = {}) => {
      log(`${status} ${url.pathname}${leaked.length ? ` LEAKED ${leaked.join(',')}` : ''}`);
      res.writeHead(status, { 'content-type': 'application/octet-stream', 'content-length': body.length, ...headers });
      res.end(req.method === 'HEAD' ? undefined : body);
    };
    const m = /^\/(blob\/)?ota-(release|lab)\/([\w.-]+)$/.exec(url.pathname);
    if (!m || !['GET', 'HEAD'].includes(req.method)) return send(404, Buffer.from('Not Found'));
    const [, blob, ch, name] = m;
    let data = name.startsWith('.') ? null : store.get(ch, name);
    if (!data) return send(404, Buffer.from('Not Found'));
    // GitHub redirects downloads to another host path.
    if (!blob) return send(302, Buffer.alloc(0), { location: `/blob/ota-${ch}/${name}` });
    const fault = getFault(env);
    try {
      if (name.startsWith('manifest-')) data = breakFeed(data, ch, fault, env);
      else if (fault === 'tampered-asset' && feed.ASSET_NAME.test(name) && data.length) {
        data = Buffer.from(data);
        data[data.length - 1] ^= 0xff;
      }
    } catch (e) { return send(500, Buffer.from(e.message)); }
    send(200, data);
  });
}

module.exports = { FAULTS, ensureTestKeys, testStore, testSigner, setFault, getFault, createServer, testEnv };
