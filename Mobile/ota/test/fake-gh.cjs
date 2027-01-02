'use strict';
// A stand-in for the GitHub CLI. State lives in $FAKE_GH_DIR.
const fs = require('fs');
const path = require('path');

const dir = process.env.FAKE_GH_DIR;
const stateFile = path.join(dir, 'state.json');
const args = process.argv.slice(2);
const state = JSON.parse(fs.readFileSync(stateFile, 'utf8'));
const save = () => fs.writeFileSync(stateFile, JSON.stringify(state));
const blob = (id) => path.join(dir, `blob-${id}`);
const die = (msg) => { process.stderr.write(`${msg}\n`); process.exit(1); };
const out = (v) => process.stdout.write(typeof v === 'string' || Buffer.isBuffer(v) ? v : JSON.stringify(v));
const flag = (name) => { const i = args.indexOf(name); return i < 0 ? undefined : args[i + 1]; };
const all = (name) => args.flatMap((a, i) => (a === name ? [args[i + 1]] : []));

fs.appendFileSync(path.join(dir, 'calls'), JSON.stringify({ args, token: process.env.GH_TOKEN || '', key: !!(process.env.OTA_PRIVATE_KEY || process.env.OTA_LAB_PRIVATE_KEY) }) + '\n');
if (state.down) die('gh: not logged in');

const byTag = (t) => state.releases.find((r) => r.tag === t);
const findAsset = (id) => {
  for (const r of state.releases) { const a = r.assets.find((x) => x.id === Number(id)); if (a) return [r, a]; }
  return die('gh: Not Found (HTTP 404)');
};
const cmd = args.slice(0, 2).join(' ');

if (cmd === 'auth status') process.exit(0);
if (cmd === 'secret set') { fs.writeFileSync(path.join(dir, `secret-${args[2]}`), fs.readFileSync(0)); process.exit(0); }
if (cmd === 'workflow run') { if (state.runUrl) out(state.runUrl); process.exit(0); }
if (cmd === 'run list') { out('42\n'); process.exit(0); }
if (cmd === 'run watch') process.exit(state.watchFails ? 1 : 0);
if (cmd === 'run view') { out(`${state.step || 'success'}\n`); process.exit(0); }
if (cmd === 'repo view') {
  if (!state.repo) die('GraphQL: Could not resolve to a Repository');
  out(state.repo); process.exit(0);
}
if (cmd === 'release create') {
  state.releases.push({ id: ++state.next, tag: args[2], prerelease: args.includes('--prerelease'), assets: [] });
  save(); process.exit(0);
}
if (cmd === 'release edit') { byTag(args[2]).prerelease = args.includes('--prerelease'); save(); process.exit(0); }
if (cmd === 'release upload') {
  const r = byTag(args[2]) || die('release not found');
  for (const file of args.slice(args.indexOf('--clobber') + 1)) {
    const name = path.basename(file);
    r.assets = r.assets.filter((a) => a.name !== name);
    const id = ++state.next;
    fs.copyFileSync(file, blob(id));
    r.assets.push({ id, name, state: 'uploaded' });
  }
  save(); process.exit(0);
}
if (cmd === 'release download') {
  if (state.noBatch) die('batch failed');
  for (const a of byTag(args[2]).assets) if (all('-p').includes(a.name)) fs.copyFileSync(blob(a.id), path.join(flag('-D'), a.name));
  process.exit(0);
}
if (args[0] === 'api') {
  const url = args.find((a) => a.startsWith('repos/'));
  const method = flag('-X') || 'GET';
  let m;
  if (url.includes('/contents/')) { if (state.noWorkflow) die('gh: Not Found (HTTP 404)'); out('ota.yml\n'); process.exit(0); }
  if (url.endsWith('/actions/variables/LIPSYNC_CI_RELEASE')) { if (state.noCi) die('gh: Not Found (HTTP 404)'); out('on\n'); process.exit(0); }
  if (url.endsWith('/environments/release/deployment-branch-policies')) { if (state.noCi) die('gh: Not Found (HTTP 404)'); out('main\n'); process.exit(0); }
  if ((m = /releases\/tags\/(.+)$/.exec(url))) {
    if (state.apiError) die('gh: Server Error (HTTP 500)');
    const r = byTag(m[1]) || die('gh: Not Found (HTTP 404)');
    out({ id: r.id, prerelease: r.prerelease, immutable: !!state.immutable }); process.exit(0);
  }
  if ((m = /releases\/(\d+)\/assets/.exec(url))) {
    out(state.releases.find((r) => r.id === Number(m[1])).assets.map((a) => JSON.stringify(a) + '\n').join(''));
    process.exit(0);
  }
  if ((m = /releases\/assets\/(\d+)$/.exec(url))) {
    const [r, a] = findAsset(m[1]);
    if (method === 'DELETE') { r.assets = r.assets.filter((x) => x !== a); save(); process.exit(0); }
    if (method === 'PATCH') {
      if (state.failPatch > 0) { state.failPatch--; save(); die('gh: HTTP 502'); }
      const name = flag('-f').replace(/^name=/, '');
      if (r.assets.some((x) => x.name === name)) die('gh: Validation Failed (HTTP 422)');
      a.name = name; save(); process.exit(0);
    }
    if (flag('-H') !== 'Accept: application/octet-stream') die('missing Accept header');
    out(fs.readFileSync(blob(a.id))); process.exit(0);
  }
}
die(`fake gh: unexpected ${args.join(' ')}`);
