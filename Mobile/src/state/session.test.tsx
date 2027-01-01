import '../testing/nativeMocks';
import { act, renderHook } from '@testing-library/react-native';
import bindings, { mocked } from 'lipsync';
import { createMockBindings } from 'lipsync/mock';
import type { ReactNode } from 'react';
import { useMotion } from '../motion/useMotion';
import { createSession, defaultSource, SessionContext } from './session';

describe('defaultSource', () => {
  const info = bindings.core.info;
  afterEach(() => { mocked.core = true; Object.assign(info, { simulator: true, preview: null }); });

  it('previews a known fixture on a simulator and keeps the real swarm and updates', () => {
    mocked.core = false;
    Object.assign(info, { simulator: true, preview: 'locked' });
    const source = defaultSource();
    expect(source.bindings.core).not.toBe(bindings.core);
    expect(source.bindings.core.getSnapshot().reading.phase).toBe('active');
    expect(source.bindings.SwarmView).toBe(bindings.SwarmView);
    expect(source.bindings.updates).toBe(bindings.updates);
  });

  it.each([[false, 'locked'], [true, 'unknown'], [true, null]])('uses native bindings for simulator=%s preview=%s', (simulator, preview) => {
    mocked.core = false;
    Object.assign(info, { simulator, preview });
    expect(defaultSource().bindings).toBe(bindings);
  });
});

it('subscribes to motion while enabled', async () => {
  jest.useFakeTimers();
  const { engine, bindings: b } = createMockBindings({ fixture: 'locked' });
  const session = createSession({ bindings: b });
  const wrapper = ({ children }: { children: ReactNode }) => <SessionContext.Provider value={session}>{children}</SessionContext.Provider>;
  const hook = await renderHook(({ on }: { on: boolean }) => useMotion(on), { wrapper, initialProps: { on: true } });
  await act(async () => { jest.advanceTimersByTime(100); });
  expect(hook.result.current.value.tracked).toBe(true);
  await hook.rerender({ on: false });
  expect(hook.result.current.value.tracked).toBe(false);
  expect(engine.calls.map((c) => c.name)).toEqual(['subscribeMotion', 'unsubscribeMotion']);
  jest.useRealTimers();
});

it('shares face data only during a reading', async () => {
  jest.useFakeTimers();
  const idle = createMockBindings({ fixture: 'ready' }).bindings.data;
  const active = createMockBindings({ fixture: 'locked' }).bindings.data;
  const seen: unknown[] = [];
  idle.addListener('onMotion', (m) => seen.push(m));
  await idle.subscribeMotion({});
  jest.advanceTimersByTime(200);
  await idle.unsubscribeMotion();
  expect(seen).toEqual([]);
  expect(idle.getMesh()).toBeNull();
  expect(active.getMesh()).not.toBeNull();
  jest.useRealTimers();
});
