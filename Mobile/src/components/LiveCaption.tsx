import { MaskedView } from '@expo/ui/community/masked-view';
import { LinearGradient } from 'expo-linear-gradient';
import { memo, useMemo, useState } from 'react';
import { StyleSheet, View, type StyleProp, type ViewStyle } from 'react-native';
import Animated, { useAnimatedStyle } from 'react-native-reanimated';
import { easeOut, useFollow } from '../motion/animation';
import { useEnvironment, usePalette } from '../state/environment';
import { tail } from '../state/longText';
import { useCaption } from '../state/session';
import { theme } from '../theme';
import { hidden, Label } from './primitives';

const c = theme.caption;
const fadeIn = (to: number) => easeOut(to, theme.motion.caption);

const styles = StyleSheet.create({
  fill: { flex: 1 },
  text: { flexShrink: 0 },
  box: { flex: 1, overflow: 'hidden' },
  // Absolutely placed, because Yoga caps the height of text measured inside a fixed box.
  content: { position: 'absolute', left: 0, right: 0, bottom: 0, paddingHorizontal: c.paddingHorizontal, paddingVertical: c.paddingVertical },
});

const mask = (
  <View style={styles.fill}>
    <LinearGradient colors={['rgba(0,0,0,0)', '#000000']} style={{ height: c.fade }} />
    <View style={[styles.fill, { backgroundColor: '#000000' }]} />
  </View>
);

/**
 * The reader revises a full draft at a time. Keep the start just below
 * the wave for short phrases and follow the latest line as they grow.
 */
export const LiveCaption = memo(function LiveCaption({ centered = false, style }: { centered?: boolean; style?: StyleProp<ViewStyle> }) {
  const { text } = useCaption();
  const { reduceMotion } = useEnvironment();
  const colors = usePalette();
  // More than fits on screen, at a steady layout cost.
  const shown = useMemo(() => tail(text, c.minBytes, c.maxBytes), [text]);
  const empty = text === '';
  const [height, setHeight] = useState(0);
  const opacity = useFollow(empty ? 0 : 1, fadeIn, reduceMotion);
  const fade = useAnimatedStyle(() => ({ opacity: opacity.value }));

  return (
    <View
      testID="caption"
      style={[styles.fill, style]}
      pointerEvents="none"
      onLayout={({ nativeEvent }) => setHeight(nativeEvent.layout.height)}
      accessible={!empty}
      accessibilityRole="text"
      accessibilityLabel={empty ? undefined : shown}
      {...(empty ? hidden : null)}
    >
      <MaskedView style={styles.fill} maskElement={mask}>
        {/* Anchored at the bottom, so text that outgrows the box overflows upward. */}
        <Animated.View style={[styles.box, fade]}>
          <View style={[styles.content, { minHeight: height, justifyContent: centered ? 'center' : 'flex-start' }]}>
            <Label font="caption" color={colors.caption} style={styles.text}>{shown}</Label>
          </View>
        </Animated.View>
      </MaskedView>
    </View>
  );
});
