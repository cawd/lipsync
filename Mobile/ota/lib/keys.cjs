'use strict';
// RSA keys and self-signed code signing certificates, using only Node.
const crypto = require('crypto');
const fs = require('fs');
const path = require('path');
const { fail, parseCertificate, sameKey } = require('./settings.cjs');

function der(tag, ...parts) {
  const body = Buffer.concat(parts);
  let length;
  if (body.length < 128) length = Buffer.from([body.length]);
  else {
    const bytes = [];
    for (let n = body.length; n > 0; n >>= 8) bytes.unshift(n & 0xff);
    length = Buffer.from([0x80 | bytes.length, ...bytes]);
  }
  return Buffer.concat([Buffer.from([tag]), length, body]);
}
const seq = (...p) => der(0x30, ...p);
const oid = (hex) => der(0x06, Buffer.from(hex, 'hex'));
const TRUE = der(0x01, Buffer.from([0xff]));

function time(date) {
  const iso = date.toISOString().replace(/[-:T]/g, '').slice(0, 14) + 'Z';
  return date.getUTCFullYear() < 2050 ? der(0x17, Buffer.from(iso.slice(2))) : der(0x18, Buffer.from(iso));
}

const pem = (label, body) =>
  `-----BEGIN ${label}-----\n${body.toString('base64').match(/.{1,64}/g).join('\n')}\n-----END ${label}-----\n`;

/** A certificate with the extensions expo-updates requires. */
function certificate({ privateKey, publicKey }, commonName, years = 10, now = new Date()) {
  const algorithm = seq(oid('2a864886f70d01010b'), der(0x05)); // sha256WithRSAEncryption
  const name = seq(der(0x31, seq(oid('550403'), der(0x0c, Buffer.from(commonName)))));
  const serial = crypto.randomBytes(16);
  serial[0] = (serial[0] & 0x7f) | 0x40;
  const from = new Date(now.getTime() - 24 * 3600 * 1000); // tolerate clock skew
  const to = new Date(now);
  to.setUTCFullYear(to.getUTCFullYear() + years);
  const extensions = seq(
    seq(oid('551d0f'), TRUE, der(0x04, der(0x03, Buffer.from([0x07, 0x80])))), // digitalSignature
    seq(oid('551d25'), TRUE, der(0x04, seq(oid('2b06010505070303')))), // codeSigning
  );
  const tbs = seq(
    der(0xa0, der(0x02, Buffer.from([2]))), der(0x02, serial), algorithm, name,
    seq(time(from), time(to)), name, publicKey.export({ type: 'spki', format: 'der' }),
    der(0xa3, extensions),
  );
  const signature = crypto.sign('sha256', tbs, privateKey);
  return pem('CERTIFICATE', seq(tbs, algorithm, der(0x03, Buffer.from([0]), signature)));
}

function generate(commonName, { bits = 3072, years = 10 } = {}) {
  const pair = crypto.generateKeyPairSync('rsa', { modulusLength: bits });
  return {
    privateKey: pair.privateKey,
    privatePem: pair.privateKey.export({ type: 'pkcs8', format: 'pem' }),
    certPem: certificate(pair, commonName, years),
  };
}

/** Accepts PEM, PEM with escaped newlines, or base64 of PEM. Errors never echo the input. */
function parsePrivateKey(text, what) {
  let value = String(text).trim();
  if (!value.includes('-----BEGIN')) value = Buffer.from(value, 'base64').toString('utf8').trim();
  if (!value.includes('\n')) value = value.replace(/\\n/g, '\n');
  let key;
  try { key = crypto.createPrivateKey(value); } catch { fail(`${what} is not a readable private key`); }
  if (key.asymmetricKeyType !== 'rsa') fail(`${what} is not an RSA key`);
  return key;
}

function signer(privateKey, cert, what = 'The private key') {
  if (!sameKey(crypto.createPublicKey(privateKey), cert.publicKey)) fail(`${what} does not match the certificate`);
  return { privateKey, cert };
}

function throwawaySigner(name = 'LipSync OTA dry run') {
  const made = generate(name, { bits: 2048, years: 1 });
  return { ...signer(made.privateKey, parseCertificate(made.certPem, name)), certPem: made.certPem };
}

function writeSecret(file, contents) {
  fs.mkdirSync(path.dirname(file), { recursive: true, mode: 0o700 });
  fs.writeFileSync(file, contents, { mode: 0o600, flag: 'wx' });
}

module.exports = { generate, certificate, parsePrivateKey, signer, throwawaySigner, writeSecret };
