import { animations } from '../testing/nativeMocks';
import { byId, change, disposeEngines, landscape, maybeId, show, styleOf, touch, wait } from '../testing/render';
import { fireEvent, render, screen, within } from '@testing-library/react-native';
import { fixtures } from 'lipsync/mock';
import type { SwarmViewProps } from 'lipsync/contract';
import { useEffect } from 'react';
import { Alert, AppState, StyleSheet, View } from 'react-native';
import App from '../App';
import { HOLDING, IDLE, LOCKED } from '../motion/physics';
import { header } from '../state/model';
import { useMarkHealthy } from '../updates';

jest.mock('../updates', () => ({ useMarkHealthy: jest.fn(), UpdateBoundary: ({ children }: any) => children }));

beforeEach(() => { jest.useFakeTimers(); jest.mocked(useMarkHealthy).mockClear(); });
afterEach(() => { disposeEngines(); jest.useRealTimers(); jest.restoreAllMocks(); });

const large = { typeSize: 9, largeType: true };
const press = (name: string) => fireEvent.press(screen.getByRole('button', { name }));

describe('every fixture', () => {
  it.each(Object.keys(fixtures))('%s renders in each layout and reports health', async (name) => {
    jest.spyOn(Alert, 'alert').mockImplementation(() => {});
    for (const o of [{}, { metrics: landscape }, { env: { ...large, voiceOver: true, reduceMotion: true } }]) {
      jest.mocked(useMarkHealthy).mockClear();
      const { view, engine } = await show(name, o);
      const hidden = header(engine.core.getSnapshot(), 'disabled').kind === 'none';
      expect(!!maybeId('status')).toBe(!hidden);
      expect(useMarkHealthy).toHaveBeenCalled();
      await view.unmount();
    }
  });

  it('starts from the default source', async () => {
    await render(<App />);
    expect(byId('safe-area')).toBeTruthy();
  });
});

describe('layouts', () => {
  it('stacks portrait content inside the safe area', async () => {
    await show('ready');
    expect(styleOf('safe-area')).toMatchObject({ top: 62, bottom: 34, left: 0, right: 0 });
    expect(byId('layout-portrait')).toBeTruthy();
    expect(styleOf('caption').top).toBeCloseTo(778 * 0.34 + 402 * 0.19);
    expect(screen.queryByText('No audio or video stored')).toBeNull();
  });

  it('sizes the swarm 2:1', async () => {
    const { engine } = await show('ready');
    await fireEvent.layout(byId('artwork').parent!, { width: 402, height: 560 });
    // The stand-in for Reanimated only reads shared values while rendering.
    await change(() => engine.update(() => {}));
    const s = styleOf('artwork');
    expect(s.width).toBeCloseTo(2 * (s.height as number));
    expect(s.height).toBeCloseTo(402 * 0.38);
  });

  it('puts landscape content side by side', async () => {
    await show('failed', { metrics: landscape });
    expect(byId('layout-landscape')).toBeTruthy();
    expect(screen.getByText('Timed out')).toBeTruthy();
    expect(screen.getByText('No audio or video stored')).toBeTruthy();
  });

  it('scrolls and uses the full type size before connecting', async () => {
    await show('failed', { env: large });
    expect(byId('layout-scroll')).toBeTruthy();
    expect(StyleSheet.flatten(screen.getByText('Timed out').props.style).fontSize).toBe(36);
  });

  it('caps type at accessibility 2 while connected', async () => {
    await show('ready', { env: large });
    expect(byId('layout-portrait')).toBeTruthy();
    expect(StyleSheet.flatten(screen.getByText('Hold anywhere to read').props.style).fontSize).toBe(30);
  });

  it('keeps the swarm mounted through pairing, tracking, captions and rotation', async () => {
    const mounted = jest.fn();
    const SwarmView = (p: SwarmViewProps) => {
      useEffect(() => { mounted(); }, []);
      return <View testID={`swarm-${p.expanded}-${p.live}`} />;
    };
    const { engine } = await show('discovering', { bindings: { SwarmView } });
    expect(byId('swarm-false-false')).toBeTruthy();
    for (const name of ['compare', 'approved', 'waiting', 'ready']) await change(() => engine.load(name));
    expect(byId('swarm-true-false')).toBeTruthy();
    await change(() => engine.beginFromMac());
    await change(() => engine.setCaption('hello there'));
    expect(byId('swarm-true-true')).toBeTruthy();
    await change(() => engine.update((s) => { s.capture.tracked = false; }));
    await fireEvent.layout(byId('safe-area'), { width: 750, height: 382 });
    expect(byId('layout-landscape')).toBeTruthy();
    expect(mounted).toHaveBeenCalledTimes(1);
  });
});

describe('controls', () => {
  it.each([
    ['idle', 'Find Mac', 'discover'],
    ['discovering', 'Cancel', 'disconnect'],
    ['approved', 'Cancel', 'disconnect'],
    ['failed', 'Try Again', 'retry'],
    ['failed', 'Add Mac', 'discover'],
    ['waiting', 'Cancel', 'disconnect'],
    ['preparing', 'Cancel', 'disconnect'],
    ['paused', 'Add Mac', 'discover'],
    ['paused', 'Connect to MacBook Pro', 'connectMac mac-1'],
    ['earlier-paused', 'Connect to Mac', 'resume'],
    ['denied', 'Settings', 'openSettings'],
    ['denied', 'Not Now', 'disconnect'],
    ['update', 'App Store', 'openAppStore'],
  ])('%s: %s', async (fixture, label, command) => {
    const { commands } = await show(fixture);
    await press(label);
    expect(commands()).toEqual([command]);
  });

  it('keeps showing the code after approval', async () => {
    const { engine } = await show('compare');
    expect(screen.queryByText('Allow Lip Reading')).toBeNull();
    await change(() => engine.approve('prompt-1'));
    expect(screen.queryByText(/Click Pair/)).toBeNull();
    expect(screen.getByText('482 915')).toBeTruthy();
  });

  it('disconnects from the header menu', async () => {
    const { commands } = await show('ready');
    expect(byId('native-menu-trigger').props.accessibilityHint).toBe('Shows Mac options');
    await fireEvent.press(screen.getByRole('menuitem', { name: 'Disconnect' }));
    expect(commands()).toEqual(['disconnect']);
    expect(screen.getByRole('button', { name: 'Connect to MacBook Pro' })).toBeTruthy();
  });

  it('forgets the connected Mac from the header menu', async () => {
    const { commands } = await show('ready');
    await fireEvent.press(screen.getByRole('menuitem', { name: 'Forget Mac' }));
    expect(commands()).toEqual(['forgetSavedMac mac-1']);
    expect(screen.getByRole('button', { name: 'Find Mac' })).toBeTruthy();
  });

  it('switches Macs from the header menu', async () => {
    const { commands, engine } = await show('several-ready');
    await fireEvent.press(screen.getByRole('menuitem', { name: 'iMac' }));
    expect(commands()).toEqual(['connectMac mac-3']);
    expect(engine.state().macs?.[0].name).toBe('iMac');
  });

  it('forgets one saved Mac and keeps the rest', async () => {
    const { commands } = await show('several-paused');
    await fireEvent.press(byId('forget-mac-2'));
    expect(commands()).toEqual(['forgetSavedMac mac-2']);
    expect(screen.queryByText('Mac Studio')).toBeNull();
    expect(screen.getByText('iMac')).toBeTruthy();
  });

  it('scrolls a long list in place and keeps Add Mac in reach', async () => {
    const { commands } = await show('many-paused');
    const list = within(byId('macs-scroll'));
    expect(list.getAllByRole('button')).toHaveLength(12);
    expect(list.queryByRole('button', { name: 'Add Mac' })).toBeNull();
    expect(styleOf('macs-scroll').height).toBe(262);
    await press('Connect to Editing Mac');
    expect(commands()).toEqual(['connectMac mac-12']);
  });

  it('shows a short list whole, and a long one whole when the screen itself scrolls', async () => {
    const { view } = await show('several-paused');
    expect(maybeId('macs-scroll')).toBeNull();
    await view.unmount();
    await show('many-paused', { env: large });
    expect(byId('layout-scroll')).toBeTruthy();
    expect(maybeId('macs-scroll')).toBeNull();
  });

  it.each([
    ['portrait', {}, ['macs-scroll']],
    ['landscape', { metrics: landscape }, ['macs-scroll', 'wide-controls']],
    ['large text', { env: large }, ['layout-scroll']],
  ])('holds scrolling still during a swipe in %s', async (_, o, ids) => {
    await show('many-paused', o);
    const touchAt = (x: number, t: number, active: boolean) => ({
      nativeEvent: { touches: [], changedTouches: [] },
      touchHistory: {
        numberActiveTouches: active ? 1 : 0, indexOfSingleActiveTouch: 0, mostRecentTimeStamp: t,
        touchBank: [{
          touchActive: active, startPageX: 300, startPageY: 100, startTimeStamp: 0,
          currentPageX: x, currentPageY: 100, currentTimeStamp: t,
          previousPageX: 300, previousPageY: 100, previousTimeStamp: 0,
        }],
      },
    });
    const row = byId('mac-mac-1').props;
    const scrolling = () => ids.map((id) => byId(id).props.scrollEnabled);
    let t = 0;
    for (const end of ['onResponderRelease', 'onResponderTerminate']) {
      t += 100;
      await change(() => {
        row.onStartShouldSetResponderCapture(touchAt(300, t, true));
        row.onResponderGrant(touchAt(280, t + 10, true));
      });
      expect(scrolling()).toEqual(ids.map(() => false));
      await change(() => row[end](touchAt(280, t + 20, false)));
      expect(scrolling()).toEqual(ids.map(() => true));
    }
  });

  it('forgets a saved Mac through its accessibility action', async () => {
    const { commands } = await show('several-paused');
    const row = screen.getByRole('button', { name: 'Connect to iMac' });
    expect(row.props.accessibilityActions).toEqual([{ name: 'forget', label: 'Forget Mac' }]);
    await fireEvent(row, 'accessibilityAction', { nativeEvent: { actionName: 'forget' } });
    expect(commands()).toEqual(['forgetSavedMac mac-3']);
  });

  it('fixes the header title at the width measured outside the menu', async () => {
    await show('waiting');
    const title = () => within(byId('status')).getByText('Connecting', { includeHiddenElements: true });
    const measure = (...widths: number[]) => fireEvent(byId('status-measure'), 'textLayout', {
      nativeEvent: { lines: widths.map((width) => ({ width })) },
    });
    await measure(100.2);
    expect(StyleSheet.flatten(title().props.style).width).toBe(103);
    expect(title().props.numberOfLines).toBe(1);
    await measure(180, 90);
    expect(StyleSheet.flatten(title().props.style).width).toBe(182);
    expect(title().props.numberOfLines).toBeUndefined();
  });

  it('shows a storage problem once and dismisses it', async () => {
    const alert = jest.spyOn(Alert, 'alert').mockImplementation(() => {});
    const { engine, commands } = await show('save-failed');
    await change(() => engine.update((s) => { s.capture.tracked = false; }));
    expect(alert).toHaveBeenCalledTimes(1);
    expect(alert.mock.calls[0].slice(0, 2)).toEqual(['Pairing', 'Couldn’t save this Mac']);
    await change(() => alert.mock.calls[0][2]![0].onPress!());
    expect(commands()).toEqual(['dismissStorageIssue']);
  });
});

describe('reading', () => {
  it('holds, slides to lock and taps to stop', async () => {
    const { commands } = await show('ready');
    await touch('Start', 200, 400);
    expect(screen.getByText('Slide up to lock')).toBeTruthy();
    expect(maybeId('native-menu')).toBeNull();
    await wait(100);
    await wait(150);
    await touch('Move', 200, 300);
    await touch('End', 200, 300);
    expect(screen.getByText('Tap anywhere to stop')).toBeTruthy();
    await touch('Start', 200, 400);
    await touch('End', 200, 400);
    expect(commands()).toEqual(['startReading hold', 'lockReading', 'stopReading false']);
    expect(screen.getByText('Transcribing…')).toBeTruthy();
  });

  it('ignores a stray tap', async () => {
    const { commands } = await show('ready');
    await touch('Start', 200, 400);
    await wait(50);
    await touch('End', 200, 400);
    await wait(200);
    expect(commands()).toEqual([]);
  });

  const interruptions: [string, (engine: Awaited<ReturnType<typeof show>>['engine']) => Promise<unknown>][] = [
    ['a second finger', () => touch('Start', 50, 50, 2)],
    ['a cancelled touch', () => touch('Cancel', 200, 400)],
    ['a resize', () => fireEvent.layout(byId('touch-surface'), { width: 750, height: 382 })],
    ['going inactive', (engine) => change(() => engine.update((s) => { s.app = 'inactive'; }))],
  ];
  it.each(interruptions)('discards the hold on %s', async (_, interrupt) => {
    const { engine, commands } = await show('ready');
    await fireEvent.layout(byId('touch-surface'), { width: 402, height: 778 });
    await touch('Start', 200, 400);
    await wait(100);
    await interrupt(engine);
    expect(commands()).toEqual(['startReading hold', 'stopReading true']);
  });

  it('discards the hold when the app state changes', async () => {
    const listen = jest.spyOn(AppState, 'addEventListener');
    const { commands } = await show('ready');
    await touch('Start', 200, 400);
    await wait(100);
    await change(() => listen.mock.calls.forEach(([, f]) => (f as (s: string) => void)('background')));
    expect(commands()).toEqual(['startReading hold', 'stopReading true']);
  });

  it('discards the hold on unmount', async () => {
    const { view, commands } = await show('ready');
    await touch('Start', 200, 400);
    await wait(100);
    await view.unmount();
    expect(commands()).toEqual(['startReading hold', 'stopReading true']);
  });

  it('raises the hint once when the thumb lands on it', async () => {
    const { engine } = await show('ready', { env: { reduceMotion: true } });
    const lift = async () => {
      await change(() => engine.update(() => {}));
      return StyleSheet.flatten(byId('guide').parent!.props.style).marginBottom;
    };
    expect(await lift()).toBe(0);
    await touch('Start', 200, 700);
    expect(await lift()).toBe(108);
    await touch('Move', 200, 640);
    expect(await lift()).toBe(108);
    await touch('End', 200, 640);
    expect(await lift()).toBe(0);
    await touch('Start', 200, 300);
    expect(await lift()).toBe(0);
  });

  it('shows the caption and hides it from accessibility when empty', async () => {
    const { engine } = await show('ready');
    expect(screen.queryByTestId('caption')).toBeNull();
    await change(() => engine.setCaption('meet me at noon'));
    expect(screen.getByLabelText('meet me at noon')).toBeTruthy();
    await change(() => engine.setCaption('word '.repeat(1000)));
    expect(byId('caption').props.accessibilityLabel.length).toBeLessThanOrEqual(1601);
  });
});

describe('accessibility', () => {
  it('turns the guide into a button for VoiceOver', async () => {
    const { commands } = await show('notice', { env: { voiceOver: true } });
    expect(byId('guide').parent!.props.pointerEvents).toBe('box-none');
    expect(screen.getByRole('button', { name: 'Start hands-free reading' }).props.accessibilityHint).toBe('Dictation is paused on your Mac.');
    await press('Start hands-free reading');
    await wait(150);
    await fireEvent(screen.getByRole('button', { name: 'Stop reading' }), 'accessibilityTap');
    expect(commands()).toEqual(['startReading handsFree', 'stopReading false']);
    expect(screen.getByLabelText('Transcribing…').props.accessibilityRole).toBe('text');
  });

  it('lets touches pass through the guide otherwise', async () => {
    await show('ready');
    expect(byId('guide').parent!.props.pointerEvents).toBe('none');
    expect(screen.queryByTestId('touch-surface')).toBeNull();
    expect(screen.queryByTestId('artwork')).toBeNull();
    expect(screen.queryByTestId('reading-light')).toBeNull();
  });

  it('animates the light normally', async () => {
    const { engine } = await show('ready');
    await fireEvent.layout(byId('reading-light'), { width: 402, height: 874 });
    const light = () => (globalThis as any).lipsyncLight;
    expect(light().body.mode).toBe(IDLE);
    await change(() => engine.beginFromMac());
    expect(light().body.mode).toBe(LOCKED);
    expect(light().running).toBe(true);
    expect(animations).toContainEqual({ kind: 'spring', to: 1 });
  });

  it('starts the light under the finger', async () => {
    await show('ready');
    await fireEvent.layout(byId('reading-light'), { width: 402, height: 874 });
    await touch('Start', 120, 400);
    const { body } = (globalThis as any).lipsyncLight;
    expect(body.mode).toBe(HOLDING);
    expect([body.coreX.x, body.coreY.x]).toEqual([120, 462]);
    await touch('Move', 130, 380);
    expect([body.tx, body.ty]).toEqual([130, 442]);
    await touch('End', 130, 380);
    expect(body.mode).toBe(IDLE);
  });

  it('only cross-fades under Reduce Motion', async () => {
    const { engine } = await show('ready', { env: { reduceMotion: true } });
    await fireEvent.layout(byId('reading-light'), { width: 402, height: 874 });
    await change(() => engine.beginFromMac());
    await change(() => engine.setCaption('hello'));
    expect(animations).toEqual([{ kind: 'timing', to: 0 }, { kind: 'timing', to: 1 }]);
    expect((globalThis as any).lipsyncLight ?? null).toBeNull();
  });

  it('mirrors the swarm on screen and leaves native motion in charge', async () => {
    const SwarmView = jest.fn((_: SwarmViewProps) => null);
    await show('ready', { bindings: { SwarmView } });
    expect(styleOf('artwork').transform).toEqual([{ scaleX: -1 }]);
    expect(SwarmView.mock.calls[0][0].drive).toBeUndefined();
  });

  it('passes Reduce Motion to the swarm', async () => {
    const SwarmView = jest.fn((_: SwarmViewProps) => null);
    await show('ready', { env: { reduceMotion: true }, bindings: { SwarmView } });
    expect(SwarmView.mock.calls[0][0]).toMatchObject({ reduceMotion: true, expanded: true, live: false });
  });
});
