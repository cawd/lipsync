import type { LightPhase } from '../gestures/readingController';
import type { Point } from '../gestures/readingGesture';
import { palettes, theme, type GradientStop, type Palette } from '../theme';

const light = theme.light;

export interface Frame { width: number; height: number; left: number; top: number }

/** Maps a touch inside the safe area onto the full screen, in 0..1. */
export function anchor(point: Point, frame: Frame): Point {
  return { x: (point.x + frame.left) / Math.max(1, frame.width), y: (point.y + frame.top) / Math.max(1, frame.height) };
}

/** Reduce Motion only cross-fades between contact and the settled field. */
export function stillTarget(to: LightPhase, frame: Frame): { center: Point; reach: number } | null {
  if (to.kind === 'idle') return null;
  if (to.kind === 'holding') return { center: anchor(to.point, frame), reach: light.contact };
  return { center: light.settled, reach: 1 };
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

const rgb = ([r, g, b]: readonly [number, number, number]) => `float3(${f(r)}, ${f(g)}, ${f(b)})`;

/**
 * Split the cool highlight away from the iris as the light spreads.
 * Both gradients settle completely when the gesture ends.
 * While a finger is down, a core, its trail and a ripple sit on top.
 */
export function lightShader({ field, glint, touch }: Pick<Palette, 'field' | 'glint' | 'touch'> = palettes.dark): string {
  const [, br, bg, bb] = field[field.length - 1];
  const onLight = br + bg + bb > 1.5;
  return `
uniform float2 size;
uniform float2 center;
uniform float2 halo;
uniform float reach;
uniform float fade;
uniform float2 stretch;
uniform float4 touch;
uniform float depth;
uniform float3 trail;
uniform float4 ring;
${ramp('field', perceptualStops(field))}
${ramp('glint', perceptualStops(glint))}
float3 coreColor() { return ${rgb(touch.core)}; }
float3 rimColor() { return ${rgb(touch.rim)}; }

float4 over(float4 under, float3 color, float alpha) {
  float a = clamp(alpha, 0.0, 1.0);
  return float4(color * a, a) + under * (1.0 - a);
}

// Lengthens distances along the direction of travel.
float2 smear(float2 d, float amount) {
  float k = length(stretch) * amount;
  if (k < 0.001) return d;
  float2 axis = stretch / length(stretch);
  float along = dot(d, axis);
  return (d - axis * along) * (1.0 + 0.35 * k) + axis * along / (1.0 + k);
}

float band(float d, float r, float w) {
  float u = (d - r) / w;
  return exp(-u * u);
}

// How far a color stands out from the background, in approximate luminance.
float gapOf(float4 c) {
  float3 seen = c.rgb + ${rgb([br, bg, bb])} * (1.0 - c.a);
  float lum = dot(seen * seen, float3(0.2126, 0.7152, 0.0722));
  return ${onLight ? '1.0 - lum' : 'lum'};
}

// Eases added light into a ceiling, so captions over it keep their contrast.
float4 tame(float4 under, float4 c) {
  float room = ${f(onLight ? 1 - touch.limit : touch.limit)};
  float g0 = gapOf(under);
  float added = gapOf(c) - g0;
  if (added <= 0.0001) return c;
  float left = max(room - g0, 0.0);
  float eased = left * (1.0 - exp(-added / max(left, 0.0001)));
  return mix(under, c, eased / added);
}
half4 main(float2 p) {
  float4 c4 = float4(0.0);
  if (reach > 0.0) {
    float contact = ${f(light.contact)};
    float radius = length(size) * ${f(light.radius)} * reach;
    float up = max(0.0, (reach - contact) / (1.0 - contact));
    float spread = min(1.0, up * up);
    float visibility = min(1.0, reach / (contact * ${f(theme.feel.glow.light)}));
    float2 c = center * size;
    float2 g = float2(halo.x * (1.0 - spread), halo.y + ${f(light.glintDrop)} * spread) * size;
    float4 base = field(length(smear(p - c, 0.6)) / radius);
    float4 glow = glint(length(smear(p - g, 1.0)) / (radius * ${f(light.glintRadius)}));
    float a0 = base.a * visibility;
    float a1 = glow.a * visibility * (1.0 - ${f(light.glintFade)} * min(reach, 1.0));
    c4 = float4(glow.rgb * a1 + base.rgb * a0 * (1.0 - a1), a1 + a0 * (1.0 - a1));
  }

  float4 under = c4;
  if (trail.z > 0.001) {
    float2 seg = touch.xy - trail.xy;
    float t = clamp(dot(p - trail.xy, seg) / max(dot(seg, seg), 1.0), 0.0, 1.0);
    float wake = band(length(p - trail.xy - seg * t), 0.0, max(touch.z, 1.0) * (0.3 + 0.45 * t));
    c4 = over(c4, coreColor(), wake * t * trail.z * ${f(touch.trailAlpha)});
  }

  if (touch.w > 0.001) {
    float d = length(smear(p - touch.xy, 0.5));
    float r = max(touch.z, 1.0);
    float u = d / r;
    float bloom = exp(-u * u * 0.3) * ${f(touch.deepen)} * (0.1 + 0.32 * depth);
    c4 = over(c4, coreColor(), bloom * touch.w);
    // A soft pad of light. Pressing harder fills it in and melts its edge.
    float body = exp(-u * u * (1.5 - 0.3 * depth)) * (0.7 + 0.3 * depth);
    float rim = band(d, r * 0.85, r * (0.32 + 0.2 * depth)) * (1.0 - 0.7 * depth);
    c4 = over(c4, coreColor(), body * ${f(touch.coreAlpha)} * touch.w);
    c4 = over(c4, rimColor(), rim * ${f(touch.rimAlpha)} * touch.w);
  }

  if (ring.w > 0.001) {
    // A ripple of light: broad, and filled in faintly behind its crest.
    float d = length(p - ring.xy);
    float crest = band(d, ring.z, 8.0 + ring.z * 0.3);
    float wash = (1.0 - smoothstep(0.0, ring.z, d)) * 0.35;
    c4 = over(c4, rimColor(), (crest + wash) * ring.w * ${f(touch.rimAlpha * 1.6)});
  }

  float touched = max(max(touch.w, ring.w), trail.z);
  if (touched > 0.001) c4 = tame(under, c4);
  return half4(c4 * fade);
}`;
}
