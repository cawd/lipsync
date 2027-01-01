import { Canvas, Fill, Shader, Skia, type SkRuntimeEffect } from '@shopify/react-native-skia';
import { memo, useEffect, useRef, useState } from 'react';
import { StyleSheet, View } from 'react-native';
import { useDerivedValue, useSharedValue, type SharedValue } from 'react-native-reanimated';
import { scheduleOnUI } from 'react-native-worklets';
import type { LightPhase } from '../gestures/readingController';
import type { Point } from '../gestures/readingGesture';
import type { FeelEvent, TouchFeel } from '../gestures/touchFeel';
import { useEnvironment, usePalette } from '../state/environment';
import { useReading, useSession } from '../state/session';
import { theme, type Palette, type Scheme } from '../theme';
import { easeOut } from './animation';
import { lightShader, stillTarget, type Frame } from './light';
import { command, createBody, step, uniforms, type Body, type Command } from './physics';

type Uniforms = ReturnType<typeof uniforms>;

const effects: Partial<Record<Scheme, SkRuntimeEffect | null>> = {};
function getEffect(palette: Palette) {
  const { scheme } = palette;
  if (effects[scheme] === undefined) effects[scheme] = Skia.RuntimeEffect.Make(lightShader(palette));
  return effects[scheme];
}

function Field({ values, palette }: { values: SharedValue<Uniforms>; palette: Palette }) {
  const source = getEffect(palette);
  return source ? <Fill><Shader source={source} uniforms={values} /></Fill> : null;
}

// ---------- Moving light ----------

interface World { id: number; body: Body; running: boolean; alive: boolean; last: number }
/** The simulation lives on the UI thread alone, so its state can change in place. */
type Scope = { lipsyncLight?: World | null };
let worlds = 0;

function toCommand(event: FeelEvent, from: LightPhase['kind'], { left, top }: Frame): Command {
  const at = (p: Point) => ({ x: p.x + left, y: p.y + top });
  switch (event.type) {
    case 'pressure': return { kind: 'pressure', value: event.value ?? -1 };
    case 'engaged': return { kind: 'engage' };
    case 'tap': return { kind: 'tap', ...at(event.point) };
    case 'phase': {
      const { phase, origin } = event;
      if (phase.kind === 'idle') return { kind: 'release' };
      if (phase.kind === 'locked') return { kind: 'lock' };
      if (from === 'holding') return { kind: 'move', ...at(phase.point), value: phase.progress };
      return { kind: 'hold', ...at(phase.point), ox: origin.x + left, oy: origin.y + top, value: phase.progress };
    }
  }
}

/** Applies commands and keeps frames coming only while something moves. */
function drive(id: number, out: SharedValue<Uniforms>, width: number, height: number, commands: Command[]) {
  'worklet';
  const scope = globalThis as Scope;
  let found = scope.lipsyncLight;
  if (!found || found.id !== id) {
    if (found) found.alive = false;
    found = { id, body: createBody(width, height), running: false, alive: true, last: 0 };
    scope.lipsyncLight = found;
  }
  const w: World = found;
  for (let i = 0; i < commands.length; i++) command(w.body, commands[i]);
  out.value = uniforms(w.body);
  if (w.running) return;
  w.running = true;
  w.last = 0;
  const tick = (now: number) => {
    if (!w.alive) return;
    const dt = w.last === 0 ? 1 / 60 : (now - w.last) / 1000;
    w.last = now;
    const moving = step(w.body, dt);
    out.value = uniforms(w.body);
    if (moving) requestAnimationFrame(tick);
    else w.running = false;
  };
  requestAnimationFrame(tick);
}

function halt(id: number) {
  'worklet';
  const scope = globalThis as Scope;
  const w = scope.lipsyncLight;
  if (!w || w.id !== id) return;
  w.alive = false;
  scope.lipsyncLight = null;
}

function useMovingLight(feel: TouchFeel, frame: Frame | null, enabled: boolean): SharedValue<Uniforms> {
  const out = useSharedValue<Uniforms>(uniforms(createBody(1, 1)));
  const world = useRef(0);
  const bounds = useRef(frame);
  bounds.current = frame;
  const ready = enabled && frame !== null;
  const width = frame?.width ?? 0;
  const height = frame?.height ?? 0;

  useEffect(() => {
    if (!ready) return;
    const start = bounds.current!;
    const { phase, origin, pressure } = feel.state;
    let from = phase.kind;
    const id = ++worlds;
    world.current = id;
    scheduleOnUI(drive, id, out, start.width, start.height, [
      toCommand({ type: 'phase', phase, origin }, 'idle', start),
      { kind: 'pressure', value: pressure ?? -1 },
    ]);
    // Listen directly, so the light answers a touch without waiting for a render.
    const stop = feel.subscribe((event) => {
      const next = toCommand(event, from, bounds.current!);
      if (event.type === 'phase') from = event.phase.kind;
      scheduleOnUI(drive, id, out, start.width, start.height, [next]);
    });
    return () => {
      stop();
      scheduleOnUI(halt, id);
    };
  }, [ready, feel]);

  useEffect(() => {
    if (ready) scheduleOnUI(drive, world.current, out, width, height, [{ kind: 'resize', x: width, y: height }]);
  }, [ready, width, height]);

  return out;
}

// ---------- Still light ----------

const calm = { stretch: [0, 0], trail: [0, 0, 0], ring: [0, 0, 0, 0] };

function useStillLayer(reach: number) {
  return { x: useSharedValue(theme.light.rest.x), y: useSharedValue(theme.light.rest.y), reach, fade: useSharedValue(0) };
}

function StillField({ layer, width, height, palette, depth }: {
  layer: ReturnType<typeof useStillLayer>; width: number; height: number; palette: Palette; depth?: SharedValue<number>;
}) {
  const { x, y, reach, fade } = layer;
  const core = (theme.feel.core.light + theme.feel.core.firm) / 2;
  const values = useDerivedValue<Uniforms>(() => ({
    ...calm,
    size: [width, height],
    center: [x.value, y.value],
    halo: [x.value, y.value],
    reach,
    fade: fade.value,
    touch: [x.value * width, y.value * height, core, depth ? 1 : 0],
    depth: depth ? depth.value : 0,
  }));
  return <Field values={values} palette={palette} />;
}

/** Under Reduce Motion the light keeps one size and only its strength follows the press. */
function StillLight({ phase, frame, palette, depth }: { phase: LightPhase; frame: Frame; palette: Palette; depth: SharedValue<number> }) {
  const contact = useStillLayer(theme.light.contact);
  const settled = useStillLayer(1);
  const previous = useRef<LightPhase['kind']>('idle');
  useEffect(() => {
    const target = stillTarget(phase, frame);
    const layer = phase.kind === 'locked' ? settled : contact;
    if (target) {
      layer.x.value = target.center.x;
      layer.y.value = target.center.y;
    }
    if (previous.current === phase.kind) return;
    previous.current = phase.kind;
    contact.fade.value = easeOut(phase.kind === 'holding' ? 1 : 0, theme.light.timing.crossfade);
    settled.fade.value = easeOut(phase.kind === 'locked' ? 1 : 0, theme.light.timing.crossfade);
  }, [phase, frame.width, frame.height]);
  return (
    <>
      <StillField layer={contact} width={frame.width} height={frame.height} palette={palette} depth={depth} />
      <StillField layer={settled} width={frame.width} height={frame.height} palette={palette} />
    </>
  );
}

function useStillDepth(feel: TouchFeel, enabled: boolean): SharedValue<number> {
  const depth = useSharedValue(0.5);
  useEffect(() => {
    if (!enabled) return;
    return feel.subscribe((event) => {
      if (event.type === 'pressure') depth.value = event.value ?? 0.5;
    });
  }, [enabled, feel]);
  return depth;
}

function Still({ frame, palette, depth }: { frame: Frame; palette: Palette; depth: SharedValue<number> }) {
  const { phase } = useReading();
  return (
    <Canvas style={StyleSheet.absoluteFill}>
      <StillLight phase={phase} frame={frame} palette={palette} depth={depth} />
    </Canvas>
  );
}

/** The background light. It continues under the status bar and home indicator. */
export const ReadingLight = memo(function ReadingLight({ left, top }: { left: number; top: number }) {
  const { feel } = useSession();
  const { reduceMotion } = useEnvironment();
  const palette = usePalette();
  const [size, setSize] = useState<{ width: number; height: number } | null>(null);
  const frame = size && { ...size, left, top };
  const moving = useMovingLight(feel, frame, !reduceMotion);
  const depth = useStillDepth(feel, reduceMotion);
  return (
    <View
      testID="reading-light"
      style={[StyleSheet.absoluteFill, { backgroundColor: palette.background }]}
      pointerEvents="none"
      accessibilityElementsHidden
      importantForAccessibility="no-hide-descendants"
      onLayout={({ nativeEvent: { layout } }) => setSize({ width: layout.width, height: layout.height })}
    >
      {/* Context doesn't reach inside the canvas. */}
      {frame && (reduceMotion
        ? <Still frame={frame} palette={palette} depth={depth} />
        : <Canvas style={StyleSheet.absoluteFill}><Field values={moving} palette={palette} /></Canvas>)}
    </View>
  );
});
