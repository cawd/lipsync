import { GlassView, isLiquidGlassAvailable } from 'expo-glass-effect';
import { useState } from 'react';
import { Pressable, StyleSheet, View } from 'react-native';
import { usePalette, useTypeSize } from '../state/environment';
import { lineBox, theme } from '../theme';
import { Label } from './primitives';

const b = theme.button;
const liquidGlass = isLiquidGlassAvailable();

export function PrimaryButton({ label, onPress }: { label: string; onPress: () => void }) {
  const size = useTypeSize();
  const colors = usePalette();
  const glass = colors.buttonGlass && liquidGlass;
  const [height, setHeight] = useState<number | null>(null);
  // A capsule: half the height, which grows when the label wraps.
  const shape = [styles.shape, { borderRadius: b.radius ?? (height ?? Math.max(b.minHeight, lineBox(theme.fonts.button, size)) + 2 * b.paddingVertical) / 2 }];
  const content = (
    <View style={styles.content}>
      <Label font="button" color={colors.buttonText}>{label}</Label>
    </View>
  );
  return (
    <Pressable
      accessibilityRole="button"
      accessibilityLabel={label}
      onPress={onPress}
      onLayout={({ nativeEvent }) => setHeight(nativeEvent.layout.height)}
      style={({ pressed }) => [styles.outer, pressed && !glass && { opacity: b.pressedOpacity }]}
    >
      {glass ? (
        <GlassView isInteractive glassEffectStyle="regular" colorScheme={colors.scheme} tintColor={colors.buttonGlassTint} style={shape}>{content}</GlassView>
      ) : (
        <View style={[shape, { backgroundColor: colors.buttonFill }]}>{content}</View>
      )}
    </Pressable>
  );
}

export function PlainButton({ label, onPress }: { label: string; onPress: () => void }) {
  return (
    <Pressable accessibilityRole="button" accessibilityLabel={label} onPress={onPress} style={({ pressed }) => [styles.plain, pressed && { opacity: b.plainPressedOpacity }]}>
      <Label>{label}</Label>
    </Pressable>
  );
}

const styles = StyleSheet.create({
  outer: { maxWidth: '100%' },
  shape: { paddingHorizontal: b.paddingHorizontal + b.innerPadding, paddingVertical: b.paddingVertical },
  content: { minWidth: b.minWidth, minHeight: b.minHeight, alignItems: 'center', justifyContent: 'center' },
  plain: { minHeight: theme.controls.minTouch, justifyContent: 'center', maxWidth: '100%' },
});
