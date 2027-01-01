import { Canvas, Fill, Points, Shader, Skia, vec, type SkRuntimeEffect } from '@shopify/react-native-skia';
import { GlassView, isLiquidGlassAvailable } from 'expo-glass-effect';
import { useEffect, useState } from 'react';
import { AccessibilityInfo, ActivityIndicator, Pressable, StyleSheet, Text, useWindowDimensions, View, type LayoutChangeEvent } from 'react-native';
import { useDerivedValue, useFrameCallback, useSharedValue } from 'react-native-reanimated';
import type { ConsentViewProps, FaceMeshPreviewProps, Snapshot, SwarmViewProps } from '../contract';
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

const disclosure = 'While connected, that Mac knows whether your face is in view. It receives images of your face and lips while you read, and your face’s shape if you open Face preview.';

export function makeViews(engine: MockEngine) {
  function ConsentView({ promptId, theme = {}, onHeight, onApproved, style }: ConsentViewProps) {
    const { pairing } = useMockSnapshot(engine);
    const { fontScale } = useWindowDimensions();
    const prompt = pairing.prompt;
    if (!prompt || prompt.id !== promptId) return <View style={style} />;
    const k = theme.scale ?? 1;
    const text = theme.textColor ?? '#FFFFFF';
    const dim = theme.secondaryColor ?? 'rgba(235, 235, 245, 0.6)';
    const leading = theme.align === 'leading';
    const align = { textAlign: leading ? 'left' : 'center' } as const;
    const body = [align, { color: dim, fontSize: 15 * k, lineHeight: 20 * k }];
    const glass = (theme.buttonStyle ?? 'glass') === 'glass' && isLiquidGlassAvailable();
    const radius = { borderRadius: theme.cornerRadius ?? 999 };
    const label = <Text style={[styles.buttonLabel, { color: text, fontSize: 17 * k }]}>Allow Lip Reading</Text>;
    return (
      <View style={style}>
        <View
          style={[styles.consent, { alignItems: leading ? 'flex-start' : 'center', backgroundColor: theme.backgroundColor }]}
          onLayout={(e) => onHeight?.({ height: e.nativeEvent.layout.height })}
        >
          <View style={{ gap: 12, alignItems: leading ? 'flex-start' : 'center' }}>
            <Text accessibilityRole="header" numberOfLines={3} style={[align, { color: text, fontSize: 20 * k, lineHeight: 25 * k, fontWeight: '600' }]}>
              {`Connect to ${prompt.macName}?`}
            </Text>
            <Text
              allowFontScaling={false} numberOfLines={1} adjustsFontSizeToFit minimumFontScale={0.35}
              accessibilityLabel={`Code ${prompt.code.split('').join(' ')}`}
              style={[styles.code, { color: text, fontSize: Math.min(64, 40 * (1 + (fontScale - 1) * 0.5)) * k }]}
            >
              {`${prompt.code.slice(0, 3)} ${prompt.code.slice(-3)}`}
            </Text>
          </View>
          {prompt.approvedHere ? (
            <>
              <Text style={body}>Click Pair on your Mac to finish.</Text>
              <View style={{ minHeight: 44, justifyContent: 'center' }}><ActivityIndicator color="#EBEBF5" /></View>
            </>
          ) : (
            <>
              <Text style={[body, { color: theme.textColor ?? 'rgba(255, 255, 255, 0.85)' }]}>Check that this code matches the one on your Mac.</Text>
              <Text style={[align, { color: dim, fontSize: 13 * k, lineHeight: 18 * k }]}>
                {disclosure + (prompt.replacesSavedMac ? ' This replaces the Mac you paired before.' : '')}
              </Text>
              <Pressable accessibilityRole="button" onPress={() => { if (engine.approve(promptId)) onApproved?.(); }}>
                {glass
                  ? <GlassView isInteractive colorScheme="dark" style={[styles.button, radius]}>{label}</GlassView>
                  : <View style={[styles.button, radius, { backgroundColor: theme.accentColor ?? 'rgba(255, 255, 255, 0.18)' }]}>{label}</View>}
              </Pressable>
            </>
          )}
        </View>
      </View>
    );
  }

  function SwarmView(props: SwarmViewProps) {
    const snapshot = useMockSnapshot(engine);
    const { size, onLayout } = useSize();
    const [systemReduced, setSystemReduced] = useState(false);
    useEffect(() => { AccessibilityInfo.isReduceMotionEnabled().then(setSystemReduced).catch(() => {}); }, []);
    const reduced = props.reduceMotion ?? systemReduced;
    const expanded = props.expanded ?? (snapshot.link.connected && snapshot.capture.tracked);
    const live = props.live ?? snapshot.reading.phase === 'active';
    const gain = props.gain ?? 1;
    const speed = props.speed ?? 1;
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
      const sub = engine.data.addListener('onMotion', set);
      engine.data.subscribeMotion({ hz: 15 });
      return () => { sub.remove(); engine.data.unsubscribeMotion(); };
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

    const look = [((props.hue ?? 0) * Math.PI) / 180, props.intensity ?? 1];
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

  function FaceMeshPreview({ mirrored, mouthOnly, style }: FaceMeshPreviewProps) {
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

  return { ConsentView, SwarmView, FaceMeshPreview };
}

let effect: SkRuntimeEffect | null | undefined;
function swarmEffect() {
  if (effect === undefined) effect = Skia.RuntimeEffect.Make(swarmShader);
  return effect;
}

const styles = StyleSheet.create({
  consent: { position: 'absolute', left: 0, right: 0, top: 0, gap: 18 },
  code: { fontFamily: 'ui-rounded', fontWeight: '500', fontVariant: ['tabular-nums'], letterSpacing: 1.5 },
  button: { paddingHorizontal: 17, paddingVertical: 7, minWidth: 176, minHeight: 48, alignItems: 'center', justifyContent: 'center' },
  buttonLabel: { fontWeight: '600', textAlign: 'center' },
});
