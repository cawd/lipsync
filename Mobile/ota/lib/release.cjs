'use strict';
// Publish, promote and roll back updates in one channel's store.
const crypto = require('crypto');
const feed = require('./feed.cjs');
const { fail, feedName, runtimeVersion } = require('./settings.cjs');

const KEEP = 10;
const MAX_ASSETS = 1000; // GitHub's limit per release.
const HISTORY = /^history-((?:release|lab)-\d+)-(\d+)-([0-9a-f-]{36})\.multipart$/;
const historyName = (e) => `history-${e.runtimeVersion}-${e.time}-${e.id}.multipart`;

const TYPES = {
  png: 'image/png', jpg: 'image/jpeg', jpeg: 'image/jpeg', gif: 'image/gif', webp: 'image/webp',
  svg: 'image/svg+xml', json: 'application/json', ttf: 'font/ttf', otf: 'font/otf', woff: 'font/woff',
  woff2: 'font/woff2', mp3: 'audio/mpeg', wav: 'audio/wav', mp4: 'video/mp4',
};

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
      current = this.parse(files.get(live));
      current.file = entries.get(current.id)?.file || historyName(current);
      entries.set(current.id, current);
    }
    const history = [...entries.values()].sort((a, b) => b.time - a.time);
    // A missing feed after an interrupted swap falls back to the newest copy.
    if (!current && history.length) current = history[0];
    this.names = new Set(names);
    this.current = current;
    this.history = current ? history.filter((e) => e.time <= current.time) : history;
    this.newest = history[0]?.time || 0;
    return this;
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

  /** Reads and verifies every asset of an entry. */
  assetsOf(entry) {
    if (this.store.preview) return new Map();
    const files = this.store.getMany(this.channel, [...new Set(entry.assets.map((a) => a.name))]);
    for (const { name, hash } of entry.assets) {
      const data = files.get(name);
      if (!data) fail(`Asset ${name} is missing from ${this.channel}`);
      if (feed.assetHash(data) !== hash || !name.startsWith(feed.sha256(data))) fail(`Asset ${name} is corrupt`);
    }
    return files;
  }

  commit(part, body, files = new Map()) {
    const signer = this.ctx.signer(this.channel);
    const data = feed.encode(part, body, signer);
    if (this.store.preview) return feed.expect(feed.decode(data, signer.cert), this.channel, this.rv);
    const entry = this.parse(data);
    const fresh = new Map([...files].filter(([name]) => !this.names.has(name)));
    if (this.names.size + fresh.size + 3 > MAX_ASSETS) {
      this.prune(KEEP - 1);
      this.names = new Set(this.store.list(this.channel));
      for (const [name, bytes] of files) if (!this.names.has(name)) fresh.set(name, bytes);
      if (this.names.size + fresh.size + 3 > MAX_ASSETS) fail('The releases repository has no room for more update files');
    }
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

  prune(keep) {
    const names = this.store.list(this.channel);
    const byRuntime = new Map();
    for (const name of names) {
      const m = HISTORY.exec(name);
      if (m) byRuntime.set(m[1], [...(byRuntime.get(m[1]) || []), { name, time: Number(m[2]) }]);
    }
    const doomed = [];
    const kept = names.filter((n) => /^manifest-.*\.multipart$/.test(n));
    for (const [rv, list] of byRuntime) {
      list.sort((a, b) => b.time - a.time);
      list.forEach((item, i) => (rv === this.rv && i >= keep ? doomed : kept).push(item.name));
    }
    const used = new Set();
    for (const [name, data] of this.store.getMany(this.channel, kept)) {
      if (!data) continue;
      // Unreadable feeds could still need their assets, so stop cleaning.
      for (const asset of feed.decode(data).assets) used.add(asset.name);
    }
    for (const name of names) if (feed.ASSET_NAME.test(name) && !used.has(name)) doomed.push(name);
    this.store.remove(this.channel, doomed);
  }

  /** build: { bundle: Buffer, assets: [{ data, ext, key }], expoClient, promotion } */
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
      info: { ...info, kind: 'publish', origin: stamp.id },
    }), files);
  }

  reissue(entry, info, { expoClient, files } = {}) {
    const move = (a) => ({ ...a, url: `${this.base}/${feed.nameOf(a)}` });
    const stamp = this.stamp();
    const body = feed.manifest({
      ...stamp, launchAsset: move(entry.json.launchAsset), assets: (entry.json.assets || []).map(move),
      expoClient: expoClient || entry.json.extra?.expoClient,
      promotion: entry.channel === this.channel ? entry.json.extra?.promotion : undefined,
      info: { ...info, origin: info.origin || stamp.id },
    });
    return this.commit('manifest', body, files);
  }

  toEmbedded(info) {
    return this.commit('directive', feed.directive({ ...this.stamp(), info }));
  }

  /** The newest earlier update that nobody rolled back. */
  previousGood() {
    const bad = new Set([this.current.origin]);
    const judged = new Set();
    // Newest verdict first: an update restored with --to counts as good again.
    for (const e of this.history) {
      if (!judged.has(e.origin)) judged.add(e.origin);
      const gone = e.info.rolledBackOrigin;
      if (gone && !judged.has(gone)) { judged.add(gone); bad.add(gone); }
    }
    return this.history.find((e) => e.time < this.current.time && !bad.has(e.origin)) || null;
  }

  rollback({ embedded = false, to, message } = {}) {
    const current = this.current;
    if (!current) fail(`Nothing has been published for ${this.rv}`);
    if (current.embedded && !to) fail(`${this.rv} is already on the embedded bundle`);
    let target = null;
    if (to) {
      target = this.find(to);
      if (target.origin === current.origin) fail(`${this.rv} is already running that update`);
    } else if (!embedded) target = this.previousGood();
    const info = {
      kind: 'rollback', rolledBackFrom: current.id,
      ...(current.embedded ? {} : { rolledBackOrigin: current.origin }),
    };
    if (!target || target.embedded) {
      return { entry: this.toEmbedded({ ...info, message: message || 'Rolled back to the embedded bundle' }), target: null };
    }
    const files = this.assetsOf(target);
    const entry = this.reissue(target, {
      ...carried(target.info), ...info, origin: target.origin,
      message: message || `Rolled back to: ${target.info.message || target.origin.slice(0, 8)}`,
    }, { files });
    return { entry, target };
  }
}

const RESERVED = ['kind', 'origin', 'message', 'commit', 'fingerprint', 'dirty', 'version', 'promotedFrom', 'rolledBackFrom', 'rolledBackOrigin'];
function carried(info) {
  const out = {};
  for (const [k, v] of Object.entries(info)) {
    if (!RESERVED.includes(k) || (['commit', 'fingerprint', 'dirty', 'version'].includes(k) && v !== undefined)) out[k] = v;
  }
  return out;
}

function promote(from, to, { id, message } = {}) {
  if (from.channel !== 'lab' || to.channel !== 'release' || from.runtime !== to.runtime) {
    fail('Promotion goes from lab to release within one runtime');
  }
  const source = id ? from.find(id) : from.current;
  if (!source) fail(`Nothing has been published for ${from.rv}. Run scripts/ota publish ${from.channel} first.`);
  if (source.embedded) fail(`${from.rv} is on the embedded bundle, so there is nothing to promote`);
  if (source.info.dirty) fail('That update was built from uncommitted changes. Commit them and publish again.');
  if (to.current && !to.current.embedded && to.current.json.launchAsset.hash === source.json.launchAsset.hash) {
    fail(`${to.rv} already runs this bundle (${to.current.id})`);
  }
  const promotion = source.json.extra?.promotion;
  if (!promotion?.expoClient) fail('That update cannot be promoted. Publish it to lab again.');
  if (promotion.blocked) fail(`That update cannot be promoted: ${promotion.blocked}. Use scripts/ota publish ${to.channel}.`);
  const files = from.assetsOf(source);
  if (promotion.expoClient.runtimeVersion && promotion.expoClient.runtimeVersion !== to.rv) {
    fail(`That update was prepared for ${promotion.expoClient.runtimeVersion}, not ${to.rv}`);
  }
  const expoClient = { ...promotion.expoClient, runtimeVersion: to.rv };
  return to.reissue(source, {
    ...carried(source.info), kind: 'promote', promotedFrom: source.id,
    message: message || source.info.message || '',
  }, { expoClient, files });
}

module.exports = { Channel, promote, KEEP, RESERVED };
