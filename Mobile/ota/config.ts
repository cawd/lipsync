import type { ExpoConfig } from 'expo/config';

export type Channel = 'release' | 'lab';

export interface UpdatesConfig {
  runtimeVersion: string;
  updates: NonNullable<ExpoConfig['updates']>;
}

// Stub. The OTA workstream replaces this file and keeps the export.
// This runs in Node while Expo reads app.config.ts. Keep it self-contained,
// or require() plain .js/.json files.
export function updatesConfig(channel: Channel): UpdatesConfig {
  return { runtimeVersion: `${channel}-1`, updates: { enabled: false } };
}
