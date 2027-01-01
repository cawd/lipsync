import { requireNativeView, requireOptionalNativeModule } from 'expo';
import { createElement, useMemo, type ComponentType } from 'react';
import type {
  ConsentViewProps, FaceMeshPreviewProps, LipSyncBindings, LipSyncDataModule,
  LipSyncModule, LipSyncUpdatesModule, SwarmViewProps,
} from './contract';
import { mock } from './mock';

export * from './contract';

function load<T>(name: string): T | null {
  if (process.env.EXPO_PUBLIC_LIPSYNC_MOCK === '1') return null;
  try {
    const native = requireOptionalNativeModule<T & { isStub?: boolean }>(name);
    return native && !native.isStub ? native : null;
  } catch {
    return null;
  }
}

type AnyProps = Record<string, unknown>;

/** Native view events arrive as { nativeEvent }; the contract passes the payload itself. */
function view<P>(module: string, name: string, fallback: ComponentType<P>, real: boolean, events: string[] = []): ComponentType<P> {
  if (!real) return fallback;
  const Native = requireNativeView(module, name) as unknown as ComponentType<AnyProps>;
  if (!events.length) return Native as unknown as ComponentType<P>;
  function Wrapped(props: AnyProps) {
    const handlers = events.map((e) => props[e] as ((payload: unknown) => void) | undefined);
    const wrapped = useMemo(
      () => Object.fromEntries(events.map((e, i) => [e, (event: { nativeEvent: unknown }) => handlers[i]?.(event.nativeEvent)])),
      // eslint-disable-next-line react-hooks/exhaustive-deps
      handlers,
    );
    return createElement(Native, { ...props, ...wrapped });
  }
  return Wrapped as unknown as ComponentType<P>;
}

const nativeCore = load<LipSyncModule>('LipSync');
const nativeData = load<LipSyncDataModule>('LipSyncData');
const nativeUpdates = load<LipSyncUpdatesModule>('LipSyncUpdates');

/** True for each part that is backed by the mock. */
export const mocked = { core: !nativeCore, data: !nativeData, updates: !nativeUpdates };

export const core: LipSyncModule = nativeCore ?? mock.core;
export const data: LipSyncDataModule = nativeData ?? mock.data;
export const updates: LipSyncUpdatesModule = nativeUpdates ?? mock.updates;
export const ConsentView = view<ConsentViewProps>('LipSync', 'ConsentView', mock.ConsentView, !!nativeCore, ['onHeight', 'onApproved']);
export const SwarmView = view<SwarmViewProps>('LipSyncData', 'SwarmView', mock.SwarmView, !!nativeData);
export const FaceMeshPreview = view<FaceMeshPreviewProps>('LipSyncData', 'FaceMeshPreview', mock.FaceMeshPreview, !!nativeData);

const bindings: LipSyncBindings = { core, data, updates, ConsentView, SwarmView, FaceMeshPreview };
export default bindings;
