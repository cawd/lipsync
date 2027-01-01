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
  userInterfaceStyle: 'dark',
  backgroundColor: '#000000',
  ios: {
    bundleIdentifier: `${prefix}.lipsync.capture${lab ? '.lab' : ''}`,
    buildNumber: process.env.LIPSYNC_BUILD || '1',
    appleTeamId: process.env.APPLE_TEAM_ID || undefined,
    supportsTablet: false,
    icon: '../Shared/LipSync.icon',
    infoPlist: {
      LipSyncChannel: channel,
      ...(storeURL ? { LipSyncAppStoreURL: storeURL } : {}),
      NSBonjourServices: [lab ? '_lipsync-lab._tcp' : '_lipsync._tcp'],
      NSCameraUsageDescription:
        'TrueDepth tracks your face. While connected, your Mac can receive your face’s shape and movements. It receives encrypted face and lip images only while you read.',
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
