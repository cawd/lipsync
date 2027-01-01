'use strict';
const test = require('node:test');
const assert = require('node:assert/strict');
const { GitHubStore, PublicStore, Unreachable, run, ghEnv } = require('../lib/store.cjs');
const { Channel, promote } = require('../lib/release.cjs');
const { project, context, update, temp, keypair } = require('./helpers.cjs');

function setup() {
  const p = project({ certs: false });
  const store = () => {
    const s = new GitHubStore('o/r', (args, o = {}) => run('gh', args, { ...o, env: p.env }));
    s.wait = () => {};
    return s;
  };
  return { p, store };
}
const verbs = (p) => p.gh.calls().map((c) => c.args.join(' '));

test('check requires a public, writable repository', () => {
  delete process.env.GITHUB_ACTIONS;
  const { p, store } = setup();
  store().check();
  const repo = p.gh.state().repo;
  p.gh.set({ repo: { ...repo, visibility: 'PRIVATE' } });
  assert.throws(() => store().check(), /must be public/);
  p.gh.set({ repo: { ...repo, viewerPermission: 'READ' } });
  assert.throws(() => store().check(), /write access/);
  process.env.GITHUB_ACTIONS = 'true';
  process.env.GITHUB_REPOSITORY = 'o/r';
  store().check();
  process.env.GITHUB_REPOSITORY = 'fork/r';
  assert.throws(() => store().check(), /only be published from o\/r/);
  delete process.env.GITHUB_ACTIONS;
  delete process.env.GITHUB_REPOSITORY;
  p.gh.set({ repo: null });
  assert.throws(() => store().check(), Unreachable);
});

test('feeds live on a prerelease that is never latest', () => {
  const { p, store } = setup();
  const s = store();
  assert.deepEqual(s.list('lab'), []);
  assert.equal(s.get('lab', 'x'), null);
  s.ensure('lab');
  s.ensure('lab');
  const creates = verbs(p).filter((v) => v.startsWith('release create'));
  assert.equal(creates.length, 1);
  assert.match(creates[0], /release create ota-lab -R o\/r --prerelease --latest=false/);
  const st = p.gh.state();
  st.releases[0].prerelease = false;
  p.gh.set(st);
  store().list('lab');
  assert.ok(verbs(p).includes('release edit ota-lab -R o/r --prerelease --latest=false'));
  p.gh.set({ immutable: true });
  assert.throws(() => store().list('lab'), /immutable/);
  p.gh.set({ immutable: false, apiError: true });
  assert.throws(() => store().list('lab'), /Cannot read ota-lab/);
});

test('replace uploads first, swaps, and retries the rename', () => {
  const { p, store } = setup();
  const s = store();
  s.ensure('lab');
  s.replace('lab', 'manifest-lab-1.multipart', Buffer.from('one'));
  const before = verbs(p).length;
  p.gh.set({ failPatch: 2 });
  s.replace('lab', 'manifest-lab-1.multipart', Buffer.from('two'));
  const calls = verbs(p).slice(before);
  assert.match(calls[0], /^release upload .*next-manifest-lab-1/);
  assert.ok(calls.findIndex((c) => c.includes('DELETE')) > 0);
  assert.equal(calls.filter((c) => c.includes('PATCH')).length, 3);
  assert.deepEqual(s.list('lab'), ['manifest-lab-1.multipart']);
  assert.equal(String(s.get('lab', 'manifest-lab-1.multipart')), 'two');
  p.gh.set({ failPatch: 9 });
  assert.throws(() => s.replace('lab', 'manifest-lab-1.multipart', Buffer.from('three')), /failed/);
});

test('downloads are batched, cached and binary safe', () => {
  const { p, store } = setup();
  const s = store();
  s.ensure('lab');
  const files = new Map(['a', 'b', 'c', 'd'].map((n, i) => [n, Buffer.from([0, 255, 27, i])]));
  s.put('lab', files);
  const names = [...files.keys(), 'missing'];
  const got = s.getMany('lab', names);
  assert.deepEqual(got.get('c'), files.get('c'));
  assert.equal(got.get('missing'), null);
  s.getMany('lab', names);
  assert.equal(verbs(p).filter((v) => v.startsWith('release download')).length, 1);
  assert.equal(verbs(p).filter((v) => v.includes('octet-stream')).length, 0);
  p.gh.set({ noBatch: true });
  assert.deepEqual(store().getMany('lab', names).get('d'), files.get('d'));
  s.remove('lab', ['a', 'b']);
  assert.deepEqual(s.list('lab'), ['c', 'd']);
});

test('a full publish, promote and rollback works through gh', () => {
  const { p, store } = setup();
  const ctx = { ...context(), store: store() };
  const lab = new Channel(ctx, 'lab', 1).load();
  lab.publish(update('a', ['i1', 'i2']), {});
  lab.publish(update('b', ['i3', 'i4']), {});
  lab.rollback();
  promote(lab, new Channel(ctx, 'release', 1).load());
  assert.ok(p.gh.asset('ota-release', 'manifest-release-1.multipart'));
  assert.deepEqual(p.gh.state().releases.map((r) => r.tag), ['ota-lab', 'ota-release']);
});

test('gh keeps its token and gets no signing keys', () => {
  const env = ghEnv({ GH_TOKEN: 't', OTA_PRIVATE_KEY: 'k', OTA_LAB_PRIVATE_KEY: 'k' });
  assert.equal(env.GH_TOKEN, 't');
  assert.ok(!env.OTA_PRIVATE_KEY && !env.OTA_LAB_PRIVATE_KEY);
});

test('previews read public feeds and write nothing', async () => {
  const ctx = context();
  const c = new Channel(ctx, 'lab', 1).load();
  c.publish(update('a'), {});
  c.publish(update('b'), {});
  const fetcher = async (url) => {
    if (url.includes('api.github.com')) {
      if (url.endsWith('ota-release')) return new Response('', { status: 404 });
      return Response.json({ id: 1, assets: ctx.store.list('lab').map((name) => ({ name })) });
    }
    return new Response(ctx.store.get('lab', url.split('/').pop()));
  };
  const store = new PublicStore(temp(), 'o/r', fetcher);
  await store.pull('lab', 'lab-1');
  await store.pull('release', 'release-1');
  assert.equal(store.list('lab').length, 3);
  const view = { ...ctx, store, signer: () => keypair('other') };
  const { target } = new Channel(view, 'lab', 1).load().rollback();
  assert.equal(target.id, c.history[1].id);
  assert.equal(new Channel(view, 'lab', 1).load().current.id, c.current.id);
  promote(new Channel(view, 'lab', 1).load(), new Channel(view, 'release', 1).load());
  await assert.rejects(new PublicStore(temp(), 'o/r', async () => new Response('', { status: 403 })).pull('lab', 'lab-1'), /HTTP 403/);
});
