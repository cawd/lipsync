import { theme } from '../theme';

const p = theme.pressure;
const clamp = (v: number) => Math.min(1, Math.max(0, v));
const finite = (v: unknown): v is number => typeof v === 'number' && Number.isFinite(v);

export interface ContactSample {
  /** Contact radius in points. */
  radius?: number;
  /** Share of the maximum force, on hardware that measures it. */
  force?: number;
}

export type PressureSource = 'force' | 'radius' | 'none';

/**
 * Reads how hard one finger presses, from force where the hardware has it
 * and otherwise from the size of the contact. Returns null when neither is usable.
 */
export class PressureSensor {
  private began = 0;
  private baseline = 0;
  private forced = false;
  private firm = false;
  source: PressureSource = 'none';
  value: number | null = null;

  begin(now: number) {
    this.began = now;
    this.baseline = 0;
    this.forced = false;
    this.firm = false;
    this.source = 'none';
    this.value = null;
  }

  /** Returns true once each time the press turns firm. */
  sample({ radius, force }: ContactSample, now: number): boolean {
    // Force starts at zero on the first sample, so remember that it was seen.
    if (finite(force) && force > 0) this.forced = true;
    if (this.forced) {
      this.source = 'force';
      this.value = clamp((finite(force) ? force : 0) / p.fullForce);
    } else if (finite(radius) && radius >= p.radius.min && radius <= p.radius.max) {
      this.source = 'radius';
      this.value = this.fromRadius(radius, now - this.began);
    } else {
      return false;
    }
    if (this.firm) {
      if (this.value < p.firmOff) this.firm = false;
      return false;
    }
    this.firm = this.value >= p.firmOn;
    return this.firm;
  }

  private fromRadius(radius: number, age: number): number {
    // A contact keeps spreading just after landing. Take the settled size as this finger's own.
    if (this.baseline === 0 || age <= p.settleMs) this.baseline = Math.max(this.baseline, radius);
    else if (radius < this.baseline) this.baseline += (radius - this.baseline) * 0.2;
    const absolute = clamp((radius - p.radius.light) / (p.radius.firm - p.radius.light));
    const growth = clamp((radius / this.baseline - 1) / p.growth);
    // Fingers differ in size, so growth within one touch counts for more than size alone.
    const resting = 0.2 + 0.4 * absolute;
    return clamp(resting + (1 - resting) * growth);
  }
}
