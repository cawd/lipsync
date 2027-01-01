import { Canvas, Fill, Points, Shader, Skia, vec, type SkRuntimeEffect } from '@shopify/react-native-skia';
import { useEffect, useState } from 'react';
import { AccessibilityInfo, StyleSheet, View, type LayoutChangeEvent } from 'react-native';
import { useDerivedValue, useFrameCallback, useSharedValue } from 'react-native-reanimated';
import type { FaceMeshPreviewProps, Snapshot, SwarmViewProps } from '../contract';
import type { MockEngine } from './engine';
import { swarmShader } from './swarmShader';

function useMockSnapshot(engine: MockEngine): Snapshot {
  const [snapshot, setSnapshot] = useState(engine.core.getSnapshot);
  useEffect(() => {
    setSnapshot(engine.core.getSnapshot());
    const sub = engine.core.addListener('onSnapshot', setSnapshot);
    return () => sub.remove();
  }, [engine]);
  return snapshot;
}

function useSize() {
  const [size, setSize] = useState({ width: 0, height: 0 });
  const onLayout = (e: LayoutChangeEvent) => {
    const { width, height } = e.nativeEvent.layout;
    setSize((old) => (old.width === width && old.height === height ? old : { width, height }));
  };
  return { size, onLayout };
}

export function makeViews(engine: MockEngine) {
  function SwarmView(props: SwarmViewProps) {
    const snapshot = useMockSnapshot(engine);
    const { size, onLayout } = useSize();
    const [systemReduced, setSystemReduced] = useState(false);
    useEffect(() => { AccessibilityInfo.isReduceMotionEnabled().then(setSystemReduced).catch(() => {}); }, []);
    const reduced = props.reduceMotion ?? systemReduced;
    const expanded = props.expanded ?? (snapshot.link.connected && snapshot.capture.tracked);
    const live = props.live ?? snapshot.reading.phase === 'active';
    const gain = Math.min(3, Math.max(0, props.gain ?? 1));
    const speed = Math.min(4, Math.max(0, props.speed ?? 1));
    const step = 1000 / Math.min(60, Math.max(15, props.fps ?? 30));

    const target = useSharedValue([0, 0, 0, 0]);
    const goal = useSharedValue(expanded ? 1 : 0);
    const current = useSharedValue([0, 0, 0, 0]);
    const clock = useSharedValue([0, expanded ? 1 : 0, 0]); // time, reveal, pending ms

    const drive = props.drive;
    useEffect(() => {
      goal.value = expanded ? 1 : 0;
      const set = (m: { activity: number; opening: number; lateral: number }) => {
        target.value = expanded ? [m.activity * gain, live ? 1 : 0, m.opening * gain, m.lateral * gain] : [0, 0, 0, 0];
      };
      if (drive) { set(drive); return; }
      set({ activity: 0, opening: 0, lateral: 0 });
      if (!expanded || !live) return;
      const sub = engine.watchMotion(set);
      return () => sub.remove();
    }, [expanded, live, gain, drive?.activity, drive?.opening, drive?.lateral]);

    const frame = useFrameCallback((info) => {
      const [time, reveal, pending] = clock.value;
      const elapsed = pending + (info.timeSincePreviousFrame ?? 0);
      if (elapsed < step - 2) { clock.value = [time, reveal, elapsed]; return; }
      const dt = Math.min(0.08, elapsed / 1000);
      const to = goal.value;
      const next = to > reveal ? Math.min(1, reveal + dt / 1.26) : Math.max(0, reveal - dt / 1.04);
      const c = current.value;
      const g = target.value;
      const rates = [0.05, 0.14, 0.075, 0.075];
      const n = c.map((v, i) => v + (g[i] - v) * (1 - Math.exp(-dt / rates[i])));
      current.value = n;
      clock.value = [time + dt * speed * (0.53 + 0.92 * n[0]), next, 0];
    }, !reduced);
    useEffect(() => { frame.setActive(!reduced); }, [reduced]);

    const look = [((props.hue ?? 0) * Math.PI) / 180, Math.min(3, Math.max(0, props.intensity ?? 1))];
    const uniforms = useDerivedValue(() => {
      if (reduced) {
        const g = target.value;
        return { size: [size.width, size.height], state: [0, -Math.max(g[0], g[2] * 0.65), 0, goal.value], pose: [0, 0], look };
      }
      const c = current.value;
      return { size: [size.width, size.height], state: [clock.value[0], c[0], c[1], clock.value[1]], pose: [c[2], c[3]], look };
    });

    const effect = swarmEffect();
    return (
      <View style={props.style} onLayout={onLayout} pointerEvents="none" testID="mock-swarm">
        {effect && size.width > 0 && (
          <Canvas style={StyleSheet.absoluteFill}><Fill><Shader source={effect} uniforms={uniforms} /></Fill></Canvas>
        )}
      </View>
    );
  }

  function FaceMeshPreview({ mirrored = true, mouthOnly, style }: FaceMeshPreviewProps) {
    const snapshot = useMockSnapshot(engine);
    const { size, onLayout } = useSize();
    const mesh = snapshot.capture.tracked ? engine.data.getMesh() : null;
    const points = [];
    if (mesh) {
      const zoom = Math.min(size.width, size.height) / (mouthOnly ? 0.08 : 0.2);
      for (let i = 0; i < mesh.vertices.length; i += 3) {
        const x = mesh.vertices[i] * (mirrored ? -1 : 1);
        const y = mesh.vertices[i + 1] + (mouthOnly ? 0.04 : 0);
        points.push(vec(size.width / 2 + x * zoom, size.height / 2 - y * zoom));
      }
    }
    return (
      <View style={style} onLayout={onLayout} pointerEvents="none">
        <Canvas style={StyleSheet.absoluteFill}>
          <Points points={points} mode="points" color="#8FB8FF" strokeWidth={2} strokeCap="round" />
        </Canvas>
      </View>
    );
  }

  return { SwarmView, FaceMeshPreview };
}

let effect: SkRuntimeEffect | null | undefined;
function swarmEffect() {
  if (effect === undefined) effect = Skia.RuntimeEffect.Make(swarmShader);
  return effect;
}
