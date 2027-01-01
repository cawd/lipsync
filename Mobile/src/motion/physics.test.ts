import { theme } from '../theme';
import { command, createBody, intensity, step, uniforms, type Body } from './physics';

const run = (b: Body, seconds: number) => {
  let moving = true;
  for (let t = 0; t < seconds; t += 1 / 60) moving = step(b, 1 / 60);
  return moving;
};
const held = () => {
  const b = createBody(400, 800);
  command(b, { kind: 'hold', x: 100, y: 500, ox: 100, oy: 500, value: 0 });
  return b;
};

it('is born under the finger and shows on the first frame', () => {
  const u = uniforms(held());
  expect(u.touch.slice(0, 2)).toEqual([100, 500]);
  expect(u.touch[3]).toBeGreaterThan(0);
  expect(u.center).toEqual([0.25, 0.625]);
  expect(u.halo).toEqual(u.center);
});

it('springs in with a little overshoot', () => {
  const b = held();
  let peak = 0;
  for (let i = 0; i < 90; i++) { step(b, 1 / 60); peak = Math.max(peak, b.press.x); }
  expect(peak).toBeGreaterThan(1.02);
  expect(b.press.x).toBeCloseTo(1, 2);
});

it('follows the finger, with the glow trailing and stretching behind the core', () => {
  const b = held();
  run(b, 1);
  for (let i = 1; i <= 10; i++) { command(b, { kind: 'move', x: 100 + i * 15, y: 500, value: 0 }); step(b, 1 / 60); }
  expect(b.coreX.x).toBeGreaterThan(b.haloX.x);
  expect(b.haloX.x).toBeGreaterThan(b.fieldX.x);
  expect(250 - b.haloX.x).toBeLessThanOrEqual(theme.feel.trail + 1e-6);
  expect(uniforms(b).stretch[0]).toBeGreaterThan(0.1);
  run(b, 2);
  expect(b.haloX.x).toBeCloseTo(250, 0);
  expect(uniforms(b).stretch[0]).toBeCloseTo(0, 3);
});

it('grows with hold time and measured pressure, and eases while gliding', () => {
  expect(intensity(1, -1, 0)).toBeGreaterThan(intensity(0.1, -1, 0));
  expect(intensity(1, 1, 0)).toBeGreaterThan(intensity(1, 0.1, 0) + 0.5);
  expect(intensity(1, -1, 2000)).toBeLessThan(intensity(1, -1, 0));
  const size = (value: number) => {
    const b = held();
    command(b, { kind: 'pressure', value });
    run(b, 1.5);
    return uniforms(b);
  };
  expect(size(1).touch[2]).toBeGreaterThan(size(0.1).touch[2]);
  expect(size(1).reach).toBeGreaterThan(size(0.1).reach);
});

it('leaves a trail only on the way up', () => {
  const b = held();
  run(b, 0.5);
  expect(uniforms(b).trail[2]).toBe(0);
  command(b, { kind: 'move', x: 100, y: 440, value: 0.65 });
  run(b, 0.5);
  expect(uniforms(b).trail).toEqual([100, 500, expect.closeTo(1, 2)]);
});

it('draws back into the touch point on release and stops', () => {
  const b = held();
  run(b, 1);
  command(b, { kind: 'release' });
  expect(run(b, 1)).toBe(false);
  const u = uniforms(b);
  expect(u.reach).toBe(0);
  expect(u.touch[3]).toBe(0);
  expect(u.center[0]).toBeCloseTo(0.25);
});

it('ripples on lock and comes to rest in the settled field', () => {
  const b = held();
  run(b, 1);
  command(b, { kind: 'lock' });
  step(b, 1 / 60);
  expect(uniforms(b).ring[3]).toBeGreaterThan(0.5);
  expect(run(b, 4)).toBe(false);
  const u = uniforms(b);
  expect(u.reach).toBe(1);
  expect(u.center[0]).toBeCloseTo(theme.light.settled.x);
  expect(u.center[1]).toBeCloseTo(theme.light.settled.y);
  expect(u.halo).toEqual(u.center);
  expect([u.touch[3], u.depth, u.trail[2], u.ring[3]]).toEqual([0, 0, 0, 0]);
  command(b, { kind: 'release' });
  command(b, { kind: 'tap', x: 50, y: 60 });
  step(b, 1 / 60);
  expect(uniforms(b).ring.slice(0, 2)).toEqual([50, 60]);
  expect(run(b, 3)).toBe(false);
});

it('stays stable through long frames and resizes', () => {
  const b = held();
  command(b, { kind: 'move', x: 390, y: 100, value: 0.9 });
  for (let i = 0; i < 20; i++) step(b, 5);
  command(b, { kind: 'resize', x: 800, y: 400 });
  step(b, 0);
  expect(Object.values(uniforms(b)).flat().every(Number.isFinite)).toBe(true);
});
