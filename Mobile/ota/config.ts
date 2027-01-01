import type { ExpoConfig } from 'expo/config';

export type Channel = 'release' | 'lab';

export interface UpdatesConfig {
  runtimeVersion: string;
  updates: NonNullable<ExpoConfig['updates']>;
}

// Expo loads app.config.ts without resolving extensionless local imports from nested files.
// eslint-disable-next-line @typescript-eslint/no-require-imports
const settings = require('./lib/settings.cjs') as {
  updatesConfig(channel: Channel, options?: { enabled?: boolean }): UpdatesConfig;
};

/**
 * Updates stay off until certs/<channel>.crt exists. Passing { enabled: true }
 * or setting LIPSYNC_OTA=require fails the build without one. See docs/ota.md.
 */
export function updatesConfig(channel: Channel, options: { enabled?: boolean } = {}): UpdatesConfig {
  return settings.updatesConfig(channel, options);
}
