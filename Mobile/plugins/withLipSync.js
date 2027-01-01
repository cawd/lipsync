const { execFileSync } = require('child_process');
const fs = require('fs');
const path = require('path');
const { withDangerousMod, withFinalizedMod, withInfoPlist, withXcodeProject } = require('expo/config-plugins');

module.exports = function withLipSync(config) {
  config = withDangerousMod(config, ['ios', (mod) => {
    execFileSync('sh', [path.join(mod.modRequest.projectRoot, 'scripts/prepare-native.sh')], { stdio: 'inherit' });
    return mod;
  }]);

  config = withInfoPlist(config, (mod) => {
    const plist = mod.modResults;
    plist.UISupportedInterfaceOrientations = [
      'UIInterfaceOrientationPortrait',
      'UIInterfaceOrientationLandscapeLeft',
      'UIInterfaceOrientationLandscapeRight',
    ];
    plist.UIUserInterfaceStyle = 'Automatic';
    plist.UIStatusBarStyle = 'UIStatusBarStyleLightContent';
    // The app opens no links of its own.
    delete plist.CFBundleURLTypes;
    delete plist.LSMinimumSystemVersion;
    return mod;
  });

  // The template's launch screen follows the system and would flash white.
  config = withFinalizedMod(config, ['ios', (mod) => {
    const { platformProjectRoot, projectName } = mod.modRequest;
    const file = path.join(platformProjectRoot, projectName, 'SplashScreen.storyboard');
    const xml = fs.readFileSync(file, 'utf8');
    fs.writeFileSync(file, xml.replace('<color key="backgroundColor" systemColor="systemBackgroundColor"/>',
      '<color key="backgroundColor" red="0" green="0" blue="0" alpha="1" colorSpace="custom" customColorSpace="sRGB"/>'));
    return mod;
  }]);

  return withXcodeProject(config, (mod) => {
    const configurations = mod.modResults.pbxXCBuildConfigurationSection();
    for (const entry of Object.values(configurations)) {
      if (entry.buildSettings && entry.buildSettings.PRODUCT_BUNDLE_IDENTIFIER) {
        entry.buildSettings.TARGETED_DEVICE_FAMILY = '"1"';
        entry.buildSettings.SUPPORTS_MACCATALYST = 'NO';
        entry.buildSettings.CODE_SIGN_STYLE = 'Automatic';
      }
    }
    return mod;
  });
};
