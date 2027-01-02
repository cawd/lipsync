import { StyleSheet, useWindowDimensions, View, type StyleProp, type ViewStyle } from 'react-native';
import { useEnvironment, usePalette, useTypeSize } from '../state/environment';
import { controls, type Control } from '../state/model';
import { useSession, useSnapshot } from '../state/session';
import { strings } from '../strings';
import { fontSize, lineBox, theme, type FontSpec, type SymbolSpec } from '../theme';
import { PlainButton, PrimaryButton } from './Button';
import { SavedMacs } from './SavedMacs';
import { FittedLabel, Icon, Label, Spinner } from './primitives';

const c = theme.controls;

function Paired({ name, code }: { name: string; code: string }) {
  const colors = usePalette();
  const size = Math.min(64, fontSize(theme.fonts.consentCode, useTypeSize()));
  return (
    <View style={styles.paired}>
      <Label font="consentTitle" color={colors.primary} numberOfLines={3} accessibilityRole="header">{name}</Label>
      <Label
        font="consentCode" color={colors.primary} numberOfLines={1} adjustsFontSizeToFit minimumFontScale={0.35}
        accessibilityLabel={code.split('').join(' ')}
        style={{ fontSize: size, lineHeight: size * 1.2, marginVertical: 0, fontVariant: ['tabular-nums'] }}
      >
        {`${code.slice(0, 3)} ${code.slice(-3)}`}
      </Label>
    </View>
  );
}

export function Controls({ style, room }: { style?: StyleProp<ViewStyle>; room?: number }) {
  const snapshot = useSnapshot();
  const { bindings, run } = useSession();
  const { largeType } = useEnvironment();
  const render = (item: Control, i: number) => {
    switch (item.kind) {
      case 'text': return <Label key={i}>{item.text}</Label>;
      case 'spinner': return <Spinner key={i} />;
      case 'primary': return <PrimaryButton key={i} label={item.action.label} onPress={() => run(item.action.command)} />;
      case 'plain': return <PlainButton key={i} label={item.action.label} onPress={() => run(item.action.command)} />;
      case 'macs': return <SavedMacs key={i} rows={item.rows} add={item.add} room={room} />;
      case 'paired': return <Paired key={i} name={item.name} code={item.code} />;
    }
  };
  return (
    <View style={[styles.outer, style]}>
      <View style={[styles.stack, !largeType && { maxWidth: c.maxWidth }]}>{controls(snapshot, bindings.core.info.appName).map(render)}</View>
    </View>
  );
}

export function PrivacyNote({ style }: { style?: StyleProp<ViewStyle> }) {
  const window = useWindowDimensions();
  const size = useTypeSize();
  const font: FontSpec = theme.fonts.privacy;
  const spec: SymbolSpec = theme.symbols.privacy;
  const line = lineBox(font, size);
  const icon = spec.size ?? fontSize(font, size);
  return (
    <View style={[styles.privacy, style]} accessible accessibilityRole="text" accessibilityLabel={strings.messages.privacy}>
      {/* Sits beside the first line when the note wraps. */}
      <Icon name="privacy" font="privacy" style={{ marginTop: (line - icon * spec.height) / 2 }} />
      <FittedLabel font="privacy" style={{ flexShrink: 1 }} limit={window.width}>{strings.messages.privacy}</FittedLabel>
    </View>
  );
}

const styles = StyleSheet.create({
  outer: { alignSelf: 'stretch', alignItems: 'center', paddingHorizontal: c.padding },
  stack: { width: '100%', alignItems: 'center', gap: c.gap },
  paired: { alignItems: 'center', gap: 12 },
  privacy: { flexDirection: 'row', alignItems: 'flex-start', justifyContent: 'center', alignSelf: 'center', gap: theme.privacy.iconGap, paddingHorizontal: theme.privacy.padding },
});
