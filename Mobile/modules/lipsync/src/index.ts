import { requireNativeView, requireOptionalNativeModule } from 'expo';
import type { ComponentType } from 'react';
import type {
  FaceMeshPreviewProps, LipSyncBindings, LipSyncDataModule,
  LipSyncModule, LipSyncUpdatesModule, SwarmViewProps,
} from './contract';
import { mock } from './mock';

export * from './contract';

function load<T>(name: string): T | null {
  if (process.env.EXPO_PUBLIC_LIPSYNC_MOCK === '1') return null;
  return requireOptionalNativeModule<T>(name) ?? null;
}

function view<P>(module: string, name: string, fallback: ComponentType<P>, real: boolean): ComponentType<P> {
  return real ? (requireNativeView(module, name) as unknown as ComponentType<P>) : fallback;
}

const nativeCore = load<LipSyncModule>('LipSync');
const nativeData = load<LipSyncDataModule>('LipSyncData');
const nativeUpdates = load<LipSyncUpdatesModule>('LipSyncUpdates');

/** True for each part that is backed by the mock. */
export const mocked = { core: !nativeCore, data: !nativeData, updates: !nativeUpdates };

export const core: LipSyncModule = nativeCore ?? mock.core;
export const data: LipSyncDataModule = nativeData ?? mock.data;
export const updates: LipSyncUpdatesModule = nativeUpdates ?? mock.updates;
export const SwarmView = view<SwarmViewProps>('LipSyncData', 'SwarmView', mock.SwarmView, !!nativeData);
export const FaceMeshPreview = view<FaceMeshPreviewProps>('LipSyncData', 'FaceMeshPreview', mock.FaceMeshPreview, !!nativeData);

const bindings: LipSyncBindings = { core, data, updates, SwarmView, FaceMeshPreview };
export default bindings;
