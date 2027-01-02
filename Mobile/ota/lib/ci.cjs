'use strict';
// Turns a GitHub Actions event into one scripts/ota command. See .github/workflows/ota.yml.
const S = require('./settings.cjs');

const ACTIONS = ['publish', 'promote', 'rollback'];
const VERSION = /^\d+\.\d+\.\d+(?:[-.][0-9A-Za-z.-]{1,40})?$/;
// The GitHub environment that holds the signing keys. Only main may use it.
const ENVIRONMENT = 'release';
const ID = /^[0-9a-f][0-9a-f-]{3,35}$/;
const FULL_ID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/;
const on = (v) => v === true || v === 'true';

/** The only branch besides main that may publish release updates for runtime n. */
const maintenance = (n) => `ota-runtime-${n}`;

/**
 * event: { name, ref, refName, inputs, actor }
 * repo: { runtime, onMain(), mainRuntime(), onMaintenance(n), autoChannel, releasers }
 */
function plan(event, repo) {
  const inputs = event.inputs || {};
  let action, channel, publish, runtime = inputs.runtime || '', auto = false;
  const version = (inputs.version || '').trim();
  const older = () => repo.runtime < (repo.mainRuntime() ?? 0) && repo.onMaintenance(repo.runtime);
  const target = (inputs.target || '').trim().toLowerCase();
  const message = (inputs.message || '').replace(/\s+/g, ' ').trim();

  if (event.name === 'push') {
    if (event.ref !== 'refs/heads/main') S.fail('Automatic updates come only from main');
    if (!repo.autoChannel) S.fail('Automatic updates are off. Set the LIPSYNC_OTA_AUTO variable to release or lab.');
    [action, channel, publish] = ['publish', S.channel(repo.autoChannel), true];
    auto = true;
  } else if (event.name === 'workflow_dispatch') {
    action = inputs.action || 'publish';
    if (!ACTIONS.includes(action)) S.fail(`Unknown action "${action}"`);
    channel = action === 'promote' ? 'release' : S.channel(inputs.channel || 'lab');
    publish = on(inputs.publish);
    if (publish && repo.releasers) {
      const actor = String(event.actor || '').toLowerCase();
      if (!repo.releasers.some((r) => r.toLowerCase() === actor)) {
        S.fail(`${event.actor || 'This account'} may not publish updates. Releasers are listed in LIPSYNC_RELEASERS in Config/release.env.`);
      }
    }
  } else S.fail(`Unsupported event ${event.name}`);

  if (version) {
    if (action !== 'publish') S.fail('version only applies to publish');
    if (!VERSION.test(version)) S.fail('version must look like 1.2.3');
  }

  if (runtime) {
    runtime = String(S.parseRuntime(runtime));
    if (action === 'publish' && Number(runtime) !== repo.runtime) {
      S.fail(`This ref is runtime ${repo.runtime}. Run the workflow on a branch for runtime ${runtime}.`);
    }
  }
  if (action === 'promote' && (publish || target) && !FULL_ID.test(target)) {
    S.fail('promote needs the full id of the lab update as target. Use scripts/ota promote, which fills it in.');
  }
  if (on(inputs.force) && action === 'rollback') S.fail('force only applies to publish and promote');
  if (target) {
    if (action === 'publish') S.fail('target only applies to promote and rollback');
    if (!(action === 'rollback' && target === 'embedded') && !ID.test(target)) {
      S.fail(action === 'rollback' ? 'target must be "embedded" or an update id' : 'target must be an update id');
    }
  }

  if (publish && channel === 'release' && !repo.onMain()) {
    if (action !== 'publish') S.fail(`Run ${action} for release from main.`);
    if (!(runtime && older())) {
      S.fail(`Release updates come from main. To serve an older runtime, use a branch named ${maintenance(repo.runtime)} and set runtime.`);
    }
  }

  const args = action === 'promote' ? ['promote'] : [action, channel];
  args.push(publish ? '--yes' : '--dry-run');
  if (runtime) args.push('--runtime', runtime);
  if (version) args.push('--version', version);
  if (target === 'embedded') args.push('--embedded');
  else if (target) args.push(action === 'promote' ? '--id' : '--to', target);
  if (on(inputs.force)) args.push('--force');
  if (auto) args.push('--auto');
  if (message) args.push(`--message=${message}`);
  return { action, channel, publish, auto, args };
}

// The workflow step that runs the command. dispatch() looks for it by name.
const STEP = 'Run scripts/ota';

module.exports = { plan, maintenance, ACTIONS, STEP, ENVIRONMENT };
