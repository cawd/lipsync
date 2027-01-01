import type { LipSyncModule } from 'lipsync/contract';
import { theme, type Pulse } from '../theme';

const h = theme.haptics;

/** Tactile feedback for one reading gesture. It only observes; it never affects the gesture. */
export class ReadingHaptics {
  private last = -Infinity;
  private detent = 0;
  private locked = false;
  private quiet = false;
  private settle: ReturnType<typeof setTimeout> | null = null;

  constructor(private core: Pick<LipSyncModule, 'haptic'>, private now: () => number = Date.now) {}

  /** `strength` is a measured press in 0..1, or null when unknown. */
  press(strength: number | null) {
    this.reset();
    const { kind, min, max } = h.press;
    this.play([kind, min + (max - min) * (strength ?? 0.4)]);
  }

  /** Native confirmed the reading. */
  started() {
    // A flick locks before native confirms. The latch already spoke for both.
    if (!this.locked) this.play(h.start);
  }

  slide(progress: number) {
    let next = this.detent;
    while (next < h.slide.length && progress >= h.slide[next][0]) next++;
    if (next > this.detent) {
      this.detent = next;
      // The latch takes over at the end of the slide.
      if (progress < 1 && this.spaced()) this.play(h.slide[next - 1][1]);
      return;
    }
    while (next > 0 && progress < h.slide[next - 1][0] - h.slideHysteresis) next--;
    if (next < this.detent) {
      this.detent = next;
      if (this.spaced()) this.play(h.slideBack);
    }
  }

  firm() {
    if (!this.locked && this.spaced()) this.play(h.firm);
  }

  lock() {
    this.locked = true;
    this.play(h.lock);
    this.clear();
    this.settle = setTimeout(() => {
      this.settle = null;
      this.play(h.lockSettle);
    }, h.lockSettleMs);
  }

  /** Call before asking native to stop, so its confirmation stays quiet. */
  expectStop() { this.quiet = true; }

  /** The user ended a reading. Answer at once instead of waiting for native. */
  release(fromLock: boolean) {
    this.clear();
    this.play(fromLock ? h.unlock : h.release);
  }

  /** Native left the reading. */
  stopped() {
    this.clear();
    if (!this.quiet) this.play(h.stop);
    this.quiet = false;
    this.locked = false;
  }

  reset() {
    this.clear();
    this.detent = 0;
    this.locked = false;
    this.quiet = false;
  }

  private spaced() { return this.now() - this.last >= h.gapMs; }

  private play([kind, intensity]: Pulse) {
    this.last = this.now();
    this.core.haptic(kind, Math.round(intensity * 100) / 100);
  }

  private clear() {
    if (this.settle) clearTimeout(this.settle);
    this.settle = null;
  }
}
