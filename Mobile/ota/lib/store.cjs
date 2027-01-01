'use strict';
// Where update files live: a GitHub prerelease per channel, or a folder for tests.
const crypto = require('crypto');
const fs = require('fs');
const os = require('os');
const path = require('path');
const { spawnSync } = require('child_process');
const { Failure, fail, tag, githubBase } = require('./settings.cjs');

class Unreachable extends Failure {}

class DirStore {
  constructor(dir, base) { this.dir = dir; this.baseFor = base; }
  folder(ch) { return path.join(this.dir, tag(ch)); }
  base(ch) { return this.baseFor(ch); }
  check() {}
  ensure(ch) { fs.mkdirSync(this.folder(ch), { recursive: true }); }
  list(ch) {
    const dir = this.folder(ch);
    return fs.existsSync(dir) ? fs.readdirSync(dir).filter((n) => !n.startsWith('.')) : [];
  }
  /** SHA-256 of each stored file, where known. */
  digests(ch) {
    const { createHash } = require('crypto');
    return new Map(this.list(ch).filter((n) => /^[0-9a-f]{64}\./.test(n)).map((n) => [n, createHash('sha256').update(this.get(ch, n)).digest('hex')]));
  }
  get(ch, name) {
    const file = path.join(this.folder(ch), name);
    return fs.existsSync(file) ? fs.readFileSync(file) : null;
  }
  getMany(ch, names) { return new Map(names.map((n) => [n, this.get(ch, n)])); }
  put(ch, files) { for (const [name, data] of files) this.replace(ch, name, data); }
  replace(ch, name, data) {
    this.ensure(ch);
    const temp = path.join(this.folder(ch), `.${name}.${process.pid}`);
    fs.writeFileSync(temp, data);
    fs.renameSync(temp, path.join(this.folder(ch), name));
  }
  remove(ch, names) { for (const n of names) fs.rmSync(path.join(this.folder(ch), n), { force: true }); }
}

function run(cmd, args, { input, env, allowFail = false } = {}) {
  const result = spawnSync(cmd, args, { input, env: env || process.env, maxBuffer: 512 * 1024 * 1024 });
  const out = {
    ok: result.status === 0, stdout: result.stdout || Buffer.alloc(0),
    stderr: String(result.stderr || result.error?.message || '').trim(),
  };
  out.text = out.stdout.toString('utf8').trim();
  if (!out.ok && !allowFail) fail(`${cmd} ${args.slice(0, 2).join(' ')} failed: ${out.stderr}`);
  return out;
}

function ghEnv(env = process.env) {
  const copy = { ...env, GH_PROMPT_DISABLED: '1' };
  delete copy.OTA_PRIVATE_KEY;
  delete copy.OTA_LAB_PRIVATE_KEY;
  return copy;
}

const TITLES = { release: 'LipSync for iPhone updates', lab: 'LipSync Lab for iPhone updates' };

class GitHubStore {
  constructor(repo, gh) {
    this.repo = repo;
    this.gh = gh || ((args, opts = {}) => run('gh', args, { ...opts, env: ghEnv() }));
    this.ids = {};
    this.cache = new Map(); // Asset ids are never reused.
    this.wait = (seconds) => spawnSync('sleep', [String(seconds)]);
  }
  base(ch) { return githubBase(this.repo, ch); }

  check() {
    const actions = process.env.GITHUB_ACTIONS === 'true';
    if (actions && (process.env.GITHUB_REPOSITORY || this.repo).toLowerCase() !== this.repo.toLowerCase()) {
      fail(`Updates can only be published from ${this.repo}`);
    }
    const result = this.gh(['repo', 'view', this.repo, '--json', 'visibility,viewerPermission'], { allowFail: true });
    if (!result.ok) throw new Unreachable(`Cannot reach ${this.repo}. Check that gh can write to it.`);
    const info = JSON.parse(result.text);
    if (info.visibility !== 'PUBLIC') fail(`${this.repo} must be public so iPhones can download updates`);
    // GITHUB_TOKEN reports no viewer permission. The workflow grants contents: write.
    if (!actions && !['WRITE', 'MAINTAIN', 'ADMIN'].includes(info.viewerPermission)) fail(`No write access to ${this.repo}`);
  }

  release(ch) {
    if (this.ids[ch]) return this.ids[ch];
    const result = this.gh(['api', `repos/${this.repo}/releases/tags/${tag(ch)}`], { allowFail: true });
    if (!result.ok) {
      if (/404|Not Found/i.test(result.stderr)) return null;
      fail(`Cannot read ${tag(ch)} in ${this.repo}: ${result.stderr}`);
    }
    const release = JSON.parse(result.text);
    if (release.immutable) fail(`${tag(ch)} in ${this.repo} is immutable. Turn off immutable releases in that repository and delete ${tag(ch)}.`);
    if (!release.prerelease) {
      // Keep the Mac download link, which follows the latest release, intact.
      this.gh(['release', 'edit', tag(ch), '-R', this.repo, '--prerelease', '--latest=false']);
    }
    return (this.ids[ch] = release.id);
  }

  ensure(ch) {
    if (this.release(ch)) return;
    this.gh(['release', 'create', tag(ch), '-R', this.repo, '--prerelease', '--latest=false',
      '--title', TITLES[ch], '--notes', 'Signed over-the-air updates for the iPhone app. Managed by scripts/ota.']);
    if (!this.release(ch)) fail(`Could not create ${tag(ch)} in ${this.repo}`);
  }

  assets(ch) {
    const id = this.release(ch);
    if (!id) return [];
    const { text } = this.gh(['api', '--paginate', `repos/${this.repo}/releases/${id}/assets?per_page=100`,
      '--jq', '.[] | {id, name, state, digest} | @json']);
    return text.split('\n').filter(Boolean).map((line) => JSON.parse(line));
  }
  list(ch) {
    this.listed = { ...this.listed, [ch]: this.assets(ch).filter((a) => a.state === 'uploaded') };
    return this.listed[ch].map((a) => a.name);
  }
  digests(ch) {
    const list = this.listed?.[ch] || this.assets(ch);
    return new Map(list.filter((a) => /^sha256:/.test(a.digest || '')).map((a) => [a.name, a.digest.slice(7)]));
  }

  download(asset) {
    if (!this.cache.has(asset.id)) {
      this.cache.set(asset.id, this.gh(['api', '-H', 'Accept: application/octet-stream', `repos/${this.repo}/releases/assets/${asset.id}`]).stdout);
    }
    return this.cache.get(asset.id);
  }
  get(ch, name) { return this.getMany(ch, [name]).get(name); }
  getMany(ch, names) {
    const found = new Map(names.length ? this.assets(ch).filter((a) => a.state === 'uploaded').map((a) => [a.name, a]) : []);
    const wanted = [...new Set(names)].map((n) => found.get(n)).filter((a) => a && !this.cache.has(a.id));
    if (wanted.length > 2) this.prefetch(ch, wanted);
    return new Map(names.map((n) => [n, found.has(n) ? this.download(found.get(n)) : null]));
  }
  /** Fetches many assets in one gh call. Anything it misses is fetched alone. */
  prefetch(ch, assets) {
    const temp = fs.mkdtempSync(path.join(os.tmpdir(), 'lipsync-ota-'));
    try {
      for (let i = 0; i < assets.length; i += 50) {
        const batch = assets.slice(i, i + 50);
        this.gh(['release', 'download', tag(ch), '-R', this.repo, '-D', temp, ...batch.flatMap((a) => ['-p', a.name])], { allowFail: true });
        for (const a of batch) {
          const file = path.join(temp, a.name);
          // Only content-addressed or write-once files are safe to cache this way.
          if (!fs.existsSync(file) || a.name.startsWith('manifest-')) continue;
          const data = fs.readFileSync(file);
          // A failed batch can leave part of a file. Fetching it alone settles which.
          const hash = /^([0-9a-f]{64})\./.exec(a.name)?.[1];
          if (hash && crypto.createHash('sha256').update(data).digest('hex') !== hash) continue;
          this.cache.set(a.id, data);
        }
      }
    } finally { fs.rmSync(temp, { recursive: true, force: true }); }
  }

  upload(ch, files) {
    const temp = fs.mkdtempSync(path.join(os.tmpdir(), 'lipsync-ota-'));
    try {
      const paths = [...files].map(([name, data]) => {
        fs.writeFileSync(path.join(temp, name), data);
        return path.join(temp, name);
      });
      for (let i = 0; i < paths.length; i += 50) {
        this.gh(['release', 'upload', tag(ch), '-R', this.repo, '--clobber', ...paths.slice(i, i + 50)]);
      }
    } finally { fs.rmSync(temp, { recursive: true, force: true }); }
  }
  put(ch, files) { if (files.size) this.upload(ch, files); }

  /** Uploads under another name first, so the feed is missing only for a moment. */
  replace(ch, name, data) {
    const next = `next-${name}`;
    this.upload(ch, new Map([[next, data]]));
    const assets = this.assets(ch);
    const fresh = assets.find((a) => a.name === next && a.state === 'uploaded');
    if (!fresh) fail(`Upload of ${name} did not arrive`);
    const old = assets.find((a) => a.name === name);
    if (old) this.delete(old);
    for (let attempt = 1; ; attempt++) {
      const result = this.gh(['api', '-X', 'PATCH', `repos/${this.repo}/releases/assets/${fresh.id}`, '-f', `name=${name}`],
        { allowFail: attempt < 4 });
      if (result.ok) return;
      this.wait(attempt);
    }
  }
  delete(asset) { this.gh(['api', '-X', 'DELETE', `repos/${this.repo}/releases/assets/${asset.id}`]); }
  remove(ch, names) {
    if (!names.length) return;
    const doomed = new Set(names);
    for (const asset of this.assets(ch)) if (doomed.has(asset.name)) this.delete(asset);
  }
}

/**
 * A read-only copy of one channel's feeds, fetched without credentials.
 * Assets are left out, so it only serves previews.
 */
class PublicStore extends DirStore {
  constructor(dir, repo, fetcher = fetch) {
    super(dir, (ch) => githubBase(repo, ch));
    this.repo = repo;
    this.fetch = fetcher;
    this.preview = true;
  }
  async pull(ch, rv) {
    const api = (p) => this.fetch(`https://api.github.com/repos/${this.repo}/releases/${p}`,
      { headers: { accept: 'application/vnd.github+json', 'user-agent': 'lipsync-ota' } });
    const res = await api(`tags/${tag(ch)}`);
    if (res.status === 404) return this;
    if (!res.ok) fail(`Cannot read ${tag(ch)} in ${this.repo} (HTTP ${res.status})`);
    const release = await res.json();
    let assets = release.assets || [];
    if (assets.length >= 100) {
      assets = [];
      for (let page = 1; page <= 10; page++) {
        const more = await api(`${release.id}/assets?per_page=100&page=${page}`);
        if (!more.ok) fail(`Cannot list ${tag(ch)} in ${this.repo} (HTTP ${more.status})`);
        const batch = await more.json();
        assets.push(...batch);
        if (batch.length < 100) break;
      }
    }
    this.present = new Set([...(this.present || []), ...assets.map((a) => `${ch}/${a.name}`)]);
    const wanted = assets.map((a) => a.name)
      .filter((n) => n === `manifest-${rv}.multipart` || (n.startsWith(`history-${rv}-`) && /^[\w.-]+$/.test(n)));
    await Promise.all(wanted.map(async (name) => {
      const file = await this.fetch(`${this.base(ch)}/${name}`);
      if (!file.ok) fail(`Cannot download ${name} (HTTP ${file.status})`);
      super.replace(ch, name, Buffer.from(await file.arrayBuffer()));
    }));
    return this;
  }
  has(ch, name) { return !!this.present?.has(`${ch}/${name}`); }
  digests() { return new Map(); }
  put() {}
  replace() {}
  remove() {}
}

module.exports = { DirStore, GitHubStore, PublicStore, Unreachable, run, ghEnv };
