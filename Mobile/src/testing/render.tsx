import { animations } from './nativeMocks';
import { act, fireEvent, render, screen } from '@testing-library/react-native';
import { createMockBindings, type MockEngine } from 'lipsync/mock';
import type { LipSyncBindings } from 'lipsync/contract';
import { StyleSheet } from 'react-native';
import type { Metrics } from 'react-native-safe-area-context';
import App from '../App';
import type { Environment } from '../state/environment';

export const portrait: Metrics = { frame: { x: 0, y: 0, width: 402, height: 874 }, insets: { top: 62, bottom: 34, left: 0, right: 0 } };
export const landscape: Metrics = { frame: { x: 0, y: 0, width: 874, height: 402 }, insets: { top: 0, bottom: 20, left: 62, right: 62 } };

const engines: MockEngine[] = [];
export function disposeEngines() { engines.splice(0).forEach((e) => e.dispose()); }

export async function show(fixture: string, o: { metrics?: Metrics; env?: Partial<Environment>; bindings?: Partial<LipSyncBindings> } = {}) {
  const { engine, bindings } = createMockBindings({ fixture, info: { appName: 'LipSync' }, confirmForget: undefined });
  engines.push(engine);
  animations.length = 0;
  const view = await render(
    <App
      source={{ bindings: { ...bindings, ...o.bindings }, fixture: engine.fixture }}
      metrics={o.metrics ?? portrait}
      environment={{ typeSize: 3, largeType: false, reduceMotion: false, voiceOver: false, scheme: 'dark', ...o.env }}
    />,
  );
  const commands = () => engine.calls.filter((c) => c.name !== 'haptic').map((c) => [c.name, ...c.args].join(' '));
  return { engine, view, commands };
}

export const byId = (id: string) => screen.getByTestId(id, { includeHiddenElements: true });
export const maybeId = (id: string) => screen.queryByTestId(id, { includeHiddenElements: true });
export const styleOf = (id: string) => StyleSheet.flatten(byId(id).props.style) ?? {};

export const wait = (ms: number) => act(async () => { jest.advanceTimersByTime(ms); await Promise.resolve(); await Promise.resolve(); });
export const change = (f: () => unknown) => act(async () => { await f(); });

export function touch(type: 'Start' | 'Move' | 'End' | 'Cancel', x: number, y: number, count = 1) {
  const t = { locationX: x, locationY: y, target: 1, identifier: 0 };
  return fireEvent(byId('touch-surface'), `touch${type}`, {
    nativeEvent: { ...t, touches: Array(count).fill(t), changedTouches: [t] },
  });
}
