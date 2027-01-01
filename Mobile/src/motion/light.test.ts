import { palettes } from '../theme';
import { anchor, lightShader, perceptualStops, stillTarget } from './light';
import { createBody, uniforms } from './physics';

const frame = { width: 400, height: 800, left: 0, top: 60 };
const holding = { kind: 'holding', point: { x: 100, y: 340 }, progress: 0.5 } as const;

it('maps touches inside the safe area onto the full screen', () => {
  expect(anchor({ x: 100, y: 340 }, frame)).toEqual({ x: 0.25, y: 0.5 });
});

it('keeps a fixed reach under Reduce Motion', () => {
  expect(stillTarget({ kind: 'idle' }, frame)).toBeNull();
  expect(stillTarget(holding, frame)).toEqual({ center: { x: 0.25, y: 0.5 }, reach: 0.16 });
  expect(stillTarget({ kind: 'locked' }, frame)).toMatchObject({ reach: 1 });
});

it('supplies every uniform the shader declares', () => {
  const declared = [...lightShader().matchAll(/uniform \w+ (\w+);/g)].map((m) => m[1]).sort();
  expect(Object.keys(uniforms(createBody(400, 800))).sort()).toEqual(declared);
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
