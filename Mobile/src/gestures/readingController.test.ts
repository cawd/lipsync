import { createMock, type MockEngine } from 'lipsync/mock/engine';
import { ReadingController } from './readingController';

const point = { x: 100, y: 400 };
const flush = async () => { for (let i = 0; i < 10; i++) await Promise.resolve(); };

let engine: MockEngine;
let controller: ReadingController;

function setup(fixture = 'ready') {
  engine = createMock({ fixture });
  controller = new ReadingController(engine.core, () => ({ point: { x: 1, y: 2 }, progress: 0.25 }));
  engine.core.addListener('onSnapshot', (s) => controller.sync(s));
}
const commands = () => engine.calls.filter((c) => c.name !== 'haptic').map((c) => [c.name, ...c.args].join(' '));
const haptics = () => engine.calls.filter((c) => c.name === 'haptic').map((c) => c.args[0]);
const mode = () => controller.getState().mode;
async function hold() {
  controller.handle({ type: 'began', point });
  controller.handle({ type: 'hold' });
  await flush();
  jest.advanceTimersByTime(200);
}

beforeEach(() => { jest.useFakeTimers(); setup(); });
afterEach(() => { controller.dispose(); engine.dispose(); jest.useRealTimers(); });

it('shows contact at once and asks for nothing until the hold', () => {
  expect(mode()).toBe('idle');
  controller.handle({ type: 'began', point });
  expect(controller.getState()).toEqual({ mode: 'holding', phase: { kind: 'holding', point, progress: 0 } });
  controller.handle({ type: 'ended' });
  expect(mode()).toBe('idle');
  expect(commands()).toEqual([]);
});

it('starts on hold and stops on release, with haptics', async () => {
  await hold();
  controller.handle({ type: 'moved', point, progress: 0.4 });
  expect(controller.getState().phase).toEqual({ kind: 'holding', point, progress: 0.4 });
  controller.handle({ type: 'ended' });
  expect(mode()).toBe('disabled');
  // Release is felt before native confirms it.
  expect(haptics()).toEqual(['soft', 'medium', 'light', 'light']);
  await flush();
  expect(commands()).toEqual(['startReading hold', 'stopReading false']);
  expect(haptics()).toEqual(['soft', 'medium', 'light', 'light']);
  jest.advanceTimersByTime(1000);
  expect(mode()).toBe('idle');
});

it('discards a cancelled hold', async () => {
  await hold();
  controller.handle({ type: 'cancelled' });
  await flush();
  expect(commands()).toEqual(['startReading hold', 'stopReading true']);
  expect(haptics()).toEqual(['soft', 'medium', 'soft']);
  expect(mode()).toBe('idle');
});

it('locks and stops on the next tap', async () => {
  await hold();
  controller.handle({ type: 'locked' });
  await flush();
  expect(mode()).toBe('locked');
  jest.advanceTimersByTime(100);
  expect(haptics()).toEqual(['soft', 'medium', 'rigid', 'medium']);
  controller.handle({ type: 'ended' });
  expect(mode()).toBe('locked');
  controller.handle({ type: 'stop' });
  await flush();
  expect(commands()).toEqual(['startReading hold', 'lockReading', 'stopReading false']);
  expect(haptics()).toEqual(['soft', 'medium', 'rigid', 'medium', 'medium']);
});

it('locks a flick before native confirms the start', async () => {
  controller.handle({ type: 'began', point });
  controller.handle({ type: 'hold' });
  controller.handle({ type: 'locked' });
  await flush();
  jest.advanceTimersByTime(200);
  expect(mode()).toBe('locked');
  expect(engine.core.getSnapshot().reading).toMatchObject({ phase: 'active', mode: 'handsFree' });
  // The latch stands in for the late start.
  expect(haptics()).toEqual(['soft', 'rigid', 'medium']);
});

it('returns to idle when native refuses to start', async () => {
  engine.refuse('startReading');
  await hold();
  expect(mode()).toBe('idle');
});

it('gives up when an accepted start never shows in native state', async () => {
  jest.spyOn(engine.core, 'startReading').mockResolvedValue(true);
  await hold();
  expect(mode()).toBe('holding');
  jest.advanceTimersByTime(2000);
  await flush();
  expect(commands()).toEqual(['stopReading true']);
  expect(mode()).toBe('idle');
});

it('toggles hands-free reading', async () => {
  controller.toggleHandsFree();
  expect(mode()).toBe('locked');
  await flush();
  jest.advanceTimersByTime(200);
  controller.toggleHandsFree();
  await flush();
  expect(commands()).toEqual(['startReading handsFree', 'stopReading false']);
  expect(haptics()).toEqual(['medium', 'medium']);
});

it('adopts a reading started on the Mac, even during an uncommitted touch', () => {
  controller.handle({ type: 'began', point });
  engine.beginFromMac();
  expect(mode()).toBe('locked');
  expect(haptics()).toEqual(['soft', 'medium']);
});

it('adopts a reading already running at launch', () => {
  setup('locked');
  expect(mode()).toBe('locked');
  expect(haptics()).toEqual([]);
  setup('holding');
  expect(controller.getState().phase).toEqual({ kind: 'holding', point: { x: 1, y: 2 }, progress: 0.25 });
});

it('clears when native ends the reading or disconnects', async () => {
  await hold();
  await engine.core.stopReading(true);
  expect(mode()).toBe('idle');
  expect(haptics()).toEqual(['soft', 'medium', 'soft']);
  await hold();
  await engine.core.disconnect();
  expect(mode()).toBe('disabled');
});

it('drops an uncommitted touch when the face is lost', () => {
  controller.handle({ type: 'began', point });
  engine.update((s) => { s.capture.tracked = false; });
  expect(mode()).toBe('disabled');
  controller.handle({ type: 'hold' });
  controller.toggleHandsFree();
  expect(commands()).toEqual([]);
});

it('discards a held reading on dispose', async () => {
  await hold();
  controller.dispose();
  expect(commands()).toEqual(['startReading hold', 'stopReading true']);
});
