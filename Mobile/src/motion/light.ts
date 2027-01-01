import type { LightPhase } from '../gestures/readingController';
import type { Point } from '../gestures/readingGesture';
import { palettes, theme, type GradientStop, type Palette } from '../theme';

const light = theme.light;

export interface Frame { width: number; height: number; left: number; top: number }
export type Curve = { kind: 'none' } | { kind: 'smooth' | 'easeOut'; ms: number };
export interface LightTarget { center: Point | null; reach: number; curve: Curve }

/** Maps a touch inside the safe area onto the full screen, in 0..1. */
export function anchor(point: Point, frame: Frame): Point {
  return { x: (point.x + frame.left) / Math.max(1, frame.width), y: (point.y + frame.top) / Math.max(1, frame.height) };
}

export function holdReach(progress: number): number {
  const lift = Math.min(1, Math.max(0, progress));
  return light.contact + light.liftGain * lift * lift;
}

/** Where the light goes next. A null center keeps the current one. */
export function lightTarget(from: LightPhase['kind'], to: LightPhase, frame: Frame): LightTarget {
  const t = light.timing;
  switch (to.kind) {
    case 'idle': {
      const fall = from === 'locked';
      return { center: fall ? light.rest : null, reach: 0, curve: { kind: 'smooth', ms: fall ? t.fall : t.release } };
    }
    case 'holding':
      // Follow the finger directly. Only the initial touch eases in.
      return { center: anchor(to.point, frame), reach: holdReach(to.progress), curve: from === 'idle' ? { kind: 'easeOut', ms: t.contact } : { kind: 'none' } };
    case 'locked':
      return { center: light.settled, reach: 1, curve: { kind: 'smooth', ms: t.settle } };
  }
}

/** Reduce Motion only cross-fades between contact and the settled field. */
export function stillTarget(to: LightPhase, frame: Frame): LightTarget | null {
  if (to.kind === 'idle') return null;
  if (to.kind === 'holding') return { center: anchor(to.point, frame), reach: light.contact, curve: { kind: 'none' } };
  return { center: light.settled, reach: 1, curve: { kind: 'none' } };
}

type Rgb = [number, number, number];
const toLinear = (c: number) => (c <= 0.04045 ? c / 12.92 : ((c + 0.055) / 1.055) ** 2.4);
const toSrgb = (c: number) => {
  const v = Math.min(1, Math.max(0, c));
  return v <= 0.0031308 ? v * 12.92 : 1.055 * v ** (1 / 2.4) - 0.055;
};

function toOklab([r, g, b]: Rgb): Rgb {
  const [R, G, B] = [toLinear(r), toLinear(g), toLinear(b)];
  const l = Math.cbrt(0.4122214708 * R + 0.5363325363 * G + 0.0514459929 * B);
  const m = Math.cbrt(0.2119034982 * R + 0.6806995451 * G + 0.1073969566 * B);
  const s = Math.cbrt(0.0883024619 * R + 0.2817188376 * G + 0.6299787005 * B);
  return [
    0.2104542553 * l + 0.793617785 * m - 0.0040720468 * s,
    1.9779984951 * l - 2.428592205 * m + 0.4505937099 * s,
    0.0259040371 * l + 0.7827717662 * m - 0.808675766 * s,
  ];
}

function fromOklab([L, A, B]: Rgb): Rgb {
  const l = (L + 0.3963377774 * A + 0.2158037573 * B) ** 3;
  const m = (L - 0.1055613458 * A - 0.0638541728 * B) ** 3;
  const s = (L - 0.0894841775 * A - 1.291485548 * B) ** 3;
  return [
    toSrgb(4.0767416621 * l - 3.3077115913 * m + 0.2309699292 * s),
    toSrgb(-1.2684380046 * l + 2.6097574011 * m - 0.3413193965 * s),
    toSrgb(-0.0041960863 * l - 0.7034186147 * m + 1.707614701 * s),
  ];
}

/** SwiftUI blends gradients perceptually. Extra stops let a linear shader follow the same curve. */
export function perceptualStops(stops: readonly GradientStop[], steps = 4): GradientStop[] {
  const out: GradientStop[] = [stops[0]];
  for (let i = 1; i < stops.length; i++) {
    const [t0, r0, g0, b0, a0] = stops[i - 1];
    const [t1, r1, g1, b1, a1] = stops[i];
    const from = toOklab([r0, g0, b0]);
    const to = toOklab([r1, g1, b1]);
    for (let k = 1; k < steps; k++) {
      const u = k / steps;
      const mix = (x: number, y: number) => x + (y - x) * u;
      out.push([mix(t0, t1), ...fromOklab([mix(from[0], to[0]), mix(from[1], to[1]), mix(from[2], to[2])]), mix(a0, a1)]);
    }
    out.push(stops[i]);
  }
  return out;
}

const f = (n: number) => n.toFixed(5);
const rgba = ([, r, g, b, a]: GradientStop) => `float4(${f(r)}, ${f(g)}, ${f(b)}, ${f(a)})`;

function ramp(name: string, stops: readonly GradientStop[]): string {
  let body = `float4 c = ${rgba(stops[0])};\n`;
  for (let i = 1; i < stops.length; i++) {
    const span = Math.max(1e-4, stops[i][0] - stops[i - 1][0]);
    body += `  c = mix(c, ${rgba(stops[i])}, clamp((t - ${f(stops[i - 1][0])}) / ${f(span)}, 0.0, 1.0));\n`;
  }
  return `float4 ${name}(float t) {\n  ${body}  return c;\n}\n`;
}

/**
 * Split the cool highlight away from the iris as the light spreads.
 * Both gradients settle completely when the gesture ends.
 */
export function lightShader({ field, glint }: Pick<Palette, 'field' | 'glint'> = palettes.dark): string {
  return `
uniform float2 size;
uniform float2 center;
uniform float reach;
uniform float fade;
${ramp('field', perceptualStops(field))}
${ramp('glint', perceptualStops(glint))}
half4 main(float2 p) {
  if (reach <= 0.0) return half4(0.0);
  float contact = ${f(light.contact)};
  float radius = length(size) * ${f(light.radius)} * reach;
  float lift = max(0.0, (reach - contact) / (1.0 - contact));
  float spread = lift * lift;
  float visibility = min(1.0, reach / contact);
  float2 c = center * size;
  float2 g = float2(center.x * (1.0 - spread), center.y + ${f(light.glintDrop)} * spread) * size;
  float4 base = field(length(p - c) / radius);
  float4 glow = glint(length(p - g) / (radius * ${f(light.glintRadius)}));
  float a0 = base.a * visibility;
  float a1 = glow.a * visibility * (1.0 - ${f(light.glintFade)} * reach);
  float3 rgb = glow.rgb * a1 + base.rgb * a0 * (1.0 - a1);
  return half4(float4(rgb, a1 + a0 * (1.0 - a1)) * fade);
}`;
}
