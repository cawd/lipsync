import type { LightPhase } from '../gestures/readingController';
import type { Point } from '../gestures/readingGesture';
import { theme, type GradientStop } from '../theme';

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
export function lightShader(): string {
  return `
uniform float2 size;
uniform float2 center;
uniform float reach;
uniform float fade;
${ramp('field', light.field)}
${ramp('glint', light.glint)}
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
