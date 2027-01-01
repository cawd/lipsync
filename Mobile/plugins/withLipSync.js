const { execFileSync } = require('child_process');
const path = require('path');
const { withDangerousMod } = require('expo/config-plugins');

module.exports = function withLipSync(config) {
  return withDangerousMod(config, ['ios', (mod) => {
    execFileSync('sh', [path.join(mod.modRequest.projectRoot, 'scripts/prepare-native.sh')], { stdio: 'inherit' });
    return mod;
  }]);
};
