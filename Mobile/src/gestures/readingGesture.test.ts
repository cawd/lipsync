import { ReadingGesture, TouchTracker, type Point, type TouchEvent } from './readingGesture';

const start = { x: 160, y: 420 };
const half = { x: 144, y: 374 };
const top = { x: 112, y: 328 };
const began = (point: Point): TouchEvent => ({ type: 'began', point });
const moved = (point: Point, progress: number): TouchEvent => ({ type: 'moved', point, progress });
const hold: TouchEvent = { type: 'hold' };
const locked: TouchEvent = { type: 'locked' };
const ended: TouchEvent = { type: 'ended' };
const cancelled: TouchEvent = { type: 'cancelled' };

// The cases in Tools/ReadingTouchCheck.swift.
describe('ReadingGesture', () => {
  let touch: ReadingGesture;
  const begin = () => expect(touch.begin(start, 'idle')).toEqual([began(start)]);
  beforeEach(() => { touch = new ReadingGesture(); });

  it('ignores contact while disabled', () => {
    expect(touch.begin(start, 'disabled')).toEqual([]);
  });

  it('paints feedback for a stray tap, and a late timer cannot start sharing', () => {
    begin();
    expect(touch.advance(start, true)).toEqual([ended]);
    expect(touch.hold()).toEqual([]);
  });

  it('holds once, reports progress and ends on release', () => {
    begin();
    expect(touch.hold()).toEqual([hold]);
    expect(touch.hold()).toEqual([]);
    expect(touch.advance(half)).toEqual([moved(half, 0.5)]);
    expect(touch.advance(start)).toEqual([moved(start, 0)]);
    expect(touch.advance(half, true)).toEqual([ended]);
  });

  it('locks on an upward slide, consumes the lift and stops on the next tap', () => {
    begin();
    expect(touch.hold()).toEqual([hold]);
    expect(touch.advance(top)).toEqual([moved(top, 1), locked]);
    expect(touch.advance(start, true)).toEqual([]);
    expect(touch.begin(half, 'locked')).toEqual([{ type: 'stop' }]);
    expect(touch.advance(half, true)).toEqual([]);
  });

  it('locks when a quick flick clears the threshold on its last sample', () => {
    begin();
    expect(touch.advance(top, true)).toEqual([hold, moved(top, 1), locked]);
    expect(touch.hold()).toEqual([]);
    expect(touch.cancel()).toEqual([]);
  });

  it('shortens the slide for high starts', () => {
    const high = { x: 70, y: 65 };
    const edge = { x: 80, y: 20 };
    expect(touch.begin(high, 'idle')).toEqual([began(high)]);
    expect(touch.advance(edge)).toEqual([hold, moved(edge, 1), locked]);
  });

  it.each([{ x: 380, y: 301 }, { x: 160, y: 500 }])('gives no progress for sideways or downward travel to %o', (point) => {
    begin();
    expect(touch.advance(point)).toEqual([moved(point, 0)]);
    expect(touch.cancel()).toEqual([cancelled]);
    expect(touch.hold()).toEqual([]);
  });

  it('cancels on a second contact', () => {
    begin();
    expect(touch.hold()).toEqual([hold]);
    expect(touch.begin(top, 'holding')).toEqual([cancelled]);
    expect(touch.cancel()).toEqual([]);
    expect(touch.advance(top, true)).toEqual([]);
  });
});

describe('TouchTracker', () => {
  let events: TouchEvent[];
  let tracker: TouchTracker;
  beforeEach(() => {
    jest.useFakeTimers();
    events = [];
    tracker = new TouchTracker((e) => {
      events.push(e);
      if (e.type === 'began') tracker.setMode('holding');
    });
    tracker.setMode('idle');
  });
  afterEach(() => jest.useRealTimers());

  it('holds after 100 ms', () => {
    tracker.down(start);
    jest.advanceTimersByTime(99);
    expect(events).toEqual([began(start)]);
    jest.advanceTimersByTime(1);
    expect(events).toEqual([began(start), hold]);
  });

  it('drops the dwell timer on an early release', () => {
    tracker.down(start);
    tracker.up(start);
    jest.advanceTimersByTime(500);
    expect(events).toEqual([began(start), ended]);
  });

  it('ignores several fingers landing together and cancels when another joins', () => {
    tracker.down(start, 2);
    expect(events).toEqual([]);
    tracker.down(start);
    tracker.down(top, 2);
    jest.advanceTimersByTime(500);
    expect(events).toEqual([began(start), cancelled]);
  });

  it('cancels once when interrupted', () => {
    tracker.down(start);
    tracker.interrupt();
    tracker.interrupt();
    tracker.move(top);
    jest.advanceTimersByTime(500);
    expect(events).toEqual([began(start), cancelled]);
  });

  it('forgets the gesture silently when the mode changes underneath it', () => {
    tracker.down(start);
    tracker.setMode('disabled');
    jest.advanceTimersByTime(500);
    tracker.up(start);
    expect(events).toEqual([began(start)]);
  });
});
