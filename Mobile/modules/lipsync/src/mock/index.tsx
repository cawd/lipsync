import { Alert } from 'react-native';
import type { LipSyncBindings } from '../contract';
import { createMock, type MockEngine, type MockOptions } from './engine';
import { makeViews } from './views';

export { createMock, type MockEngine, type MockOptions } from './engine';
export { findFixture, fixtures, type Fixture } from './fixtures';

function confirmForget(): Promise<boolean> {
  return new Promise((resolve) => {
    Alert.alert('Forget this Mac?', 'You’ll need to pair again.', [
      { text: 'Cancel', style: 'cancel', onPress: () => resolve(false) },
      { text: 'Forget Mac', style: 'destructive', onPress: () => resolve(true) },
    ]);
  });
}

export function createMockBindings(options: MockOptions = {}): { engine: MockEngine; bindings: LipSyncBindings } {
  const engine = createMock({ confirmForget, ...options });
  return { engine, bindings: { core: engine.core, data: engine.data, updates: engine.updates, ...makeViews(engine) } };
}

const testing = process.env.NODE_ENV === 'test';

/** Used when the native modules are absent. EXPO_PUBLIC_LIPSYNC_PREVIEW picks a fixture in development. */
export const { engine: mockEngine, bindings: mock } = createMockBindings(
  testing ? { autoplay: false, confirmForget: undefined } : { fixture: __DEV__ ? process.env.EXPO_PUBLIC_LIPSYNC_PREVIEW : null },
);
