import { useEffect, useRef, useState } from 'react';
import { StyleSheet, useWindowDimensions, View, type StyleProp, type ViewStyle } from 'react-native';
import Animated, { useAnimatedStyle, useSharedValue } from 'react-native-reanimated';
import { easeInOut } from '../motion/animation';
import { useEnvironment, usePalette, useTypeSize } from '../state/environment';
import { header } from '../state/model';
import { useReading, useSession, useSnapshot } from '../state/session';
import { fontSize, theme, type SymbolSpec } from '../theme';
import { NativeMenu } from './NativeMenu';
import { hidden, Icon, Label } from './primitives';

export function ConnectionHeader({ style }: { style?: StyleProp<ViewStyle> }) {
  const snapshot = useSnapshot();
  const { mode } = useReading();
  const { run } = useSession();
  const { reduceMotion } = useEnvironment();
  const model = header(snapshot, mode);
  const window = useWindowDimensions();
  const [available, setAvailable] = useState<number | null>(null);
  // Content hosted in a native menu only honors a numeric width limit.
  const maxWidth = Math.max(0, (available ?? window.width) - 2 * theme.status.outerPadding);
  const colors = usePalette();
  const color = model.emphasized ? colors.primary : colors.secondary;

  const opacity = useSharedValue(1);
  const key = `${snapshot.pairing.canResumeSavedMac}:${snapshot.pairing.waitingForSavedMac}`;
  const last = useRef(key);
  useEffect(() => {
    if (last.current === key) return;
    last.current = key;
    if (reduceMotion) return;
    opacity.value = 0;
    opacity.value = easeInOut(1, theme.motion.status);
  }, [key, reduceMotion]);
  const fade = useAnimatedStyle(() => ({ opacity: opacity.value }));

  const connect = model.kind === 'connect';
  const gap = connect ? s.connectIconGap : s.iconGap;

  // Text measured inside a native menu can report a spurious second line and
  // end up above the icons. Measure it outside the menu and fix its width.
  const typeSize = useTypeSize();
  const mac: SymbolSpec = theme.symbols.mac;
  const iconWidth = model.icon ? (mac.size ?? fontSize(theme.fonts.status, typeSize)) * mac.width + gap : 0;
  const room = Math.max(0, maxWidth - 2 * s.innerPadding - iconWidth);
  const measureKey = `${model.title}|${room}|${typeSize}`;
  const [measured, setMeasured] = useState<{ key: string; width: number; lines: number } | null>(null);
  const fit = measured?.key === measureKey ? measured : null;

  const label = (
    <View style={[styles.label, { maxWidth }]} collapsable={false}>
      <View style={[styles.row, { gap }]}>
        {model.icon && <Icon name="mac" font="status" color={color} />}
        <Label
          font="status" color={color}
          numberOfLines={fit?.lines === 1 ? 1 : undefined}
          style={fit ? { width: fit.width } : styles.text}
        >
          {model.title}
        </Label>
      </View>
      {model.kind === 'menu' && (
        <View style={styles.chevron}><Icon name="menu" /></View>
      )}
    </View>
  );

  return (
    <View
      style={[styles.outer, style]}
      pointerEvents={model.kind === 'label' ? 'none' : 'box-none'}
      onLayout={({ nativeEvent }) => setAvailable(nativeEvent.layout.width)}
    >
      {model.kind !== 'none' && (
        <View style={[styles.measure, { width: Math.max(0, room - slack) }]} pointerEvents="none" {...hidden}>
          <Label
            key={measureKey}
            testID="status-measure"
            font="status"
            onTextLayout={({ nativeEvent: { lines } }) => {
              if (!lines?.length) return;
              const width = Math.min(room, Math.ceil(Math.max(...lines.map((l) => l.width))) + slack);
              setMeasured({ key: measureKey, width, lines: lines.length });
            }}
          >
            {model.title}
          </Label>
        </View>
      )}
      <Animated.View style={[styles.inner, fade]}>
        {model.kind === 'none' ? null : model.kind === 'label' ? (
          <View accessible accessibilityRole="text" accessibilityLabel={model.accessibilityLabel} testID="status">{label}</View>
        ) : (
          <View
            // A fresh view per kind, so no accessibility traits carry over.
            key={model.kind}
            testID="status"
            {...(connect ? {
              accessible: true,
              accessibilityRole: 'button' as const,
              accessibilityLabel: model.accessibilityLabel,
              onAccessibilityTap: () => run('resume'),
              accessibilityActions: model.actions.map((a) => ({ name: a.command, label: a.label })),
              onAccessibilityAction: ({ nativeEvent }: { nativeEvent: { actionName: string } }) => {
                const action = model.actions.find((a) => a.command === nativeEvent.actionName);
                if (action) run(action.command);
              },
            } : null)}
          >
            <NativeMenu
              actions={model.actions}
              onSelect={run}
              onPress={connect ? () => run('resume') : undefined}
              label={model.accessibilityLabel}
              hint={model.accessibilityHint}
            >
              {label}
            </NativeMenu>
          </View>
        )}
      </Animated.View>
    </View>
  );
}

const s = theme.status;
const slack = 2;
const styles = StyleSheet.create({
  outer: { alignSelf: 'stretch', alignItems: 'center', paddingHorizontal: s.outerPadding },
  inner: { maxWidth: '100%', minHeight: s.minHeight, justifyContent: 'center' },
  label: { minHeight: s.minHeight, paddingHorizontal: s.innerPadding, justifyContent: 'center' },
  row: { flexDirection: 'row', alignItems: 'center', justifyContent: 'center' },
  text: { flexShrink: 1 },
  measure: { position: 'absolute', top: 0, left: 0, opacity: 0, alignItems: 'flex-start' },
  chevron: { position: 'absolute', right: s.chevronInset, top: 0, bottom: 0, justifyContent: 'center' },
});
