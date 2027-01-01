import { palettes } from '../theme';
import { anchor, holdReach, lightShader, lightTarget, perceptualStops, stillTarget } from './light';

const frame = { width: 400, height: 800, left: 0, top: 60 };
const holding = { kind: 'holding', point: { x: 100, y: 340 }, progress: 0.5 } as const;

it('maps touches inside the safe area onto the full screen', () => {
  expect(anchor({ x: 100, y: 340 }, frame)).toEqual({ x: 0.25, y: 0.5 });
});

it('eases in on contact, then follows the finger', () => {
  expect(holdReach(0)).toBeCloseTo(0.16);
  expect(holdReach(0.5)).toBeCloseTo(0.315);
  expect(holdReach(3)).toBeCloseTo(0.78);
  expect(lightTarget('idle', holding, frame).curve).toEqual({ kind: 'easeOut', ms: 140 });
  expect(lightTarget('holding', holding, frame).curve).toEqual({ kind: 'none' });
});

it('settles when locked and falls away afterwards', () => {
  expect(lightTarget('holding', { kind: 'locked' }, frame)).toEqual({ center: { x: 0.7, y: 0.79 }, reach: 1, curve: { kind: 'smooth', ms: 440 } });
  expect(lightTarget('locked', { kind: 'idle' }, frame)).toEqual({ center: { x: 0.5, y: 1 }, reach: 0, curve: { kind: 'smooth', ms: 540 } });
  expect(lightTarget('holding', { kind: 'idle' }, frame)).toEqual({ center: null, reach: 0, curve: { kind: 'smooth', ms: 240 } });
});

it('keeps a fixed reach under Reduce Motion', () => {
  expect(stillTarget({ kind: 'idle' }, frame)).toBeNull();
  expect(stillTarget(holding, frame)).toMatchObject({ reach: 0.16, curve: { kind: 'none' } });
  expect(stillTarget({ kind: 'locked' }, frame)).toMatchObject({ reach: 1 });
});

it('fills in gradient stops and keeps the originals', () => {
  const stops = perceptualStops(palettes.dark.glint);
  expect(stops).toHaveLength(13);
  palettes.dark.glint.forEach((stop, i) => expect(stops[i * 4]).toEqual(stop));
  const flat = perceptualStops([[0, 0.2, 0.4, 0.6, 1], [1, 0.2, 0.4, 0.6, 0]]);
  [0.2, 0.4, 0.6, 0.5].forEach((v, i) => expect(flat[2][i + 1]).toBeCloseTo(v, 4));
  expect(lightShader()).not.toMatch(/NaN|undefined/);
});

it('ends each reading light on its own background', () => {
  expect(palettes.dark.field.at(-1)).toEqual([1, 0, 0, 0, 1]);
  expect(palettes.light.field.at(-1)).toEqual([1, 1, 1, 1, 1]);
  expect(lightShader(palettes.light)).not.toMatch(/NaN|undefined/);
  expect(lightShader(palettes.light)).not.toEqual(lightShader(palettes.dark));
});
