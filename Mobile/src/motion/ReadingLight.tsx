import { Canvas, Fill, Shader, Skia, type SkRuntimeEffect } from '@shopify/react-native-skia';
import { memo, useEffect, useRef, useState } from 'react';
import { StyleSheet, View } from 'react-native';
import { cancelAnimation, useDerivedValue, useSharedValue, type SharedValue } from 'react-native-reanimated';
import type { LightPhase } from '../gestures/readingController';
import { useEnvironment } from '../state/environment';
import { useReading } from '../state/session';
import { theme } from '../theme';
import { easeOut, smooth } from './animation';
import { lightShader, lightTarget, stillTarget, type Curve, type Frame } from './light';

let effect: SkRuntimeEffect | null | undefined;
const getEffect = () => (effect === undefined ? (effect = Skia.RuntimeEffect.Make(lightShader())) : effect);

interface Layer { x: SharedValue<number>; y: SharedValue<number>; reach: SharedValue<number>; fade: SharedValue<number> }

function useLayer(reach: number, fade: number): Layer {
  return {
    x: useSharedValue(theme.light.rest.x),
    y: useSharedValue(theme.light.rest.y),
    reach: useSharedValue(reach),
    fade: useSharedValue(fade),
  };
}

function Field({ layer, width, height }: { layer: Layer; width: number; height: number }) {
  const { x, y, reach, fade } = layer;
  const uniforms = useDerivedValue(() => ({ size: [width, height], center: [x.value, y.value], reach: reach.value, fade: fade.value }));
  const source = getEffect();
  return source ? <Fill><Shader source={source} uniforms={uniforms} /></Fill> : null;
}

function move(value: SharedValue<number>, to: number, curve: Curve) {
  if (curve.kind === 'smooth') value.value = smooth(to, curve.ms);
  else if (curve.kind === 'easeOut') value.value = easeOut(to, curve.ms);
  else {
    cancelAnimation(value);
    value.value = to;
  }
}

function MovingLight({ phase, frame }: { phase: LightPhase; frame: Frame }) {
  const layer = useLayer(0, 1);
  const previous = useRef(phase.kind);
  const bounds = useRef(frame);
  bounds.current = frame;
  useEffect(() => {
    const target = lightTarget(previous.current, phase, bounds.current);
    previous.current = phase.kind;
    if (target.center) {
      move(layer.x, target.center.x, target.curve);
      move(layer.y, target.center.y, target.curve);
    }
    move(layer.reach, target.reach, target.curve);
  }, [phase]);
  return <Field layer={layer} width={frame.width} height={frame.height} />;
}

function StillLight({ phase, frame }: { phase: LightPhase; frame: Frame }) {
  const contact = useLayer(theme.light.contact, 0);
  const settled = useLayer(1, 0);
  const previous = useRef(phase.kind);
  useEffect(() => {
    const target = stillTarget(phase, frame);
    const layer = phase.kind === 'locked' ? settled : contact;
    if (target?.center) {
      layer.x.value = target.center.x;
      layer.y.value = target.center.y;
    }
    if (previous.current === phase.kind && contact.fade.value + settled.fade.value > 0) return;
    previous.current = phase.kind;
    contact.fade.value = easeOut(phase.kind === 'holding' ? 1 : 0, theme.light.timing.crossfade);
    settled.fade.value = easeOut(phase.kind === 'locked' ? 1 : 0, theme.light.timing.crossfade);
  }, [phase, frame.width, frame.height]);
  return (
    <>
      <Field layer={contact} width={frame.width} height={frame.height} />
      <Field layer={settled} width={frame.width} height={frame.height} />
    </>
  );
}

/** The background light. It continues under the status bar and home indicator. */
export const ReadingLight = memo(function ReadingLight({ left, top }: { left: number; top: number }) {
  const { phase } = useReading();
  const { reduceMotion } = useEnvironment();
  const [size, setSize] = useState<{ width: number; height: number } | null>(null);
  const frame = size && { ...size, left, top };
  return (
    <View
      testID="reading-light"
      style={[StyleSheet.absoluteFill, { backgroundColor: theme.colors.background }]}
      pointerEvents="none"
      accessibilityElementsHidden
      importantForAccessibility="no-hide-descendants"
      onLayout={({ nativeEvent: { layout } }) => setSize({ width: layout.width, height: layout.height })}
    >
      {frame && (
        <Canvas style={StyleSheet.absoluteFill}>
          {reduceMotion ? <StillLight phase={phase} frame={frame} /> : <MovingLight phase={phase} frame={frame} />}
        </Canvas>
      )}
    </View>
  );
});
