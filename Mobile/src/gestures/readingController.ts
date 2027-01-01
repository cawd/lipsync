import type { LipSyncModule, Snapshot } from 'lipsync/contract';
import { ReadingHaptics } from './haptics';
import type { Point, TouchEvent, TouchMode } from './readingGesture';

export type LightPhase =
  | { kind: 'idle' }
  | { kind: 'holding'; point: Point; progress: number }
  | { kind: 'locked' };

export interface ReadingState { phase: LightPhase; mode: TouchMode }

type Commands = Pick<LipSyncModule, 'startReading' | 'lockReading' | 'stopReading' | 'haptic' | 'getSnapshot'>;

/** How long to wait for native state after an accepted start before giving up. */
const confirmTimeoutMs = 1500;

const idle: LightPhase = { kind: 'idle' };
const locked: LightPhase = { kind: 'locked' };

const inProgress = (s: Snapshot) => s.reading.phase === 'starting' || s.reading.phase === 'active';

/**
 * Keeps the visible reading phase in step with native state. Contact shows
 * before a reading exists, and release clears it before native confirms.
 */
export class ReadingController {
  private phase: LightPhase = idle;
  private snapshot: Snapshot;
  private state: ReadingState;
  private listeners = new Set<() => void>();

  /** Identifies the current local reading so late replies are ignored. */
  private attempt = 0;
  private requested = false;
  private confirmed = false;
  private readingId: number | null = null;
  /** Set after a local stop until native leaves the stopped reading. */
  private released: { id: number | null } | null = null;
  private timer: ReturnType<typeof setTimeout> | null = null;
  private haptics: ReadingHaptics;

  constructor(
    private core: Commands,
    private fallbackTouch: () => { point: Point; progress: number },
    /** Measured strength of the touch that just landed, for feedback only. */
    private strength: () => number | null = () => null,
  ) {
    this.haptics = new ReadingHaptics(core);
    this.snapshot = core.getSnapshot();
    this.state = { phase: idle, mode: 'disabled' };
    this.reconcile(this.snapshot);
    this.publish();
  }

  getState = () => this.state;
  subscribe = (listener: () => void) => {
    this.listeners.add(listener);
    return () => { this.listeners.delete(listener); };
  };

  sync(next: Snapshot) {
    const was = this.snapshot.reading.phase === 'active';
    const is = next.reading.phase === 'active';
    if (was !== is) {
      if (is) this.haptics.started();
      else this.haptics.stopped();
    }
    this.snapshot = next;
    this.reconcile(next);
    this.publish();
  }

  handle = (event: TouchEvent) => {
    const mode = this.mode();
    switch (event.type) {
      case 'began':
        if (mode === 'idle') {
          this.phase = { kind: 'holding', point: event.point, progress: 0 };
          this.haptics.press(this.strength());
        }
        break;
      case 'hold':
        if (mode === 'holding') this.request('hold');
        break;
      case 'moved':
        if (mode === 'holding') {
          this.phase = { kind: 'holding', point: event.point, progress: event.progress };
          this.haptics.slide(event.progress);
        }
        break;
      case 'locked':
        if (mode === 'holding') {
          this.phase = locked;
          this.core.lockReading().catch(() => false);
          this.haptics.lock();
        }
        break;
      case 'stop':
      case 'ended':
      case 'cancelled':
        if (mode === (event.type === 'stop' ? 'locked' : 'holding')) {
          const felt = this.requested && event.type !== 'cancelled';
          if (felt) this.haptics.expectStop();
          this.release(event.type === 'cancelled');
          if (felt) this.haptics.release(event.type === 'stop');
        }
        break;
    }
    this.publish();
  };

  toggleHandsFree = () => {
    const mode = this.mode();
    if (mode === 'idle') {
      this.phase = locked;
      this.haptics.reset();
      this.request('handsFree');
      this.publish();
    } else if (mode === 'locked') {
      this.handle({ type: 'stop' });
    }
  };

  /** The held finger pressed harder. Feedback only. */
  pressedFirmly() {
    if (this.phase.kind === 'holding' && this.confirmed) this.haptics.firm();
  }

  dispose() {
    this.haptics.reset();
    if (this.phase.kind === 'holding') this.release(true);
    this.clearTimer();
    this.publish();
  }

  private mode(): TouchMode {
    if (this.phase.kind !== 'idle') return this.phase.kind;
    return this.snapshot.reading.canStart && !this.released ? 'idle' : 'disabled';
  }

  private request(mode: 'hold' | 'handsFree') {
    const attempt = ++this.attempt;
    this.requested = true;
    this.confirmed = false;
    this.readingId = null;
    this.core.startReading(mode).catch(() => false).then((accepted) => {
      if (attempt !== this.attempt || this.confirmed) return;
      if (!accepted) {
        this.reset();
        this.publish();
        return;
      }
      this.sync(this.core.getSnapshot());
      if (this.confirmed) return;
      this.timer = setTimeout(() => {
        this.timer = null;
        if (attempt === this.attempt && !this.confirmed) {
          this.release(true);
          this.publish();
        }
      }, confirmTimeoutMs);
    });
  }

  private release(discard: boolean) {
    const requested = this.requested;
    const id = this.readingId;
    this.reset();
    if (!requested) return;
    const held = { id };
    this.released = held;
    this.core.stopReading(discard).catch(() => false).then(() => {
      if (this.released !== held) return;
      const now = this.core.getSnapshot();
      if (!inProgress(now)) {
        this.released = null;
        this.sync(now);
      }
    });
  }

  private reset() {
    this.attempt++;
    this.phase = idle;
    this.requested = false;
    this.confirmed = false;
    this.readingId = null;
    this.clearTimer();
  }

  private clearTimer() {
    if (this.timer) clearTimeout(this.timer);
    this.timer = null;
  }

  private reconcile(s: Snapshot) {
    const { reading } = s;
    const active = inProgress(s);

    if (!s.link.connected) {
      this.released = null;
      this.reset();
      return;
    }
    if (this.released) {
      const replaced = active && this.released.id !== null && reading.id !== null && reading.id !== this.released.id;
      if (active && !replaced) return;
      this.released = null;
    }

    if (this.phase.kind === 'holding' && !this.requested) {
      // Nothing was asked of native yet.
      if (!reading.canStart) this.reset();
      if (!active) return;
    }

    if (this.requested) {
      if (active) {
        const replaced = this.readingId !== null && reading.id !== null && reading.id !== this.readingId;
        if (!replaced) {
          this.confirmed = true;
          this.readingId = reading.id ?? this.readingId;
          this.clearTimer();
          if (this.phase.kind === 'holding' && reading.mode === 'handsFree') this.phase = locked;
          return;
        }
        this.reset();
      } else if (this.confirmed || reading.phase === 'finishing' || reading.phase === 'unavailable') {
        this.reset();
        return;
      } else {
        return;
      }
    }

    if (active && this.phase.kind === 'idle') {
      // Started on the Mac, or already running when this interface loaded.
      this.attempt++;
      this.requested = true;
      this.confirmed = true;
      this.readingId = reading.id;
      this.haptics.reset();
      this.phase = reading.mode === 'hold' ? { kind: 'holding', ...this.fallbackTouch() } : locked;
    }
  }

  private publish() {
    const mode = this.mode();
    if (this.state.phase === this.phase && this.state.mode === mode) return;
    this.state = { phase: this.phase, mode };
    this.listeners.forEach((l) => l());
  }
}
