import type { ExpoConfig } from 'expo/config';
import path from 'path';
import type * as Ota from './ota/config';

// Expo compiles only this file, so load the OTA config through its TypeScript loader.
// eslint-disable-next-line @typescript-eslint/no-require-imports
const { loadModuleSync } = require('@expo/require-utils');
const { updatesConfig }: typeof Ota = loadModuleSync(path.join(__dirname, 'ota/config.ts'));

const channel = process.env.LIPSYNC_CHANNEL === 'release' ? 'release' : 'lab';
const lab = channel === 'lab';
const prefix = process.env.LIPSYNC_BUNDLE_ID_PREFIX || 'com.jasonstock';
const storeURL = process.env.LIPSYNC_APP_STORE_URL;

const config: ExpoConfig = {
  name: lab ? 'LipSync Lab' : 'LipSync',
  slug: 'lipsync',
  version: process.env.LIPSYNC_VERSION || '1.0.0',
  platforms: ['ios'],
  orientation: 'default',
  // Native code keeps the app dark. Only pairing consent follows the system.
  userInterfaceStyle: 'automatic',
  backgroundColor: '#000000',
  ios: {
    bundleIdentifier: `${prefix}.lipsync.capture${lab ? '.lab' : ''}`,
    buildNumber: process.env.LIPSYNC_BUILD || '1',
    appleTeamId: process.env.APPLE_TEAM_ID || undefined,
    supportsTablet: false,
    icon: '../Shared/LipSync.icon',
    // All encryption comes from Apple's CryptoKit and TLS. Revisit this before
    // adding any other implementation, such as SQLCipher. See docs/releasing.md.
    config: { usesNonExemptEncryption: false },
    // Face data and transcripts go only to the user's own Mac, and updates are
    // anonymous downloads, so the developer collects nothing.
    // Statically linked libraries are covered here too.
    privacyManifests: {
      NSPrivacyTracking: false,
      NSPrivacyTrackingDomains: [],
      NSPrivacyCollectedDataTypes: [],
      NSPrivacyAccessedAPITypes: [
        { NSPrivacyAccessedAPIType: 'NSPrivacyAccessedAPICategoryUserDefaults', NSPrivacyAccessedAPITypeReasons: ['CA92.1'] },
        { NSPrivacyAccessedAPIType: 'NSPrivacyAccessedAPICategorySystemBootTime', NSPrivacyAccessedAPITypeReasons: ['35F9.1'] },
        { NSPrivacyAccessedAPIType: 'NSPrivacyAccessedAPICategoryFileTimestamp', NSPrivacyAccessedAPITypeReasons: ['C617.1'] },
        { NSPrivacyAccessedAPIType: 'NSPrivacyAccessedAPICategoryDiskSpace', NSPrivacyAccessedAPITypeReasons: ['E174.1'] },
      ],
    },
    infoPlist: {
      LipSyncChannel: channel,
      ...(storeURL ? { LipSyncAppStoreURL: storeURL } : {}),
      NSBonjourServices: [lab ? '_lipsync-lab._tcp' : '_lipsync._tcp'],
      NSCameraUsageDescription:
        'TrueDepth tracks your face. Your Mac receives face motion and images while you read, and face motion while you preview on your Mac.',
      NSLocalNetworkUsageDescription: 'Find your Mac nearby and connect directly for lip reading.',
    },
  },
  plugins: [
    ['expo-build-properties', { ios: { deploymentTarget: '18.0' } }],
    ['expo-splash-screen', { backgroundColor: '#000000' }],
    './plugins/withLipSync',
  ],
  ...updatesConfig(channel),
};

export default config;
