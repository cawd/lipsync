'use strict';
// The signed Expo Updates v1 multipart body. See docs/ota.md.
const crypto = require('crypto');
const { BOUNDARY, KEY_ID, fail } = require('./settings.cjs');

const OPEN = `--${BOUNDARY}\r\n`;
const CLOSE = `\r\n--${BOUNDARY}--\r\n`;
const MAX_FEED = 1024 * 1024;
const ASSET_NAME = /^[0-9a-f]{64}\.[A-Za-z0-9]{1,12}$/;
const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/;

const sha256 = (data, encoding = 'hex') => crypto.createHash('sha256').update(data).digest(encoding);
const assetHash = (data) => sha256(data, 'base64url');

function assetName(data, ext) {
  const clean = String(ext || '').replace(/^\./, '');
  return `${sha256(data)}.${/^[A-Za-z0-9]{1,12}$/.test(clean) ? clean : 'bin'}`;
}

function encode(part, body, { privateKey, cert }) {
  const json = Buffer.from(JSON.stringify(body));
  const signature = crypto.sign('sha256', json, privateKey);
  if (!crypto.verify('sha256', json, cert.publicKey, signature)) fail('Signing produced an invalid signature');
  const head = `${OPEN}content-disposition: form-data; name="${part}"\r\n` +
    `content-type: application/json; charset=utf-8\r\n` +
    `expo-signature: sig="${signature.toString('base64')}", keyid="${KEY_ID}"\r\n\r\n`;
  const out = Buffer.concat([Buffer.from(head), json, Buffer.from(CLOSE)]);
  if (out.length > MAX_FEED) fail('The update manifest is larger than 1 MiB');
  return out;
}

/** Parses a feed. With a certificate, also verifies the signature. */
function decode(data, cert) {
  const text = Buffer.from(data);
  if (text.length > MAX_FEED || text.subarray(0, OPEN.length).toString() !== OPEN
      || text.subarray(-CLOSE.length).toString() !== CLOSE) fail('Not a LipSync update feed');
  const inner = text.subarray(OPEN.length, -CLOSE.length);
  const split = inner.indexOf('\r\n\r\n');
  if (split < 0) fail('Malformed update feed');
  const headers = {};
  for (const line of inner.subarray(0, split).toString().split('\r\n')) {
    const i = line.indexOf(':');
    if (i > 0) headers[line.slice(0, i).toLowerCase()] = line.slice(i + 1).trim();
  }
  const body = inner.subarray(split + 4);
  if (body.includes(`\r\n--${BOUNDARY}`)) fail('An update feed holds exactly one part');
  const part = /name="(manifest|directive)"/.exec(headers['content-disposition'] || '')?.[1];
  if (!part) fail('The update feed has no manifest or directive');
  const sig = /^sig="([A-Za-z0-9+/=]+)", keyid="([^"]+)"$/.exec(headers['expo-signature'] || '');
  if (!sig || sig[2] !== KEY_ID) fail('The update feed is not signed');
  if (cert && !crypto.verify('sha256', body, cert.publicKey, Buffer.from(sig[1], 'base64'))) {
    fail('The update feed signature is invalid');
  }
  let json;
  try { json = JSON.parse(body.toString('utf8')); } catch { fail('The update feed is not valid JSON'); }
  return describe(part, json);
}

function nameOf(asset) {
  if (!asset || typeof asset.url !== 'string' || !asset.hash) fail('An asset in the manifest has no URL or hash');
  const name = asset.url.slice(asset.url.lastIndexOf('/') + 1);
  if (!ASSET_NAME.test(name)) fail(`Unexpected asset name "${name}"`);
  return name;
}

function describe(part, json) {
  let entry;
  if (!json || typeof json !== 'object') fail('The update feed is not a JSON object');
  if (part === 'manifest') {
    if (json.assets !== undefined && !Array.isArray(json.assets)) fail('The update manifest has a malformed asset list');
    const assets = [json.launchAsset, ...(json.assets || [])].map((a) => ({ name: nameOf(a), hash: a.hash }));
    entry = {
      part, json, id: json.id, time: Date.parse(json.createdAt), runtimeVersion: json.runtimeVersion,
      channel: json.metadata?.channel, info: json.extra?.lipsync || {}, assets,
    };
  } else {
    if (json.type !== 'rollBackToEmbedded') fail(`Unsupported directive "${json.type}"`);
    entry = {
      part, json, id: json.extra?.id, time: Date.parse(json.parameters?.commitTime),
      runtimeVersion: json.extra?.runtimeVersion, channel: json.extra?.channel,
      info: json.extra?.lipsync || {}, assets: [],
    };
  }
  if (!UUID.test(entry.id || '') || !Number.isFinite(entry.time)) fail('The update feed has no valid id or time');
  if (!entry.channel || !String(entry.runtimeVersion).startsWith(`${entry.channel}-`)) {
    fail('The update feed is not bound to a channel');
  }
  entry.embedded = part === 'directive';
  entry.origin = entry.embedded ? 'embedded' : (entry.info.origin || entry.id);
  return entry;
}

function expect(entry, channel, runtimeVersion) {
  if (entry.channel !== channel || entry.runtimeVersion !== runtimeVersion) {
    fail(`Expected an update for ${runtimeVersion}, found one for ${entry.runtimeVersion}`);
  }
  return entry;
}

function manifest({ id, time, channel, runtimeVersion, launchAsset, assets, expoClient, info, promotion }) {
  const extra = { expoClient, lipsync: info };
  if (promotion) extra.promotion = promotion;
  return {
    id, createdAt: new Date(time).toISOString(), runtimeVersion, launchAsset, assets,
    metadata: { channel }, extra,
  };
}

function directive({ id, time, channel, runtimeVersion, info }) {
  return {
    type: 'rollBackToEmbedded', parameters: { commitTime: new Date(time).toISOString() },
    extra: { id, channel, runtimeVersion, lipsync: info },
  };
}

module.exports = { ASSET_NAME, MAX_FEED, sha256, assetHash, assetName, nameOf, encode, decode, expect, manifest, directive };
