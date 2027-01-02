import { memo, useEffect, useRef, useState, type ReactNode } from 'react';
import { StyleSheet, View, type StyleProp, type ViewStyle } from 'react-native';
import Animated, { useAnimatedStyle, useSharedValue } from 'react-native-reanimated';
import { smooth } from '../motion/animation';
import { useEnvironment } from '../state/environment';
import { useSession } from '../state/session';
import { theme } from '../theme';
import { hidden } from './primitives';

const a = theme.artwork;

export function artworkFrame(width: number, height: number, centerY?: number) {
  const side = Math.max(0, Math.min(width * a.widthRatio, height * a.heightRatio, a.maxSide));
  const y = Math.min(centerY ?? height / 2, height - side * a.bottomClearance);
  return { left: width / 2 - side, top: y - side / 2, width: 2 * side, height: side };
}

const Swarm = memo(function Swarm({ expanded, live, reduceMotion, onLight }: { expanded: boolean; live: boolean; reduceMotion: boolean; onLight: boolean }) {
  const { bindings: { SwarmView } } = useSession();
  return <SwarmView {...a.swarm} {...(onLight ? { onLight } : null)} expanded={expanded} live={live} reduceMotion={reduceMotion} style={StyleSheet.absoluteFill} />;
});

interface Props { expanded: boolean; live: boolean; centerY?: number; style?: StyleProp<ViewStyle>; children?: ReactNode }

/** Places the swarm. Keep it mounted through pairing and tracking changes. */
export function Artwork({ expanded, live, centerY, style, children }: Props) {
  const { reduceMotion, scheme } = useEnvironment();
  const [box, setBox] = useState<{ width: number; height: number } | null>(null);
  const top = useSharedValue(0);
  const left = useSharedValue(0);
  const width = useSharedValue(0);
  const height = useSharedValue(0);
  const last = useRef<number | null>(null);

  useEffect(() => {
    if (!box) return;
    const frame = artworkFrame(box.width, box.height, centerY);
    const animate = !reduceMotion && last.current !== null && last.current !== box.height;
    last.current = box.height;
    const set = (to: number) => (animate ? smooth(to, theme.motion.artwork) : to);
    top.value = set(frame.top);
    left.value = set(frame.left);
    width.value = set(frame.width);
    height.value = set(frame.height);
  }, [box, centerY, reduceMotion]);

  const placement = useAnimatedStyle(() => ({ top: top.value, left: left.value, width: width.value, height: height.value }));

  return (
    <View
      style={style}
      pointerEvents="box-none"
      onLayout={({ nativeEvent: { layout } }) =>
        setBox((old) => (old && old.width === layout.width && old.height === layout.height ? old : { width: layout.width, height: layout.height }))}
    >
      <Animated.View testID="artwork" style={[styles.swarm, placement]} pointerEvents="none" {...hidden}>
        <Swarm expanded={expanded} live={live} reduceMotion={reduceMotion} onLight={scheme === 'light'} />
      </Animated.View>
      {children}
    </View>
  );
}

const styles = StyleSheet.create({
  // Native motion moves the swarm the opposite way to the face. Mirroring the
  // drawn view flips that on screen only and leaves the motion data alone.
  // Script sees motion only during a reading, so it can't negate it through `drive`.
  swarm: { position: 'absolute', transform: [{ scaleX: -1 }] },
});
