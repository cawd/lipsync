import { theme } from '../theme';

// Everything here runs on the UI thread, one step per frame. Positions are in points on the full screen.

const L = theme.light;
const F = theme.feel;
const P = theme.pressure;
const S = F.springs;

export const IDLE = 0;
export const HOLDING = 1;
export const LOCKED = 2;

interface Spring { x: number; v: number }
type Tuning = readonly [number, number];

export interface Body {
  mode: number;
  width: number;
  height: number;
  /** Where the finger is and where it landed. */
  tx: number; ty: number; ox: number; oy: number;
  progress: number;
  /** Measured press in 0..1, or -1 without one. */
  measured: number;
  age: number;
  falling: boolean;
  coreX: Spring; coreY: Spring;
  haloX: Spring; haloY: Spring;
  fieldX: Spring; fieldY: Spring;
  press: Spring;
  reach: Spring;
  pressure: Spring;
  lift: Spring;
  /** 0 while the light belongs to a finger, 1 once it has settled. */
  settle: Spring;
  ringX: number; ringY: number; ringAge: number; ringPower: number;
}

export interface Command {
  kind: 'hold' | 'move' | 'lock' | 'release' | 'engage' | 'pressure' | 'tap' | 'resize';
  x?: number; y?: number; ox?: number; oy?: number; value?: number;
}

function spring(x = 0): Spring {
  'worklet';
  return { x, v: 0 };
}

function place(s: Spring, x: number) {
  'worklet';
  s.x = x;
  s.v = 0;
}

function pull(s: Spring, to: number, tuning: Tuning, dt: number) {
  'worklet';
  const w = (2 * Math.PI) / tuning[0];
  s.v += (w * w * (to - s.x) - 2 * tuning[1] * w * s.v) * dt;
  s.x += s.v * dt;
}

function clamp(v: number, lo = 0, hi = 1): number {
  'worklet';
  return Math.min(hi, Math.max(lo, v));
}

function mix(a: number, b: number, t: number): number {
  'worklet';
  return a + (b - a) * t;
}

function rest(s: Spring, to: number, eps: number): boolean {
  'worklet';
  return Math.abs(s.x - to) < eps && Math.abs(s.v) < eps * 10;
}

export function createBody(width: number, height: number): Body {
  'worklet';
  const x = L.rest.x * width;
  const y = L.rest.y * height;
  return {
    mode: IDLE, width, height, tx: x, ty: y, ox: x, oy: y, progress: 0, measured: -1, age: 0, falling: false,
    coreX: spring(x), coreY: spring(y), haloX: spring(x), haloY: spring(y), fieldX: spring(x), fieldY: spring(y),
    press: spring(), reach: spring(), pressure: spring(), lift: spring(), settle: spring(),
    ringX: x, ringY: y, ringAge: 1, ringPower: 0,
  };
}

function placeAll(b: Body, x: number, y: number) {
  'worklet';
  place(b.coreX, x); place(b.coreY, y);
  place(b.haloX, x); place(b.haloY, y);
  place(b.fieldX, x); place(b.fieldY, y);
}

function ring(b: Body, x: number, y: number, power: number) {
  'worklet';
  b.ringX = x; b.ringY = y; b.ringAge = 0; b.ringPower = power;
}

/** How hard the finger seems to press, in 0..1. */
export function intensity(age: number, measured: number, speed: number): number {
  'worklet';
  const held = P.hold * (0.6 * (1 - Math.exp(-age / P.holdFast)) + 0.4 * (1 - Math.exp(-age / P.holdSlow)));
  const base = measured < 0 ? held : mix(held, measured * (0.55 + 0.45 * (held / P.hold)), P.measured);
  // A gliding finger presses more lightly than a planted one.
  return clamp(base * (1 - P.glide * clamp(speed / F.stretchSpeed)));
}

export function command(b: Body, c: Command) {
  'worklet';
  const x = c.x ?? b.tx;
  const y = c.y ?? b.ty;
  switch (c.kind) {
    case 'hold':
      b.mode = HOLDING;
      b.tx = x; b.ty = y; b.ox = c.ox ?? x; b.oy = c.oy ?? y;
      b.progress = c.value ?? 0;
      b.measured = -1;
      b.age = 0;
      b.falling = false;
      // The light is born under the finger, already faintly visible on the first frame.
      placeAll(b, x, y);
      place(b.press, 0.35);
      place(b.reach, L.contact * 0.3);
      place(b.pressure, 0);
      place(b.lift, b.progress);
      place(b.settle, 0);
      break;
    case 'move':
      b.tx = x; b.ty = y;
      b.progress = c.value ?? 0;
      break;
    case 'pressure':
      b.measured = c.value ?? -1;
      break;
    case 'engage':
      if (b.mode !== HOLDING) break;
      b.press.v += F.kick.engage;
      b.reach.v += 0.5;
      ring(b, b.coreX.x, b.coreY.x, 0.6);
      break;
    case 'lock':
      if (b.mode === HOLDING) {
        b.press.v += F.kick.lock;
        b.reach.v += F.kick.lockBloom;
        ring(b, b.tx, b.ty, 1);
      } else {
        placeAll(b, L.rest.x * b.width, L.rest.y * b.height);
        place(b.press, 0);
        place(b.settle, 1);
      }
      b.mode = LOCKED;
      b.falling = false;
      break;
    case 'release':
      b.falling = b.mode === LOCKED;
      b.mode = IDLE;
      b.progress = 0;
      break;
    case 'tap':
      ring(b, x, y, 0.8);
      break;
    case 'resize': {
      const sx = x / Math.max(1, b.width);
      const sy = y / Math.max(1, b.height);
      b.coreX.x *= sx; b.haloX.x *= sx; b.fieldX.x *= sx;
      b.coreY.x *= sy; b.haloY.x *= sy; b.fieldY.x *= sy;
      b.tx *= sx; b.ox *= sx; b.ringX *= sx;
      b.ty *= sy; b.oy *= sy; b.ringY *= sy;
      b.width = x; b.height = y;
      break;
    }
  }
}

function leash(sx: Spring, sy: Spring, x: number, y: number, limit: number) {
  'worklet';
  const dx = sx.x - x;
  const dy = sy.x - y;
  const d = Math.sqrt(dx * dx + dy * dy);
  if (d > limit) {
    sx.x = x + (dx / d) * limit;
    sy.x = y + (dy / d) * limit;
  }
}

function integrate(b: Body, dt: number) {
  'worklet';
  b.age += dt;
  if (b.ringAge < 1) b.ringAge = Math.min(1, b.ringAge + dt / F.ring.seconds);
  if (b.mode === HOLDING) {
    pull(b.coreX, b.tx, S.core, dt); pull(b.coreY, b.ty, S.core, dt);
    pull(b.haloX, b.tx, S.halo, dt); pull(b.haloY, b.ty, S.halo, dt);
    pull(b.fieldX, b.tx, S.field, dt); pull(b.fieldY, b.ty, S.field, dt);
    leash(b.haloX, b.haloY, b.tx, b.ty, F.trail);
    leash(b.fieldX, b.fieldY, b.tx, b.ty, F.trail * 1.6);
    const speed = Math.sqrt(b.haloX.v * b.haloX.v + b.haloY.v * b.haloY.v);
    pull(b.pressure, intensity(b.age, b.measured, speed), S.pressure, dt);
    pull(b.lift, b.progress, S.lift, dt);
    pull(b.press, 1, S.press, dt);
    const lift = clamp(b.lift.x);
    const breath = 1 + F.breath.amount * Math.sin((b.age * 2 * Math.PI) / F.breath.seconds);
    const glow = L.contact * mix(F.glow.light, F.glow.firm, clamp(b.pressure.x)) * breath;
    pull(b.reach, glow + L.liftGain * lift * lift, S.bloom, dt);
    return;
  }
  pull(b.press, 0, b.mode === LOCKED ? S.press : S.release, dt);
  pull(b.lift, 0, S.release, dt);
  if (b.mode === LOCKED || b.falling) {
    const to = b.mode === LOCKED ? L.settled : L.rest;
    const x = to.x * b.width;
    const y = to.y * b.height;
    const drift = b.mode === LOCKED ? S.drift : S.fall;
    pull(b.fieldX, x, drift, dt); pull(b.fieldY, y, drift, dt);
    pull(b.haloX, x, drift, dt); pull(b.haloY, y, drift, dt);
    pull(b.reach, b.mode === LOCKED ? 1 : 0, b.mode === LOCKED ? S.settle : S.fall, dt);
    pull(b.settle, 1, S.drift, dt);
    return;
  }
  // Let go: the glow draws back into the point where the finger was.
  pull(b.haloX, b.tx, S.release, dt); pull(b.haloY, b.ty, S.release, dt);
  pull(b.fieldX, b.tx, S.release, dt); pull(b.fieldY, b.ty, S.release, dt);
  pull(b.reach, 0, S.release, dt);
}

/** Advances the simulation. Returns false once nothing moves. */
export function step(b: Body, seconds: number): boolean {
  'worklet';
  const total = clamp(seconds, 0, 0.05);
  const n = Math.max(1, Math.ceil(total / (1 / 240)));
  for (let i = 0; i < n; i++) integrate(b, total / n);
  if (b.mode === HOLDING || b.ringAge < 1) return true;
  if (b.mode === LOCKED) {
    const x = L.settled.x * b.width;
    const y = L.settled.y * b.height;
    if (rest(b.reach, 1, 0.001) && rest(b.fieldX, x, 0.3) && rest(b.fieldY, y, 0.3) && rest(b.press, 0, 0.005)) {
      placeAll(b, x, y);
      place(b.reach, 1); place(b.settle, 1); place(b.press, 0); place(b.lift, 0);
      return false;
    }
    return true;
  }
  if (b.reach.x < 0.002 && b.press.x < 0.01) {
    place(b.reach, 0); place(b.press, 0); place(b.lift, 0);
    return false;
  }
  return true;
}

/** Uniforms for `lightShader`. */
export function uniforms(b: Body) {
  'worklet';
  const w = Math.max(1, b.width);
  const h = Math.max(1, b.height);
  const settle = clamp(b.settle.x);
  const press = Math.max(0, b.press.x);
  const pressure = clamp(b.pressure.x);
  const lift = clamp(b.lift.x);
  const vx = b.haloX.v;
  const vy = b.haloY.v;
  const speed = Math.sqrt(vx * vx + vy * vy);
  const k = speed > 1 ? (F.stretch * clamp(speed / F.stretchSpeed) * (1 - settle)) / speed : 0;
  const t = b.ringAge;
  const out = 1 - (1 - t) * (1 - t) * (1 - t);
  const trail = clamp((lift - F.trailIn.from) / (F.trailIn.to - F.trailIn.from)) * clamp(press);
  const size = mix(F.core.light, F.core.firm, pressure) * (0.4 + 0.6 * press) * (1 - F.tension * lift * lift);
  return {
    size: [w, h],
    center: [b.fieldX.x / w, b.fieldY.x / h],
    halo: [b.haloX.x / w, b.haloY.x / h],
    reach: Math.max(0, b.reach.x),
    fade: 1,
    stretch: [vx * k, vy * k],
    touch: [b.coreX.x, b.coreY.x, size, clamp(press)],
    depth: pressure * (1 - settle) * clamp(press),
    trail: [b.ox, b.oy, trail],
    ring: [b.ringX, b.ringY, mix(F.ring.from, F.ring.to * (0.6 + 0.4 * b.ringPower), out), t < 1 ? (1 - t) * (1 - t) * b.ringPower : 0],
  };
}
