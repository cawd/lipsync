'use strict';
const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('fs');
const path = require('path');
const { plan, STEP } = require('../lib/ci.cjs');
const { REPO } = require('./helpers.cjs');

const repo = (o = {}) => ({ runtime: 2, onMain: () => true, mainRuntime: () => 2, onMaintenance: () => false, ...o });
const ID = '0f8fad5b-d9cb-469f-a165-70867728950e';
const off = (o = {}) => repo({ onMain: () => false, ...o });
const manual = (inputs) => ({ name: 'workflow_dispatch', ref: 'refs/heads/main', refName: 'main', inputs });
const tag = (t) => ({ name: 'push', ref: `refs/tags/${t}`, refName: t });
const workflow = fs.readFileSync(path.join(REPO, '.github/workflows/ota.yml'), 'utf8');

test('manual runs default to a lab dry run', () => {
  assert.deepEqual(plan(manual({}), repo()).args, ['publish', 'lab', '--dry-run']);
  assert.deepEqual(plan(manual({ action: 'rollback', channel: 'release', publish: 'false' }), off()).args, ['rollback', 'release', '--dry-run']);
  assert.deepEqual(plan(manual({ action: 'promote', publish: false }), repo()).args, ['promote', '--dry-run']);
});

test('tags publish to release with their version', () => {
  assert.deepEqual(plan(tag('ota-v1.2.3'), repo()).args, ['publish', 'release', '--yes', '--version', '1.2.3']);
  assert.throws(() => plan(tag('ota-vnext'), repo()), /ota-v1\.2\.3/);
});

test('pushes to main publish to lab', () => {
  assert.deepEqual(plan({ name: 'push', ref: 'refs/heads/main' }, repo()).args, ['publish', 'lab', '--yes', '--auto']);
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
  assert.throws(() => plan(tag('ota-v1.0.0'), off()), /from main/);
  assert.throws(() => plan(manual({ ...rel, runtime: '2' }), off({ runtime: 3 })), /runtime 3/);
  assert.throws(() => plan(manual({ ...rel, runtime: '3' }), off({ runtime: 3 })), /from main/);
  assert.throws(() => plan(manual(rel), off({ runtime: 1 })), /from main/);
  assert.throws(() => plan(manual({ action: 'rollback', ...rel, runtime: '1' }), off({ runtime: 1 })), /from main/);
  assert.throws(() => plan(manual({ action: 'promote', publish: 'true', target: ID }), off()), /from main/);
  assert.throws(() => plan(manual({ ...rel, runtime: '1' }), off({ runtime: 1 })), /ota-runtime-1/);
  const kept = { runtime: 1, onMaintenance: () => true };
  assert.throws(() => plan(manual({ ...rel, runtime: '1' }), off({ runtime: 1, mainRuntime: () => null })), /from main/);
  assert.ok(plan(manual({ ...rel, runtime: '1' }), off(kept)).publish);
  assert.ok(plan(tag('ota-v1.0.1'), off(kept)).args.includes('1'));
  assert.ok(plan(manual({ publish: 'true' }), off()).publish, 'lab may come from a branch');
});

test('the workflow matches what scripts/ota expects', () => {
  for (const input of ['action', 'channel', 'publish', 'message', 'runtime', 'target', 'force']) assert.match(workflow, new RegExp(`\\n      ${input}:`));
  assert.ok(workflow.includes(`- name: ${STEP}\n`));
  assert.match(workflow, /cancel-in-progress: false/);
  assert.match(workflow, /--soft/);
  for (const [, ref] of workflow.matchAll(/uses: (\S+)/g)) assert.match(ref, /@[0-9a-f]{40}$/);
  const job = workflow.slice(0, workflow.indexOf('steps:'));
  assert.ok(!job.includes('secrets.'), 'no job-wide secrets');
  const build = workflow.slice(workflow.indexOf('\n  build:'), workflow.indexOf('\n  sign:'));
  assert.ok(build.includes('npm ci') && !build.includes('secrets.'));
  assert.ok(!workflow.replace(build, '').includes('npm ci'));
  for (const line of workflow.split('\n').filter((l) => /secrets\.OTA/.test(l))) assert.match(line, /(steps|needs)\.plan\.outputs\.channel ==/);
});
