'use strict';
// Where update files live: a GitHub prerelease per channel, or a folder for tests.
const fs = require('fs');
const os = require('os');
const path = require('path');
const { spawnSync } = require('child_process');
const { fail, tag, githubBase } = require('./settings.cjs');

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
  if (env.RELEASES_TOKEN) copy.GH_TOKEN = env.RELEASES_TOKEN;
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
  }
  base(ch) { return githubBase(this.repo, ch); }

  check() {
    const result = this.gh(['repo', 'view', this.repo, '--json', 'visibility,viewerPermission,isEmpty'], { allowFail: true });
    if (!result.ok) fail(`Cannot reach ${this.repo}. Check that it exists and that RELEASES_TOKEN or gh can write to it.`);
    const info = JSON.parse(result.text);
    if (info.visibility !== 'PUBLIC') fail(`${this.repo} must be public so iPhones can download updates`);
    if (!['WRITE', 'MAINTAIN', 'ADMIN'].includes(info.viewerPermission)) fail(`No write access to ${this.repo}`);
    if (info.isEmpty) fail(`${this.repo} has no commits. Add a README so releases can be tagged.`);
  }

  release(ch) {
    if (this.ids[ch]) return this.ids[ch];
    const result = this.gh(['api', `repos/${this.repo}/releases/tags/${tag(ch)}`], { allowFail: true });
    if (!result.ok) {
      if (/404|Not Found/i.test(result.stderr)) return null;
      fail(`Cannot read ${tag(ch)} in ${this.repo}: ${result.stderr}`);
    }
    const release = JSON.parse(result.text);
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
      '--jq', '.[] | {id, name, state} | @json']);
    return text.split('\n').filter(Boolean).map((line) => JSON.parse(line));
  }
  list(ch) { return this.assets(ch).filter((a) => a.state === 'uploaded').map((a) => a.name); }

  download(asset) {
    return this.gh(['api', '-H', 'Accept: application/octet-stream', `repos/${this.repo}/releases/assets/${asset.id}`]).stdout;
  }
  get(ch, name) { return this.getMany(ch, [name]).get(name); }
  getMany(ch, names) {
    const found = new Map(names.length ? this.assets(ch).filter((a) => a.state === 'uploaded').map((a) => [a.name, a]) : []);
    return new Map(names.map((n) => [n, found.has(n) ? this.download(found.get(n)) : null]));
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
    const fresh = assets.find((a) => a.name === next);
    if (!fresh) fail(`Upload of ${name} did not arrive`);
    const old = assets.find((a) => a.name === name);
    if (old) this.delete(old);
    for (let attempt = 1; ; attempt++) {
      const result = this.gh(['api', '-X', 'PATCH', `repos/${this.repo}/releases/assets/${fresh.id}`, '-f', `name=${name}`],
        { allowFail: attempt < 4 });
      if (result.ok) return;
      spawnSync('sleep', [String(attempt)]);
    }
  }
  delete(asset) { this.gh(['api', '-X', 'DELETE', `repos/${this.repo}/releases/assets/${asset.id}`]); }
  remove(ch, names) {
    if (!names.length) return;
    const doomed = new Set(names);
    for (const asset of this.assets(ch)) if (doomed.has(asset.name)) this.delete(asset);
  }
}

module.exports = { DirStore, GitHubStore, run, ghEnv };
