import { createMock, type MockEngine } from 'lipsync/mock/engine';
import { snapshotStore } from '../state/store';
import { ReadingHaptics } from './haptics';
import { PressureSensor } from './pressure';
import { ReadingController } from './readingController';
import { TouchFeel, type FeelEvent } from './touchFeel';

const flush = async () => { for (let i = 0; i < 10; i++) await Promise.resolve(); };

describe('pressure', () => {
  it('prefers force and keeps using it through zero', () => {
    const s = new PressureSensor();
    s.begin(0);
    s.sample({ radius: 30, force: 0.25 }, 0);
    expect(s.source).toBe('force');
    expect(s.value).toBeCloseTo(0.5);
    s.sample({ radius: 30, force: 0 }, 50);
    expect(s.value).toBe(0);
  });

  it('reads growth of the contact within one touch', () => {
    const s = new PressureSensor();
    s.begin(0);
    s.sample({ radius: 12 }, 0);
    s.sample({ radius: 24 }, 80);
    const resting = s.value!;
    expect(s.source).toBe('radius');
    expect(resting).toBeLessThan(0.5);
    expect(s.sample({ radius: 48 }, 500)).toBe(true);
    expect(s.value).toBe(1);
    expect(s.sample({ radius: 48 }, 600)).toBe(false);
    s.sample({ radius: 24 }, 700);
    expect(s.value).toBeCloseTo(resting);
  });

  it('ignores missing and implausible samples', () => {
    const s = new PressureSensor();
    s.begin(0);
    for (const sample of [{}, { radius: 0, force: 0 }, { radius: NaN, force: NaN }, { radius: 500 }]) s.sample(sample, 10);
    expect(s.value).toBeNull();
    expect(s.source).toBe('none');
  });
});

describe('haptics', () => {
  let now = 0;
  let played: [string, number | undefined][];
  let h: ReadingHaptics;
  const slide = (p: number) => { now += 100; h.slide(p); };
  beforeEach(() => {
    jest.useFakeTimers();
    played = [];
    h = new ReadingHaptics({ haptic: (k, i) => { played.push([k, i]); } }, () => now);
  });
  afterEach(() => jest.useRealTimers());

  it('presses harder for a harder touch', () => {
    h.press(0); h.press(1);
    expect(played[1][1]!).toBeGreaterThan(played[0][1]!);
  });

  it('ticks with rising strength on the way up and ignores jitter', () => {
    h.press(null);
    played = [];
    [0.1, 0.35, 0.28, 0.32, 0.6, 0.85, 1].forEach(slide);
    expect(played.map((p) => p[1])).toEqual([0.35, 0.5, 0.45]);
    slide(0.5);
    expect(played.at(-1)).toEqual(['light', 0.3]);
  });

  it('drops ticks that come too close together', () => {
    h.press(null);
    h.slide(0.4);
    expect(played).toHaveLength(1);
  });

  it('cancels the settling tap when released at once', () => {
    h.lock();
    h.expectStop();
    h.release(true);
    jest.advanceTimersByTime(500);
    expect(played.map((p) => p[0])).toEqual(['rigid', 'medium']);
    expect(played[1][1]).toBe(0.6);
  });
});

describe('touch feel', () => {
  let engine: MockEngine;
  let reading: ReadingController;
  let feel: TouchFeel;
  let events: FeelEvent[];
  let native: number[];
  let stop: () => void;
  const point = { x: 100, y: 400 };

  function setup(capabilities: string[]) {
    engine = createMock({ fixture: 'ready', info: { capabilities } });
    native = [24, 0];
    const core = { ...engine.core, getTouch: jest.fn(() => native) };
    const snapshots = snapshotStore(core);
    reading = new ReadingController(core, () => ({ point, progress: 0 }), () => feel.strength());
    snapshots.subscribe(() => reading.sync(snapshots.get()));
    feel = new TouchFeel(core, reading, snapshots);
    events = [];
    stop = feel.subscribe((e) => events.push(e));
    return core;
  }
  const down = (force?: number) => { feel.landingAt(point, force); reading.handle({ type: 'began', point }); feel.landed(); };

  beforeEach(() => jest.useFakeTimers());
  afterEach(() => { stop(); reading.dispose(); engine.dispose(); jest.useRealTimers(); });

  it('reports the origin, engagement and pressure of a still finger', async () => {
    setup(['core.touch']);
    down();
    reading.handle({ type: 'hold' });
    await flush();
    jest.advanceTimersByTime(300);
    expect(events).toContainEqual({ type: 'engaged' });
    reading.handle({ type: 'moved', point: { x: 100, y: 390 }, progress: 0.1 });
    expect(events.at(-1)).toMatchObject({ type: 'phase', origin: point });
    native = [48, 0];
    jest.advanceTimersByTime(100);
    expect(events.at(-1)).toEqual({ type: 'pressure', value: 1 });
    expect(engine.calls.at(-1)).toEqual({ name: 'haptic', args: ['soft', 0.8] });
    reading.handle({ type: 'ended' });
    expect(feel.state.pressure).toBeNull();
  });

  it('never calls getTouch on builds without it', () => {
    const core = setup(['core.haptics']);
    down(0);
    expect(events.at(-1)).toEqual({ type: 'pressure', value: null });
    feel.moved(0.25);
    expect(events.at(-1)).toEqual({ type: 'pressure', value: 0.5 });
    expect(core.getTouch).not.toHaveBeenCalled();
  });

  it('survives a failing native read', () => {
    const core = setup(['core.touch']);
    core.getTouch.mockImplementation(() => { throw new Error('no'); });
    down();
    expect(reading.getState().mode).toBe('holding');
  });

  it('marks the tap that ends a locked reading', () => {
    setup([]);
    engine.beginFromMac();
    feel.landingAt(point);
    reading.handle({ type: 'stop' });
    feel.landed();
    expect(events.at(-1)).toEqual({ type: 'tap', point });
  });
});
