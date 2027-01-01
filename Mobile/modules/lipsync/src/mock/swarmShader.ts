/**
 * A single-pass stand-in for the Metal swarm in Phone/SignalSwarm.swift.
 * It follows the same wave and digit filter, evaluating particles per pixel.
 */
export const swarmShader = `
uniform float2 size;
uniform float4 state; // time, activity, live, reveal
uniform float2 pose;  // opening, lateral
uniform float2 look;  // hue radians, intensity

const float2 extent = float2(2.59, 1.295);

float bell(float x) { return exp(-x * x); }
float sat(float x) { return clamp(x, 0.0, 1.0); }

float waveY(float x, float v, float phase, float a, float live) {
  float envelope = bell(0.91 * x) * (1.0 - 0.71 * smoothstep(1.04, 1.66, abs(x)));
  float crest = 4.1 * x - phase + 2.7 * v + 0.32 * sin(2.1 * x + 4.0 * v - 0.57 * phase);
  float curl = 6.6 * x + 0.79 * phase - 3.8 * v;
  float y = envelope * ((0.185 + 0.18 * a + 0.025 * live) * v
    + (0.068 + 0.345 * a) * sin(crest) + (0.026 + 0.087 * a) * cos(curl));
  y += bell(1.25 * x) * pose.x * (0.49 - 0.18 * a) * sin(1.57 * v);
  return y + 0.034 * sin(5.4 * x - 0.73 * phase) * bell(0.74 * x);
}

float3 tintAt(float x, float v, float phase) {
  float3 light = mix(float3(0.58, 0.43, 1.0), float3(0.18, 0.69, 1.0), 0.5 + 0.5 * sin(1.7 * x - 2.7 * v - 0.83 * phase));
  return mix(light, float3(1.0, 0.38, 0.31), smoothstep(0.87, 1.0, 0.5 + 0.5 * sin(2.5 * x + 2.8 * v + 0.52 * phase)));
}

float3 particles(float2 p, float t, float phase, float a, float live) {
  float3 sum = float3(0.0);
  float x0 = p.x - pose.y * 0.25;
  if (abs(x0) > 1.6) return sum;
  for (int i = 0; i < 39; i++) {
    float row = float(i) - 19.0;
    float v = row / 19.0;
    float spacing = 0.043 + 0.004 * sin(v * 3.1);
    float drift = 0.19 * t * cos(2.45 * v) + 0.074 * sin(1.16 * t + 3.3 * v) + 0.16 * v;
    float odd = 0.5 * mod(row, 2.0);
    float id = floor((x0 - drift) / spacing + odd + 0.5);
    float x = (id - odd) * spacing + drift;
    float y = waveY(x, v, phase, a, live);
    float2 h = fract(sin(float2(id * 56.8 + row * 124.7, id * 33.2 + row * 46.83)) * 1352.83);
    float envelope = bell(0.91 * x) * (1.0 - 0.71 * smoothstep(1.04, 1.66, abs(x)));
    y += (0.005 + 0.055 * v * v) * sin(t + 6.28 * h.x) * envelope;
    float2 o = float2(x0 - x, p.y - y);
    if (abs(o.y) < 0.065) {
      float crest = 4.1 * x - phase + 2.7 * v + 0.32 * sin(2.1 * x + 4.0 * v - 0.57 * phase);
      float curl = 6.6 * x + 0.79 * phase - 3.8 * v;
      float weight = (1.0 - smoothstep(0.68, 1.53, abs(x))) * (1.0 - 0.94 * smoothstep(0.56, 1.11, abs(v)));
      float gleam = 0.52 + 0.48 * cos(3.2 * x - 1.87 * v - 0.95 * phase);
      float focus = gleam * 0.51 + (0.5 + 0.5 * cos(crest + 0.36 * sin(curl))) * 0.49;
      float3 light = mix(tintAt(x, v, phase), float3(0.89, 0.985, 1.0), 0.92 * smoothstep(0.54, 1.0, focus));
      float radius = (0.004 + 0.009 * focus + 0.0015 * h.y) * sqrt(weight);
      float intensity = (0.35 + 0.78 * focus) * (0.65 + 0.43 * h.y) * sqrt(weight);
      intensity *= 1.0 + 0.32 * pose.x * bell(1.25 * x);
      float d = length(o);
      float core = 1.0 - smoothstep(radius - 0.0034, radius + 0.0034, d);
      sum += light * intensity * (core + 0.17 * bell(d * 65.0) + 0.043 * bell(o.y * 31.0));
    }
  }
  return sum;
}

float3 blurred(float2 p, float phase, float a, float live) {
  float weight = 1.0 - smoothstep(0.68, 1.53, abs(p.x));
  if (weight <= 0.0) return float3(0.0);
  float3 sum = float3(0.0);
  for (int i = 0; i < 13; i++) {
    float v = (float(i) - 6.0) / 6.0;
    float d = (p.y - waveY(p.x, v, phase, a, live)) * 16.0;
    float w = weight * (1.0 - 0.94 * smoothstep(0.56, 1.11, abs(v)));
    sum += tintAt(p.x, v, phase) * bell(d) * w * 0.16;
  }
  return sum;
}

float noise(float t) {
  float2 n = fract(sin((floor(t) + float2(0.0, 1.0)) * 71.43 + 2.1) * 2315.7);
  return mix(n.x, n.y, smoothstep(0.0, 1.0, fract(t))) - 0.5;
}

float digit(float2 grid, float choice, float aa, float fold) {
  float2 p = float2(grid.x, grid.y * 1.28);
  float s = 1.0 - fold;
  float zero = abs(length(float2(p.x, max(0.0, abs(p.y) - 0.15 * s))) - 0.24 * s);
  float one = min(length(float2(p.x - 0.04 * s, max(0.0, abs(p.y) - 0.39 * s))),
                  length(float2(max(0.0, abs(p.x) - 0.21 * s), p.y + 0.39 * s)));
  float2 flag = p - float2(0.04, 0.39) * s;
  float2 tip = float2(-0.21, -0.16);
  flag -= tip * clamp(dot(flag, tip) / dot(tip, tip), 0.0, s);
  one = min(one, length(flag));
  float eight = abs(length(float2(p.x, abs(p.y) - 0.19 * s)) - 0.20 * s);
  float d = choice > 0.89 ? eight : (choice > 0.48 ? one : zero);
  float stroke = mix(0.074, 0.136, fold);
  return 1.0 - smoothstep(stroke - aa, stroke + aa, d);
}

float3 rotate(float3 c, float angle) {
  float3 k = float3(0.57735);
  float co = cos(angle);
  return c * co + cross(k, c) * sin(angle) + k * dot(k, c) * (1.0 - co);
}

half4 main(float2 coord) {
  float2 p = (coord / size * 2.0 - 1.0) * extent * float2(1.0, -1.0);
  float px = 2.0 * extent.x / size.x;
  float t = state.x;
  float a = max(0.0, state.y);
  float live = state.z;
  float reveal = state.w;
  float phase = 1.68 * t + 0.3 * sin(0.9 * t);
  float3 light = float3(0.0);
  float3 swarm = float3(0.0);
  if (reveal > 0.0) {
    swarm = 1.0 - exp(-particles(p, t, phase, a, live) * (1.6 + 0.35 * live + 0.87 * max(0.0, -state.y)));
  }
  if (reveal >= 1.0) {
    light = swarm;
  } else {
    float beat = 3.2 * t + 0.7 * noise(1.3 * t);
    float idle = 1.0 - smoothstep(0.0, 0.47, reveal);
    float breath = 0.5 + 0.5 * sin(1.9 * t + 0.58 * sin(0.86 * t));
    float x = p.x / 1.32;
    float sweep = sin(4.3 * x - beat + 0.4 * sin(beat * 0.68));
    float curl = cos(8.0 * x + beat * 0.71);
    float offset = (1.0 - 0.65 * sat(x * x)) * (0.079 * sweep + 0.024 * curl) * (1.0 + 0.36 * idle);
    float2 spacing = float2(0.078, 0.088) + idle * float2(0.005 + 0.003 * breath, 0.012 + 0.009 * breath);
    float2 grid = (p - float2(0.0, offset)) / spacing;
    float row = floor(grid.y + 0.5);
    float travel = (1.74 * cos(0.61 * row + 0.38) + 0.28) * beat + 0.48 * sin(beat + 1.5 * row);
    grid.x -= travel;
    float2 cell = floor(grid + 0.5);
    float seed = fract(sin(dot(cell, float2(12.9898, 78.233))) * 43758.545);
    float2 center = (cell + float2(travel, 0.0)) * spacing + float2(0.0, offset);
    float taper = 1.0 - sat(x * x);
    float loft = idle * taper * (0.44 + 0.23 * breath + 0.12 * cos(4.0 * x - beat));
    float2 samplePoint = float2(center.x / (1.0 + idle * (0.035 + 0.037 * breath)), (center.y - idle * offset * 0.64) / (1.0 + loft));
    float3 local = blurred(samplePoint, phase, a, live);
    float energy = dot(local, float3(0.24, 0.67, 0.09));
    float tips = smoothstep(0.97, 1.4, abs(center.x));
    float luma = smoothstep(0.016, 0.25 - 0.16 * tips, energy) * (1.0 - exp(-energy * (2.65 + 2.5 * tips)));
    float outline = length(float2(x, (center.y - offset) / (0.19 + 0.34 * taper)));
    float halo = smoothstep(0.62, 1.0, fract(seed * 13.9)) * bell((outline - 1.09) * 3.6);
    luma *= 1.0 - 0.68 * idle * smoothstep(0.53, 1.28, outline);
    luma = max(luma, idle * halo * sat(2.8 * local.g + 0.12));
    float pulse = 0.5 + 0.5 * sin(1.9 * beat + 6.28 * seed);
    float2 jitter = (0.12 - 0.08 * luma) * float2(cos(beat + seed * 15.0), sin(beat + seed * 21.0));
    float order = 0.5 + 0.5 * sin(5.4 * center.x - 4.0 * center.y + 1.23 * t + 0.53 * curl);
    float shift = 0.17 * (order - 0.5) + 0.14 * (luma - 0.5) + 0.12 * (seed - 0.5);
    float progress = sat((reveal - 0.12) / 0.88);
    float stage = progress + 4.0 * progress * (1.0 - progress) * shift;
    float fold = smoothstep(0.19, 0.61, stage);
    float ink = digit(grid - cell + jitter, seed, 0.58 * px / spacing.x, fold);
    float value = ink * luma * (0.67 + 0.23 * pulse + 0.13 * seed + 0.11 * cos(4.1 * center.x - beat * 1.45 - center.y));
    float3 tint = local / max(0.01, max(local.x, max(local.y, local.z)));
    float hue = smoothstep(0.08, 0.51, stage);
    float3 bead = value * mix(float3(1.0), tint, hue) * (1.0 + 0.33 * hue + 0.29 * (1.0 - idle) * (1.0 - fold));
    float spread = smoothstep(0.31, 0.93, stage);
    float glow = bell(length((grid - cell + jitter) * float2(1.0, 1.13)) / (0.15 + 0.22 * spread));
    float3 cluster = bead * (1.0 - smoothstep(0.42, 0.82, stage)) + tint * luma * glow * fold * (1.0 - spread) * 0.23;
    float emerge = smoothstep(0.23, 0.91, stage + glow * 0.19);
    light = swarm * mix(emerge, smoothstep(0.19, 0.97, progress), 0.42);
    light += (1.0 - light) * cluster;
  }
  light = clamp(rotate(light, look.x) * look.y, 0.0, 1.0);
  return half4(half3(light), half(max(light.r, max(light.g, light.b))));
}
`;
