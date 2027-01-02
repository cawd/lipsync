'use strict';
const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('fs');
const path = require('path');
const { plan, STEP, ENVIRONMENT } = require('../lib/ci.cjs');
const { REPO } = require('./helpers.cjs');

const repo = (o = {}) => ({ runtime: 2, onMain: () => true, mainRuntime: () => 2, onMaintenance: () => false, ...o });
const ID = '0f8fad5b-d9cb-469f-a165-70867728950e';
const off = (o = {}) => repo({ onMain: () => false, ...o });
const manual = (inputs) => ({ name: 'workflow_dispatch', ref: 'refs/heads/main', refName: 'main', inputs });
const workflow = fs.readFileSync(path.join(REPO, '.github/workflows/ota.yml'), 'utf8');

test('manual runs default to a lab dry run', () => {
  assert.deepEqual(plan(manual({}), repo()).args, ['publish', 'lab', '--dry-run']);
  assert.deepEqual(plan(manual({ action: 'rollback', channel: 'release', publish: 'false' }), off()).args, ['rollback', 'release', '--dry-run']);
  assert.deepEqual(plan(manual({ action: 'promote', publish: false }), repo()).args, ['promote', '--dry-run']);
});

test('manual runs can label a version', () => {
  assert.deepEqual(plan(manual({ channel: 'release', publish: true, version: '1.2.3' }), repo()).args, ['publish', 'release', '--yes', '--version', '1.2.3']);
  assert.throws(() => plan(manual({ version: 'next' }), repo()), /1\.2\.3/);
  assert.throws(() => plan(manual({ action: 'rollback', version: '1.2.3' }), repo()), /only applies/);
  assert.throws(() => plan({ name: 'push', ref: 'refs/tags/ota-v1.2.3', refName: 'ota-v1.2.3' }, repo()), /only from main/);
});

test('only releasers publish by hand', () => {
  const guarded = repo({ releasers: ['Alice', 'bob'] });
  const as = (actor, publish = true) => ({ ...manual({ publish }), actor });
  assert.ok(plan(as('alice'), guarded).publish);
  assert.throws(() => plan(as('mallory'), guarded), /may not publish/);
  assert.throws(() => plan(as(''), guarded), /may not publish/);
  assert.ok(!plan(as('mallory', false), guarded).publish);
});

test('pushes to main publish only when automatic updates are on', () => {
  assert.throws(() => plan({ name: 'push', ref: 'refs/heads/main' }, repo()), /are off/);
  assert.match(workflow, /LIPSYNC_OTA_AUTO: \$\{\{ vars\.LIPSYNC_OTA_AUTO \}\}/);
  assert.deepEqual(plan({ name: 'push', ref: 'refs/heads/main' }, repo({ autoChannel: 'release' })).args, ['publish', 'release', '--yes', '--auto']);
  assert.deepEqual(plan({ name: 'push', ref: 'refs/heads/main' }, repo({ autoChannel: 'lab' })).args, ['publish', 'lab', '--yes', '--auto']);
  assert.throws(() => plan({ name: 'push', ref: 'refs/heads/dev' }, repo()), /only from main/);
  assert.throws(() => plan({ name: 'schedule', ref: '' }, repo()), /Unsupported/);
});

test('targets and messages map to flags', () => {
  const go = (i) => plan(manual({ publish: 'true', ...i }), repo()).args;
  assert.deepEqual(go({ action: 'rollback', channel: 'release', target: 'embedded', runtime: '1' }), ['rollback', 'release', '--yes', '--runtime', '1', '--embedded']);
  assert.deepEqual(go({ action: 'rollback', target: 'ABCD1234' }).slice(-2), ['--to', 'abcd1234']);
  assert.deepEqual(go({ action: 'promote', channel: 'lab', target: ID, force: 'true', message: '--force\nnow' }), ['promote', '--yes', '--id', ID, '--force', '--message=--force now']);
  assert.throws(() => go({ action: 'promote' }), /full id/);
  assert.throws(() => go({ action: 'rollback', target: '----' }), /update id/);
  assert.throws(() => go({ action: 'rollback', force: true }), /force only/);
  assert.throws(() => go({ target: 'abcd' }), /only applies/);
  assert.throws(() => go({ action: 'promote', target: 'embedded' }), /full id/);
  assert.throws(() => go({ action: 'rollback', target: '--local' }), /update id/);
  assert.throws(() => go({ action: 'keygen' }), /Unknown action/);
  assert.throws(() => go({ runtime: '1' }), /runtime 2/);
});

test('release changes need main, except publishing an older runtime', () => {
  const rel = { channel: 'release', publish: 'true' };
  assert.throws(() => plan(manual(rel), off()), /from main/);
  assert.throws(() => plan(manual({ ...rel, runtime: '2' }), off()), /from main/);
  assert.throws(() => plan(manual({ ...rel, runtime: '2' }), off({ runtime: 3 })), /runtime 3/);
  assert.throws(() => plan(manual({ ...rel, runtime: '3' }), off({ runtime: 3 })), /from main/);
  assert.throws(() => plan(manual(rel), off({ runtime: 1 })), /from main/);
  assert.throws(() => plan(manual({ action: 'rollback', ...rel, runtime: '1' }), off({ runtime: 1 })), /from main/);
  assert.throws(() => plan(manual({ action: 'promote', publish: 'true', target: ID }), off()), /from main/);
  assert.throws(() => plan(manual({ ...rel, runtime: '1' }), off({ runtime: 1 })), /ota-runtime-1/);
  const kept = { runtime: 1, onMaintenance: () => true };
  assert.throws(() => plan(manual({ ...rel, runtime: '1' }), off({ runtime: 1, mainRuntime: () => null })), /from main/);
  assert.ok(plan(manual({ ...rel, runtime: '1' }), off(kept)).publish);
  assert.ok(plan(manual({ publish: 'true' }), off()).publish, 'lab may come from a branch');
});

test('the workflow matches what scripts/ota expects', () => {
  for (const input of ['action', 'channel', 'publish', 'message', 'version', 'runtime', 'target', 'force']) assert.match(workflow, new RegExp(`\\n      ${input}:`));
  assert.ok(workflow.includes(`- name: ${STEP}\n`));
  assert.match(workflow, /cancel-in-progress: false/);
  assert.match(workflow, /--soft/);
  for (const [, ref] of workflow.matchAll(/uses: (\S+)/g)) assert.match(ref, /@[0-9a-f]{40}$/);
  const job = workflow.slice(0, workflow.indexOf('steps:'));
  assert.ok(!job.includes('secrets.'), 'no job-wide secrets');
  const build = workflow.slice(workflow.indexOf('\n  build:'), workflow.indexOf('\n  rehearse:'));
  assert.ok(build.includes('npm ci') && !build.includes('secrets.') && !build.includes('environment'));
  const jobs = workflow.slice(workflow.indexOf('\njobs:')).split(/\n(?=  \w+:\n)/);
  for (const j of jobs.filter((x) => x.includes('secrets.'))) assert.match(j, new RegExp(`environment: ${ENVIRONMENT}\\n`));
  assert.ok(!/tags:/.test(workflow));
  assert.ok(!workflow.replace(build, '').includes('npm ci'));
  for (const line of workflow.split('\n').filter((l) => /secrets\.OTA/.test(l))) assert.match(line, /(steps|needs)\.plan\.outputs\.channel ==/);
});
