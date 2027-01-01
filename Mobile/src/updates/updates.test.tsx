import { Text } from 'react-native';
import { render, renderHook, waitFor } from '@testing-library/react-native';
import { updates } from 'lipsync';
import { installFatalHandler, UpdateBoundary, useMarkHealthy } from './index';

jest.mock('lipsync', () => ({
  updates: { getStatus: jest.fn(() => ({ enabled: true })), markHealthy: jest.fn(), reportFatal: jest.fn() },
}));

const dev = globalThis as unknown as { __DEV__: boolean };

function load(isDev = false) {
  dev.__DEV__ = isDev;
}

afterEach(() => { dev.__DEV__ = true; jest.clearAllMocks(); jest.restoreAllMocks(); });

test('reports health once', async () => {
  load();
  await renderHook(() => useMarkHealthy());
  await renderHook(() => useMarkHealthy());
  await waitFor(() => expect(updates.markHealthy).toHaveBeenCalledTimes(1));
});

test('children render normally', async () => {
  load();
  const view = await render(<UpdateBoundary><Text>hello</Text></UpdateBoundary>);
  expect(view.getByText('hello')).toBeTruthy();
});

test('only fatal global errors are intercepted', () => {
  load();
  const previous = jest.fn();
  let handler = previous as (e: unknown, fatal?: boolean) => void;
  const uninstall = installFatalHandler({ getGlobalHandler: () => handler, setGlobalHandler: (h) => { handler = h; } });
  handler(new Error('soft'), false);
  expect(previous).toHaveBeenCalledTimes(1);
  handler(new Error('hard'), true);
  expect(updates.reportFatal).toHaveBeenCalledTimes(1);
  expect(updates.reportFatal).toHaveBeenCalledWith('Error: hard');
  uninstall();
  expect(handler).toBe(previous);
});

test('a render error reaches the launch guard', async () => {
  jest.spyOn(console, 'error').mockImplementation(() => {});
  load();
  const Broken = () => { throw new Error('boom'); };
  await render(<UpdateBoundary><Broken /></UpdateBoundary>);
  expect(updates.reportFatal).toHaveBeenCalledWith('Error: boom');
});

test('development keeps the default handler', () => {
  load(true);
  const setGlobalHandler = jest.fn();
  installFatalHandler({ getGlobalHandler: () => jest.fn(), setGlobalHandler });
  expect(setGlobalHandler).not.toHaveBeenCalled();
});
