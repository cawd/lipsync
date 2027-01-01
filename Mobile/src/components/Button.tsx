import { GlassView, isLiquidGlassAvailable } from 'expo-glass-effect';
import { Pressable, StyleSheet, View } from 'react-native';
import { theme } from '../theme';
import { Label } from './primitives';

const b = theme.button;
const glass = b.style === 'glass' && isLiquidGlassAvailable();

export function PrimaryButton({ label, onPress }: { label: string; onPress: () => void }) {
  const content = (
    <View style={styles.content}>
      <Label font="button" color={theme.colors.buttonText}>{label}</Label>
    </View>
  );
  return (
    <Pressable accessibilityRole="button" accessibilityLabel={label} onPress={onPress} style={({ pressed }) => [styles.outer, pressed && !glass && { opacity: b.pressedOpacity }]}>
      {glass ? (
        <GlassView isInteractive glassEffectStyle="regular" colorScheme="dark" tintColor={theme.colors.buttonGlassTint} style={styles.shape}>{content}</GlassView>
      ) : (
        <View style={[styles.shape, { backgroundColor: theme.colors.buttonFill }]}>{content}</View>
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
  shape: { paddingHorizontal: b.paddingHorizontal + b.innerPadding, paddingVertical: b.paddingVertical, borderRadius: b.radius },
  content: { minWidth: b.minWidth, minHeight: b.minHeight, alignItems: 'center', justifyContent: 'center' },
  plain: { minHeight: theme.controls.minTouch, justifyContent: 'center', maxWidth: '100%' },
});
