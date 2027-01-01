import { gesture } from './config';

export interface Point { x: number; y: number }
export type TouchMode = 'idle' | 'holding' | 'locked' | 'disabled';
export type TouchEvent =
  | { type: 'began'; point: Point }
  | { type: 'hold' }
  | { type: 'moved'; point: Point; progress: number }
  | { type: 'locked' }
  | { type: 'ended' }
  | { type: 'stop' }
  | { type: 'cancelled' };

/**
 * One contact owns the whole gesture. Committing a lock consumes it,
 * so the lift cannot double as a stop, even before the interface updates.
 */
export class ReadingGesture {
  private origin: Point | null = null;
  private didHold = false;

  get active(): boolean { return this.origin !== null; }

  begin(point: Point, mode: TouchMode): TouchEvent[] {
    if (this.active) return this.cancel();
    if (mode === 'locked') return [{ type: 'stop' }];
    if (mode !== 'idle') return [];
    this.origin = point;
    this.didHold = false;
    return [{ type: 'began', point }];
  }

  hold(): TouchEvent[] {
    if (!this.active || this.didHold) return [];
    this.didHold = true;
    return [{ type: 'hold' }];
  }

  advance(point: Point, ended = false): TouchEvent[] {
    const origin = this.origin;
    if (!origin) return [];
    // A thumb naturally travels in an arc. Allow that drift, then
    // progressively discount sideways movement. Shorten high starts.
    const up = origin.y - point.y;
    const sideways = Math.abs(point.x - origin.x);
    const travel = up - Math.max(0, sideways - gesture.driftAllowance * up);
    const distance = Math.min(gesture.lockDistance, Math.max(gesture.minLockDistance, origin.y * gesture.highStartRatio));
    if (travel >= distance) {
      const start = this.hold();
      this.origin = null;
      return [...start, { type: 'moved', point, progress: 1 }, { type: 'locked' }];
    }
    if (ended) {
      this.origin = null;
      return [{ type: 'ended' }];
    }
    return [{ type: 'moved', point, progress: Math.max(0, travel / distance) }];
  }

  cancel(): TouchEvent[] {
    if (!this.active) return [];
    this.origin = null;
    return [{ type: 'cancelled' }];
  }
}

/** Adds the dwell timer, multi-touch and interruption rules to the gesture. */
export class TouchTracker {
  private gesture = new ReadingGesture();
  private dwell: ReturnType<typeof setTimeout> | null = null;
  private mode: TouchMode = 'disabled';

  constructor(private onEvent: (event: TouchEvent) => void) {}

  setMode(mode: TouchMode) {
    if (mode !== this.mode && mode !== 'holding') {
      this.gesture = new ReadingGesture();
      this.clear();
    }
    this.mode = mode;
  }

  down(point: Point, touches = 1) {
    if (touches !== 1) return this.interrupt();
    this.emit(this.gesture.begin(point, this.mode));
    if (!this.gesture.active) return;
    this.clear();
    this.dwell = setTimeout(() => {
      this.dwell = null;
      this.emit(this.gesture.hold());
    }, gesture.dwellMs);
  }

  move(point: Point) { this.emit(this.gesture.advance(point)); }

  /** A fast flick can cross the lock threshold on its last sample. */
  up(point: Point) { this.emit(this.gesture.advance(point, true)); }

  interrupt() { this.emit(this.gesture.cancel()); }

  private emit(events: TouchEvent[]) {
    if (!this.gesture.active) this.clear();
    events.forEach((event) => this.onEvent(event));
  }

  private clear() {
    if (this.dwell) clearTimeout(this.dwell);
    this.dwell = null;
  }
}
