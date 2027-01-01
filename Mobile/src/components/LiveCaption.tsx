import { MaskedView } from '@expo/ui/community/masked-view';
import { LinearGradient } from 'expo-linear-gradient';
import { memo, useMemo } from 'react';
import { StyleSheet, View, type StyleProp, type ViewStyle } from 'react-native';
import Animated, { useAnimatedStyle } from 'react-native-reanimated';
import { easeOut, useFollow } from '../motion/animation';
import { useEnvironment } from '../state/environment';
import { tail } from '../state/longText';
import { useCaption } from '../state/session';
import { theme } from '../theme';
import { hidden, Label } from './primitives';

const c = theme.caption;
const fadeIn = (to: number) => easeOut(to, theme.motion.caption);

const styles = StyleSheet.create({
  fill: { flex: 1 },
  box: { flex: 1, overflow: 'hidden', justifyContent: 'flex-end' },
  content: { flexGrow: 1, flexShrink: 0, paddingHorizontal: c.paddingHorizontal, paddingVertical: c.paddingVertical },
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
  // More than fits on screen, at a steady layout cost.
  const shown = useMemo(() => tail(text, c.minBytes, c.maxBytes), [text]);
  const empty = text === '';
  const opacity = useFollow(empty ? 0 : 1, fadeIn, reduceMotion);
  const fade = useAnimatedStyle(() => ({ opacity: opacity.value }));

  return (
    <View
      testID="caption"
      style={[styles.fill, style]}
      pointerEvents="none"
      accessible={!empty}
      accessibilityRole="text"
      accessibilityLabel={empty ? undefined : shown}
      {...(empty ? hidden : null)}
    >
      <MaskedView style={styles.fill} maskElement={mask}>
        {/* Anchored at the bottom, so text that outgrows the box overflows upward. */}
        <Animated.View style={[styles.box, fade]}>
          <View style={[styles.content, { justifyContent: centered ? 'center' : 'flex-start' }]}>
            <Label font="caption" color={theme.colors.caption}>{shown}</Label>
          </View>
        </Animated.View>
      </MaskedView>
    </View>
  );
});
