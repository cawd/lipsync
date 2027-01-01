'use strict';
// Publish, promote and roll back updates in one channel's store.
const crypto = require('crypto');
const feed = require('./feed.cjs');
const { Failure, fail, feedName, runtimeVersion } = require('./settings.cjs');

const KEEP = 10;
const MAX_ASSETS = 1000; // GitHub's limit per release.
const HISTORY = /^history-((?:release|lab)-\d+)-(\d+)-([0-9a-f-]{36})\.multipart$/;
const historyName = (e) => `history-${e.runtimeVersion}-${e.time}-${e.id}.multipart`;

const TYPES = {
  png: 'image/png', jpg: 'image/jpeg', jpeg: 'image/jpeg', gif: 'image/gif', webp: 'image/webp',
  svg: 'image/svg+xml', json: 'application/json', ttf: 'font/ttf', otf: 'font/otf', woff: 'font/woff',
  woff2: 'font/woff2', mp3: 'audio/mpeg', wav: 'audio/wav', mp4: 'video/mp4',
};


const REVOKED_KEPT = 50;
const RESERVE = 20; // Room held back so a rollback always fits.

/** What an entry runs, for comparing updates. */
const contentOf = (e) => (e.embedded ? 'embedded' : e.info.content || e.json.launchAsset.hash);
const buildContent = (b) => b.content || feed.assetHash(b.bundle);

/** An asset that is gone or damaged. Other failures may be temporary. */
class BadAsset extends Failure {}

class Channel {
  /** ctx: { store, signer(channel), cert(channel), now(), log() } */
  constructor(ctx, channel, runtime) {
    this.ctx = ctx;
    this.channel = channel;
    this.runtime = runtime;
    this.rv = runtimeVersion(channel, runtime);
    this.store = ctx.store;
    this.base = this.store.base(channel);
  }

  parse(data) { return feed.expect(feed.decode(data, this.ctx.cert(this.channel)), this.channel, this.rv); }

  /** Newest first. The live feed is authoritative. */
  load() {
    const names = this.store.list(this.channel);
    const live = feedName(this.rv);
    const past = names.filter((n) => HISTORY.exec(n)?.[1] === this.rv);
    const files = this.store.getMany(this.channel, names.includes(live) ? [live, ...past] : past);
    const entries = new Map();
    for (const name of past) {
      if (!files.get(name)) continue;
      let entry;
      try { entry = this.parse(files.get(name)); } catch (e) {
        this.ctx.log(`Ignoring ${name}: ${e.message}`);
        continue;
      }
      entries.set(entry.id, { ...entry, file: name });
    }
    let current = null;
    if (files.get(live)) {
      try { current = this.parse(files.get(live)); } catch (e) {
        if (/signature is invalid/.test(e.message)) fail(`${e.message}. If the ${this.channel} key was replaced, run scripts/ota fingerprint --bump.`);
        throw e;
      }
      current.file = entries.get(current.id)?.file || historyName(current);
      entries.set(current.id, current);
    }
    const history = [...entries.values()].sort((a, b) => b.time - a.time);
    // A missing feed after an interrupted swap falls back to the newest copy.
    this.interrupted = !current && history.length ? files.get(history[0].file) : null;
    if (this.interrupted) current = history[0];
    this.names = new Set(names);
    this.current = current;
    this.history = current ? history.filter((e) => e.time <= current.time) : history;
    this.newest = history[0]?.time || 0;
    return this;
  }

  /** Completes a swap that stopped halfway. Returns true if there was one. */
  repair() {
    if (!this.interrupted || this.store.preview) return false;
    this.store.replace(this.channel, feedName(this.rv), this.interrupted);
    this.load();
    return true;
  }

  stamp() {
    const now = this.ctx.now ? this.ctx.now() : Date.now();
    return { id: crypto.randomUUID(), time: Math.max(now, this.newest + 1000), channel: this.channel, runtimeVersion: this.rv };
  }

  find(prefix) {
    const hits = this.history.filter((e) => e.id.startsWith(String(prefix).toLowerCase()));
    if (String(prefix).length < 4 || hits.length !== 1) fail(`No single ${this.rv} update matches "${prefix}". See scripts/ota status.`);
    return hits[0];
  }

  /** Origins withdrawn by a rollback and not restored since, newest first. */
  revoked() {
    const out = [];
    const judged = new Set();
    const judge = (origin, bad) => {
      if (!origin || origin === 'embedded' || judged.has(origin)) return;
      judged.add(origin);
      if (bad) out.push(origin);
    };
    for (const e of this.history) {
      judge(e.origin, false);
      judge(e.info.rolledBackOrigin, true);
      if (Array.isArray(e.info.revoked)) {
        for (const o of e.info.revoked) judge(o, true);
        break;
      }
    }
    return out.slice(0, REVOKED_KEPT);
  }

  /** Content of withdrawn updates still in history. */
  revokedContent() {
    const gone = new Set(this.revoked());
    return new Set(this.history.filter((e) => gone.has(e.origin)).map(contentOf));
  }

  fingerprints() { return [...new Set(this.history.map((e) => e.info.fingerprint).filter(Boolean))]; }

  /** The newest published entry, skipping rollbacks. */
  latest() { return this.history.find((e) => !e.embedded && e.info.kind !== 'rollback') || null; }

  /** Reads and verifies every asset of an entry. */
  assetsOf(entry) {
    if (this.store.preview) {
      const lost = entry.assets.find((a) => !this.store.has(this.channel, a.name));
      if (lost) throw new BadAsset(`Asset ${lost.name} is missing from ${this.channel}`);
      return new Map();
    }
    const files = this.store.getMany(this.channel, [...new Set(entry.assets.map((a) => a.name))]);
    for (const { name, hash } of entry.assets) {
      const data = files.get(name);
      if (!data) throw new BadAsset(`Asset ${name} is missing from ${this.channel}`);
      if (feed.assetHash(data) !== hash || !name.startsWith(feed.sha256(data))) throw new BadAsset(`Asset ${name} is corrupt`);
    }
    return files;
  }

  commit(part, body, files = new Map(), { urgent = false } = {}) {
    const signer = this.ctx.signer(this.channel);
    const data = feed.encode(part, body, signer);
    if (this.store.preview) return feed.expect(feed.decode(data, signer.cert), this.channel, this.rv);
    const entry = this.parse(data);
    const digests = files.size && this.store.digests ? this.store.digests(this.channel) : new Map();
    const stale = ([name]) => !this.names.has(name) || (digests.has(name) && !name.startsWith(digests.get(name)));
    const fresh = new Map([...files].filter(stale));
    const limit = (urgent ? MAX_ASSETS : MAX_ASSETS - RESERVE) - 3;
    const full = () => this.names.size + fresh.size > limit;
    for (const [keep, others] of [[KEEP - 1, KEEP], [3, 3], [1, 0]]) {
      if (!full()) break;
      this.prune(keep, others);
      this.names = new Set(this.store.list(this.channel));
      for (const [name, bytes] of files) if (!this.names.has(name)) fresh.set(name, bytes);
    }
    if (full()) fail('The releases repository has no room for more update files. Remove feeds of retired runtimes.');
    this.store.ensure(this.channel);
    this.store.put(this.channel, fresh); // Assets go up before the feed that names them.
    const before = this.store.get(this.channel, feedName(this.rv));
    const seen = before ? this.parse(before).id : null;
    if (seen && seen !== this.current?.id) fail(`${this.rv} changed while this ran. Try again.`);
    this.store.put(this.channel, new Map([[historyName(entry), data]]));
    this.store.replace(this.channel, feedName(this.rv), data);
    try {
      this.load();
      this.prune(KEEP);
    } catch (e) {
      this.ctx.log(`warning: could not clean up old updates: ${e.message}`);
    }
    return entry;
  }

  /** Keeps `keep` distinct updates here and `others` history entries elsewhere. Live feeds always stay. */
  prune(keep, others = Infinity) {
    const names = this.store.list(this.channel);
    const doomed = new Set();
    const origins = new Set();
    this.history.forEach((e, i) => {
      origins.add(e.origin);
      if (i > 0 && (origins.size > keep || i >= KEEP * 3)) doomed.add(e.file);
    });
    const byRuntime = new Map();
    for (const name of names) {
      const m = HISTORY.exec(name);
      if (m && m[1] !== this.rv) byRuntime.set(m[1], [...(byRuntime.get(m[1]) || []), { name, time: Number(m[2]) }]);
    }
    for (const list of byRuntime.values()) {
      list.sort((a, b) => b.time - a.time).slice(others).forEach((item) => doomed.add(item.name));
    }
    const kept = names.filter((n) => !doomed.has(n) && (HISTORY.test(n) || /^manifest-.*\.multipart$/.test(n)));
    const used = new Set();
    for (const data of this.store.getMany(this.channel, kept).values()) {
      if (!data) continue;
      // Unreadable feeds could still need their assets, so stop cleaning.
      for (const asset of feed.decode(data).assets) used.add(asset.name);
    }
    for (const name of names) if (feed.ASSET_NAME.test(name) && !used.has(name)) doomed.add(name);
    this.store.remove(this.channel, [...doomed].filter((n) => names.includes(n)));
  }

  /** Time of the last return to the embedded bundle, in ms. */
  floor() {
    for (const e of this.history) {
      if (e.embedded) return e.time;
      if (Number.isFinite(e.info.floor)) return e.info.floor;
    }
    return 0;
  }

  ledger(origin, extra = []) {
    const revoked = [...new Set([...extra, ...this.revoked()])].filter((o) => o && o !== origin).slice(0, REVOKED_KEPT);
    const floor = this.floor();
    return { ...(revoked.length ? { revoked } : {}), ...(floor ? { floor } : {}) };
  }

  /** build: { bundle: Buffer, assets: [{ data, ext, key }], expoClient, promotion, content } */
  publish(build, info) {
    const files = new Map();
    const add = (data, ext) => {
      if (!data.length) fail(`An exported ${ext || 'asset'} file is empty, and GitHub cannot store empty files`);
      const name = feed.assetName(data, ext);
      files.set(name, data);
      return { hash: feed.assetHash(data), url: `${this.base}/${name}` };
    };
    const launchAsset = { ...add(build.bundle, 'hbc'), key: feed.sha256(build.bundle, 'hex').slice(0, 32), contentType: 'application/javascript' };
    const seen = new Set();
    const assets = [];
    for (const asset of build.assets) {
      if (seen.has(asset.key)) continue;
      seen.add(asset.key);
      const ext = String(asset.ext).replace(/^\./, '');
      assets.push({ ...add(asset.data, ext), key: asset.key, contentType: TYPES[ext.toLowerCase()] || 'application/octet-stream', fileExtension: `.${ext}` });
    }
    const stamp = this.stamp();
    return this.commit('manifest', feed.manifest({
      ...stamp, launchAsset, assets, expoClient: build.expoClient, promotion: build.promotion,
      info: { ...info, ...(build.content ? { content: build.content } : {}), ...this.ledger(stamp.id), kind: 'publish', origin: stamp.id },
    }), files);
  }

  reissue(entry, info, { expoClient, files, urgent } = {}) {
    const move = (a) => ({ ...a, url: `${this.base}/${feed.nameOf(a)}` });
    const stamp = this.stamp();
    const origin = info.origin || stamp.id;
    const body = feed.manifest({
      ...stamp, launchAsset: move(entry.json.launchAsset), assets: (entry.json.assets || []).map(move),
      expoClient: expoClient || entry.json.extra?.expoClient,
      promotion: entry.channel === this.channel ? entry.json.extra?.promotion : undefined,
      info: { ...info, ...this.ledger(origin, [info.rolledBackOrigin]), origin },
    });
    return this.commit('manifest', body, files, { urgent });
  }

  toEmbedded(info) {
    return this.commit('directive', feed.directive({ ...this.stamp(), info: { ...info, ...this.ledger('embedded', [info.rolledBackOrigin]) } }),
      new Map(), { urgent: true });
  }

  /** Earlier updates that nobody rolled back, newest first. */
  candidates() {
    const bad = new Set([this.current.origin, ...this.revoked()]);
    return this.history.filter((e) => e.time < this.current.time && !bad.has(e.origin));
  }

  rollback({ embedded = false, to, message } = {}) {
    const current = this.current;
    if (!current) fail(`Nothing has been published for ${this.rv}`);
    if (current.embedded && !to) fail(`${this.rv} is already on the embedded bundle`);
    let target = null, files;
    if (to) {
      target = this.find(to);
      if (target.origin === current.origin) fail(`${this.rv} is already running that update`);
      if (!target.embedded) files = this.assetsOf(target);
    } else if (!embedded) {
      for (const e of this.candidates()) {
        try { files = e.embedded ? undefined : this.assetsOf(e); } catch (err) {
          if (!(err instanceof BadAsset)) throw err;
          this.ctx.log(`warning: skipping ${e.id.slice(0, 8)}: ${err.message}`);
          continue;
        }
        target = e;
        break;
      }
    }
    const info = {
      kind: 'rollback', rolledBackFrom: current.id,
      ...(current.embedded ? {} : { rolledBackOrigin: current.origin }),
    };
    if (!target || target.embedded) {
      return { entry: this.toEmbedded({ ...info, message: message || 'Rolled back to the embedded bundle' }), target: null };
    }
    const entry = this.reissue(target, {
      ...carried(target.info), ...info, origin: target.origin,
      message: message || `Rolled back to: ${target.info.message || target.origin.slice(0, 8)}`,
    }, { files, urgent: true });
    return { entry, target };
  }
}

const RESERVED = ['kind', 'origin', 'message', 'commit', 'fingerprint', 'dirty', 'version', 'content', 'promotedFrom',
  'rolledBackFrom', 'rolledBackOrigin', 'revoked', 'floor'];
const CARRIED = ['commit', 'fingerprint', 'dirty', 'version', 'content', 'promotedFrom'];
function carried(info) {
  const out = {};
  for (const [k, v] of Object.entries(info)) {
    if (!RESERVED.includes(k) || (CARRIED.includes(k) && v !== undefined)) out[k] = v;
  }
  return out;
}

function compareVersions(a, b) {
  const split = (v) => { const m = /^(\d+)\.(\d+)\.(\d+)(?:[-.](.*))?$/.exec(v); return m ? [[+m[1], +m[2], +m[3]], m[4] || ''] : null; };
  const x = split(a), y = split(b);
  if (!x || !y) return 0;
  for (let i = 0; i < 3; i++) if (x[0][i] !== y[0][i]) return x[0][i] - y[0][i];
  if (x[1] === y[1]) return 0;
  if (!x[1] || !y[1]) return x[1] ? -1 : 1;
  return x[1].localeCompare(y[1], 'en', { numeric: true });
}

/**
 * Reasons not to ship something. `fingerprints` lists those valid for the runtime;
 * `isOlder(commit, than)` says whether one commit precedes another.
 */
function guard(target, { content, commit, version, fingerprint }, { force, fingerprints, isOlder } = {}) {
  if (fingerprints) {
    const odd = target.fingerprints().find((f) => !fingerprints.includes(f));
    if (odd) fail(`${target.rv} already has updates for different native code (${odd.slice(0, 12)}). Run scripts/ota fingerprint --bump.`);
    if (!fingerprints.includes(fingerprint)) fail(`That update was built for different native code than ${target.rv} expects.`);
  }
  if (force) return;
  const again = 'Add --force to do it anyway.';
  if (target.revokedContent().has(content)) fail(`This same bundle was rolled back on ${target.rv}. ${again}`);
  const last = target.latest();
  if (last && isOlder && commit && last.info.commit && commit !== last.info.commit && isOlder(commit, last.info.commit)) {
    fail(`Commit ${commit.slice(0, 7)} is older than ${String(last.info.commit).slice(0, 7)}, already published to ${target.rv}. ${again}`);
  }
  const prior = target.history.find((e) => e.info.version && e.info.kind !== 'rollback');
  if (version && prior && compareVersions(version, prior.info.version) <= 0) {
    fail(`Version ${version} is not higher than ${prior.info.version}, already published to ${target.rv}. ${again}`);
  }
}

/** Validates a promotion without performing it. */
function checkPromotion(from, to, { id, force, fingerprints, isOlder, allowed } = {}) {
  if (from.channel !== 'lab' || to.channel !== 'release' || from.runtime !== to.runtime) {
    fail('Promotion goes from lab to release within one runtime');
  }
  const source = id ? from.find(id) : from.current;
  if (!source) fail(`Nothing has been published for ${from.rv}. Run scripts/ota publish ${from.channel} first.`);
  if (source.embedded) fail(`${from.rv} is on the embedded bundle, so there is nothing to promote`);
  if (source.info.dirty) fail('That update was built from uncommitted changes. Commit them and publish again.');
  if (to.current && contentOf(to.current) === contentOf(source)) fail(`${to.rv} already runs this bundle (${to.current.id})`);
  const promotion = source.json.extra?.promotion;
  if (!promotion?.expoClient) fail('That update cannot be promoted. Publish it to lab again.');
  if (promotion.blocked) fail(`That update cannot be promoted: ${promotion.blocked}. Use scripts/ota publish ${to.channel}.`);
  if (promotion.expoClient.runtimeVersion && promotion.expoClient.runtimeVersion !== to.rv) {
    fail(`That update was prepared for ${promotion.expoClient.runtimeVersion}, not ${to.rv}`);
  }
  if (allowed) allowed(source.info.commit);
  if (!force) {
    if (from.revoked().includes(source.origin)) fail(`That update was rolled back on ${from.rv}. Add --force to promote it anyway.`);
    const gone = new Set(to.revoked());
    if (to.history.some((e) => gone.has(e.origin) && e.info.promotedFrom === source.origin)) {
      fail(`That update was rolled back on ${to.rv}. Add --force to promote it anyway.`);
    }
  }
  guard(to, { content: contentOf(source), commit: source.info.commit, fingerprint: source.info.fingerprint }, { force, fingerprints, isOlder });
  return source;
}

function promote(from, to, opts = {}) {
  const source = checkPromotion(from, to, opts);
  const files = from.assetsOf(source);
  const expoClient = { ...source.json.extra.promotion.expoClient, runtimeVersion: to.rv };
  return to.reissue(source, {
    ...carried(source.info), kind: 'promote', promotedFrom: source.origin,
    message: opts.message || source.info.message || '',
  }, { expoClient, files });
}

module.exports = { Channel, promote, checkPromotion, guard, contentOf, buildContent, compareVersions, KEEP, RESERVED };
