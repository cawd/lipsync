import { useState } from 'react';
import { Pressable, StyleSheet, View, type StyleProp, type ViewStyle } from 'react-native';
import Animated, { useAnimatedStyle } from 'react-native-reanimated';
import type { TouchMode } from '../gestures/readingGesture';
import { smooth, useFollow } from '../motion/animation';
import { useEnvironment, usePalette } from '../state/environment';
import { guideNotice, guideTitle } from '../state/model';
import { useReading, useSession, useSnapshot } from '../state/session';
import { strings } from '../strings';
import { capped, theme } from '../theme';
import { hidden, Icon, Label } from './primitives';

const g = theme.guide;
const glide = (to: number) => smooth(to, theme.motion.guide);

/** If the thumb lands on the hint, lift it clear once. */
export function shouldRaise(touchY: number, availableHeight: number): boolean {
  return availableHeight > 0 && touchY > availableHeight - g.raiseZone;
}

export function ReadingGuide({ availableHeight = 0, style }: { availableHeight?: number; style?: StyleProp<ViewStyle> }) {
  const snapshot = useSnapshot();
  const { mode, phase } = useReading();
  const { reading } = useSession();
  const { reduceMotion, voiceOver } = useEnvironment();
  const colors = usePalette();

  // Decide once per hold and keep that position through the swipe, so the hint never chases a finger.
  const [hold, setHold] = useState<{ mode: TouchMode; raised: boolean }>({ mode: 'disabled', raised: false });
  let raised = hold.raised;
  if (hold.mode !== mode) {
    raised = mode === 'holding' && phase.kind === 'holding' && shouldRaise(phase.point.y, availableHeight);
    setHold({ mode, raised });
  }
  const lift = useFollow(raised ? capped(g.raise, availableHeight) : 0, glide, reduceMotion);
  const position = useAnimatedStyle(() => ({ marginBottom: lift.value }));

  const title = guideTitle(snapshot, mode);
  const notice = guideNotice(snapshot, mode);
  const progress = phase.kind === 'holding' && !reduceMotion ? phase.progress : 0;
  const actionable = mode === 'idle' || mode === 'locked';
  const a11y = strings.accessibility;

  return (
    <Animated.View style={[style, position]} pointerEvents={voiceOver ? 'box-none' : 'none'}>
      <Pressable
        testID="guide"
        style={styles.outer}
        onPress={actionable ? reading.toggleHandsFree : undefined}
        accessible
        accessibilityRole={actionable ? 'button' : 'text'}
        accessibilityLabel={mode === 'idle' ? a11y.startReading : mode === 'locked' ? a11y.stopReading : title}
        accessibilityHint={mode === 'idle' ? notice ?? undefined : undefined}
        onAccessibilityTap={actionable ? reading.toggleHandsFree : undefined}
      >
        <View style={styles.stack}>
          <View style={styles.icon} {...hidden}>
            {mode === 'holding' && <Icon name="slideUp" font="guideIcon" color={colors.primary} style={{ transform: [{ translateY: -g.iconLift * progress }] }} />}
            {mode === 'locked' && <Icon name="locked" font="guideIcon" color={colors.primary} />}
          </View>
          <Label font="guide" color={mode === 'idle' ? colors.guideIdle : colors.guideActive}>{title}</Label>
          {notice && <Label font="notice" numberOfLines={g.noticeLines}>{notice}</Label>}
        </View>
      </Pressable>
    </Animated.View>
  );
}

const styles = StyleSheet.create({
  outer: { alignSelf: 'center', maxWidth: '100%', paddingHorizontal: g.paddingHorizontal, paddingVertical: g.paddingVertical },
  stack: { minHeight: g.minHeight, gap: g.gap, alignItems: 'center', justifyContent: 'center' },
  icon: { height: g.iconHeight, alignItems: 'center', justifyContent: 'center' },
});
