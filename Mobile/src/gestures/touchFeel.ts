import type { LipSyncModule, Snapshot } from 'lipsync/contract';
import { theme } from '../theme';
import { PressureSensor, type ContactSample } from './pressure';
import type { LightPhase, ReadingController } from './readingController';
import type { Point } from './readingGesture';

export type FeelEvent =
  | { type: 'phase'; phase: LightPhase; origin: Point }
  | { type: 'pressure'; value: number | null }
  | { type: 'engaged' }
  | { type: 'tap'; point: Point };

type Source = Pick<LipSyncModule, 'info' | 'getTouch'>;

/**
 * Collects what the light needs to know about a touch. It watches the
 * gesture from the side and is always fed after the gesture itself.
 */
export class TouchFeel {
  private sensor = new PressureSensor();
  private listeners = new Set<(event: FeelEvent) => void>();
  private phase: LightPhase;
  private origin: Point = { x: 0, y: 0 };
  private landing: Point | null = null;
  private force: number | undefined;
  private active: boolean;
  private timer: ReturnType<typeof setInterval> | null = null;
  private stops: (() => void)[] = [];
  private read: (() => number[]) | null;

  constructor(
    core: Source,
    private reading: ReadingController,
    private snapshots: { get(): Snapshot; subscribe(l: () => void): () => void },
    private now: () => number = Date.now,
  ) {
    const get = core.getTouch;
    this.read = core.info.capabilities.includes('core.touch') && typeof get === 'function' ? () => get.call(core) : null;
    this.phase = reading.getState().phase;
    if (this.phase.kind === 'holding') this.origin = this.phase.point;
    this.active = snapshots.get().reading.phase === 'active';
  }

  get state() { return { phase: this.phase, origin: this.origin, pressure: this.sensor.value }; }

  subscribe(listener: (event: FeelEvent) => void) {
    if (this.listeners.size === 0) {
      this.phase = this.reading.getState().phase;
      if (this.phase.kind === 'holding') this.origin = this.phase.point;
      this.active = this.snapshots.get().reading.phase === 'active';
      this.stops = [this.reading.subscribe(this.follow), this.snapshots.subscribe(this.watch)];
    }
    this.listeners.add(listener);
    return () => {
      this.listeners.delete(listener);
      if (this.listeners.size > 0) return;
      this.stops.forEach((stop) => stop());
      this.stops = [];
      this.stopSampling();
    };
  }

  /** Strength of the touch landing now. Called by the controller for its first tap. */
  strength = (): number | null => {
    this.sensor.begin(this.now());
    this.sensor.sample(this.measure(), this.now());
    return this.sensor.value;
  };

  /** Note where a finger lands before the gesture handles it. */
  landingAt(point: Point, force?: number) {
    this.landing = point;
    this.force = force;
  }

  landed() {
    this.landing = null;
    if (this.reading.getState().phase.kind !== 'holding') return;
    this.emit({ type: 'pressure', value: this.sensor.value });
    this.stopSampling();
    // A finger can press harder without moving.
    if (this.read && this.listeners.size > 0) this.timer = setInterval(this.sample, theme.pressure.sampleMs);
  }

  moved(force?: number) {
    if (this.reading.getState().phase.kind !== 'holding') return;
    this.force = force;
    if (this.read || (force ?? 0) > 0 || this.sensor.source === 'force') this.sample();
  }

  private measure(): ContactSample {
    let native: number[] | undefined;
    try { native = this.read?.(); } catch { native = undefined; }
    const [radius, force] = Array.isArray(native) ? native : [];
    return { radius, force: Math.max(force || 0, this.force || 0) };
  }

  private sample = () => {
    const before = this.sensor.value;
    const firmer = this.sensor.sample(this.measure(), this.now());
    if (this.sensor.value !== before) this.emit({ type: 'pressure', value: this.sensor.value });
    if (firmer) this.reading.pressedFirmly();
  };

  private follow = () => {
    const { phase } = this.reading.getState();
    if (phase === this.phase) return;
    const was = this.phase;
    this.phase = phase;
    if (phase.kind === 'holding' && was.kind !== 'holding') this.origin = phase.point;
    if (phase.kind !== 'holding') {
      this.stopSampling();
      this.sensor.begin(this.now());
    }
    this.emit({ type: 'phase', phase, origin: this.origin });
    if (was.kind === 'locked' && phase.kind === 'idle' && this.landing) this.emit({ type: 'tap', point: this.landing });
  };

  private watch = () => {
    const active = this.snapshots.get().reading.phase === 'active';
    if (active && !this.active && this.phase.kind === 'holding') this.emit({ type: 'engaged' });
    this.active = active;
  };

  private stopSampling() {
    if (this.timer) clearInterval(this.timer);
    this.timer = null;
  }

  private emit(event: FeelEvent) { this.listeners.forEach((l) => l(event)); }
}
