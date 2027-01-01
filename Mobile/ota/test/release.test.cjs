'use strict';
const test = require('node:test');
const assert = require('node:assert/strict');
const feed = require('../lib/feed.cjs');
const { Channel, promote, KEEP } = require('../lib/release.cjs');
const { context, update, keypair } = require('./helpers.cjs');

const open = (ctx, ch = 'lab', rt = 1) => new Channel(ctx, ch, rt).load();
const live = (ctx, ch = 'lab') => open(ctx, ch).current;
const bundleOf = (text) => feed.assetHash(Buffer.from(`bundle ${text}`));
const runs = (ctx, text, ch = 'lab') => assert.equal(live(ctx, ch).json.launchAsset.hash, bundleOf(text));

test('publish uploads assets before the feed', () => {
  const ctx = context();
  const order = [];
  const { put, replace } = ctx.store;
  ctx.store.put = function (ch, files) { order.push(...files.keys()); return put.call(this, ch, files); };
  ctx.store.replace = function (ch, name, d) { order.push(name); return replace.call(this, ch, name, d); };
  const e = open(ctx).publish(update('a', ['img', 'img']), { message: 'first' });
  assert.equal(e.json.assets.length, 1);
  assert.equal(e.json.assets[0].fileExtension, '.png');
  assert.equal(e.json.assets[0].contentType, 'image/png');
  assert.equal(e.json.metadata.channel, 'lab');
  assert.ok(e.json.launchAsset.url.startsWith('https://github.com/o/r/releases/download/ota-lab/'));
  assert.equal(order.at(-1), 'manifest-lab-1.multipart');
  assert.match(order[0], /\.hbc$/);
  assert.equal(live(ctx).id, e.id);
});

test('times always increase, even when the clock goes back', () => {
  const ctx = context();
  const a = open(ctx).publish(update('a'), {});
  ctx.clock.now -= 100000;
  const b = open(ctx).publish(update('b'), {});
  assert.ok(b.time > a.time);
});

test('empty assets are refused', () => {
  assert.throws(() => open(context()).publish(update('a', ['']), {}), /empty/);
});

test('repeated rollbacks walk back through good updates to the embedded bundle', () => {
  const ctx = context();
  const c = open(ctx);
  const a = c.publish(update('a'), { message: 'A', commit: 'abc', flag: 1 });
  const b = c.publish(update('b'), { message: 'B' });
  const d = c.publish(update('c'), { message: 'C' });
  const r1 = open(ctx).rollback().entry;
  runs(ctx, 'b');
  assert.notEqual(r1.id, b.id);
  assert.ok(r1.time > d.time);
  assert.equal(r1.info.rolledBackFrom, d.id);
  assert.equal(r1.origin, b.id);
  assert.ok(r1.json.extra.promotion, 'lab rollbacks stay promotable');
  const r2 = open(ctx).rollback().entry;
  runs(ctx, 'a');
  assert.equal(r2.origin, a.id);
  assert.equal(r2.info.flag, 1);
  assert.equal(r2.info.commit, 'abc');
  assert.equal(r2.info.message, 'Rolled back to: A');
  const r3 = open(ctx).rollback();
  assert.equal(r3.target, null);
  assert.ok(live(ctx).embedded);
  assert.throws(() => open(ctx).rollback(), /already on the embedded/);
  open(ctx).publish(update('d'), {});
  assert.ok(open(ctx).rollback().entry.embedded, 'rolled-back updates stay out');
});

test('rollback accepts --embedded and --to', () => {
  const ctx = context();
  assert.throws(() => open(ctx).rollback(), /Nothing has been published/);
  const c = open(ctx);
  const a = c.publish(update('a'), {});
  const b = c.publish(update('b'), {});
  c.publish(update('c'), {});
  c.rollback({ to: a.id.slice(0, 8) });
  runs(ctx, 'a');
  assert.throws(() => c.rollback({ to: a.id }), /already running/);
  assert.throws(() => c.rollback({ to: 'zz' }), /No single/);
  c.rollback({ embedded: true, message: 'oops' });
  assert.equal(live(ctx).info.message, 'oops');
  c.rollback({ to: b.id });
  runs(ctx, 'b');
});

test('an update restored with --to counts as good again', () => {
  const ctx = context();
  const c = open(ctx);
  c.publish(update('a'), {});
  const b = c.publish(update('b'), {});
  c.rollback();
  c.rollback({ to: b.id });
  c.publish(update('c'), {});
  c.rollback();
  runs(ctx, 'b');
});

test('rollback refuses missing or corrupt assets', () => {
  const ctx = context();
  const c = open(ctx);
  const a = c.publish(update('a'), {});
  const b = c.publish(update('b'), {});
  ctx.store.replace('lab', a.assets[0].name, Buffer.from('evil'));
  assert.throws(() => open(ctx).rollback(), /corrupt/);
  ctx.store.remove('lab', [a.assets[0].name]);
  assert.throws(() => open(ctx).rollback(), /missing/);
  assert.equal(live(ctx).id, b.id);
});

test('only the newest updates are kept, with shared and other runtimes\' assets', () => {
  const ctx = context();
  const other = open(ctx, 'lab', 2).publish(update('other', ['shared']), {});
  const c = open(ctx);
  const all = [];
  for (let i = 0; i < KEEP + 3; i++) all.push(c.publish(update(`u${i}`, ['shared', `only${i}`]), {}));
  const names = ctx.store.list('lab');
  assert.equal(open(ctx).history.length, KEEP);
  assert.ok(!names.includes(all[0].assets[0].name));
  assert.ok(!names.includes(all[2].assets[2].name));
  assert.ok(names.includes(all[3].assets[2].name));
  for (const a of other.assets) assert.ok(names.includes(a.name));
  assert.equal(open(ctx, 'lab', 2).history.length, 1);
});

test('pruning stops when a kept feed is unreadable', () => {
  const ctx = context();
  const c = open(ctx);
  c.publish(update('a'), {});
  const orphan = feed.assetName(Buffer.from('o'), 'png');
  ctx.store.replace('lab', orphan, Buffer.from('o'));
  ctx.store.replace('lab', 'manifest-lab-9.multipart', Buffer.from('garbage'));
  c.publish(update('b'), {});
  assert.ok(ctx.store.list('lab').includes(orphan));
  assert.match(ctx.logs.join(), /could not clean up/);
});

test('a full release prunes early and then gives up', () => {
  const ctx = context();
  const c = open(ctx);
  c.publish(update('a'), {});
  for (let i = 0; i < 1000; i++) c.names.add(`filler-${i}`);
  const list = ctx.store.list.bind(ctx.store);
  ctx.store.list = (ch) => [...list(ch), ...Array.from({ length: 1000 }, (_, i) => `filler-${i}`)];
  assert.throws(() => c.publish(update('b'), {}), /no room/);
});

test('history recovers from an interrupted swap and ignores bad copies', () => {
  const ctx = context();
  const c = open(ctx);
  c.publish(update('a'), {});
  const b = c.publish(update('b'), {});
  ctx.store.replace('lab', `history-lab-1-5-${'0'.repeat(8)}-0000-0000-0000-${'0'.repeat(12)}.multipart`, Buffer.from('x'));
  ctx.store.remove('lab', ['manifest-lab-1.multipart']);
  assert.equal(live(ctx).id, b.id);
  assert.match(ctx.logs.join(), /Ignoring history/);
});

test('a tampered live feed or a concurrent change stops publishing', () => {
  const ctx = context();
  open(ctx).publish(update('a'), {});
  const stale = open(ctx);
  open(ctx).publish(update('b'), {});
  assert.throws(() => stale.publish(update('c'), {}), /changed while/);
  const forged = feed.encode('directive', feed.directive({ id: live(ctx).id, time: Date.now(), channel: 'lab', runtimeVersion: 'lab-1', info: {} }), keypair('other'));
  ctx.store.replace('lab', 'manifest-lab-1.multipart', forged);
  assert.throws(() => open(ctx), /signature is invalid/);
});

test('promote ships the exact lab bytes with the release config and key', () => {
  const ctx = context();
  const src = open(ctx).publish(update('a', ['img']), { message: 'A', commit: 'abc', fingerprint: 'f' });
  const e = promote(open(ctx), open(ctx, 'release'));
  const got = live(ctx, 'release');
  assert.equal(got.id, e.id);
  assert.equal(got.json.metadata.channel, 'release');
  assert.equal(got.json.extra.expoClient.name, 'LipSync');
  assert.equal(got.json.extra.promotion, undefined);
  assert.equal(got.info.promotedFrom, src.id);
  assert.equal(got.info.message, 'A');
  assert.equal(got.info.commit, 'abc');
  for (const a of got.assets) assert.deepEqual(ctx.store.get('release', a.name), ctx.store.get('lab', a.name));
  assert.ok(got.json.launchAsset.url.includes('/ota-release/'));
  assert.throws(() => feed.decode(ctx.store.get('release', 'manifest-release-1.multipart'), keypair('lab').cert));
});

test('promote can pick an earlier update', () => {
  const ctx = context();
  const a = open(ctx).publish(update('a'), {});
  open(ctx).publish(update('b'), {});
  promote(open(ctx), open(ctx, 'release'), { id: a.id.slice(0, 6), message: 'chosen' });
  runs(ctx, 'a', 'release');
  assert.equal(live(ctx, 'release').info.message, 'chosen');
});

test('promote refusals', () => {
  const ctx = context();
  const go = (o) => promote(open(ctx), open(ctx, 'release'), o);
  assert.throws(go, /Nothing has been published/);
  assert.throws(() => promote(open(ctx, 'release'), open(ctx)), /from lab to release/);
  assert.throws(() => promote(open(ctx), open(ctx, 'release', 2)), /one runtime/);
  const c = open(ctx);
  c.publish(update('a'), { dirty: true });
  assert.throws(go, /uncommitted/);
  c.publish({ ...update('b'), promotion: undefined }, {});
  assert.throws(go, /cannot be promoted/);
  c.publish({ ...update('c'), promotion: { expoClient: {}, blocked: 'why' } }, {});
  assert.throws(go, /why/);
  c.publish(update('d', [], 7), {});
  assert.throws(go, /prepared for release-7/);
  assert.throws(() => go({ id: 'zzzz' }), /No single/);
  const e = c.publish(update('e'), {});
  go();
  assert.throws(go, /already runs/);
  const f = c.publish(update('f'), {});
  ctx.store.replace('lab', f.assets[0].name, Buffer.from('bad'));
  assert.throws(go, /corrupt/);
  assert.equal(live(ctx, 'release').info.promotedFrom, e.id);
  c.rollback({ embedded: true });
  assert.throws(go, /embedded bundle/);
});
