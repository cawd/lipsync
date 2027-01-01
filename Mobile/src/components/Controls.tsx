import { useCallback, useState } from 'react';
import { StyleSheet, useWindowDimensions, View, type StyleProp, type ViewStyle } from 'react-native';
import { useEnvironment, useTypeSize } from '../state/environment';
import { controls, type Action, type Control } from '../state/model';
import { useSession, useSnapshot } from '../state/session';
import { strings } from '../strings';
import { fontSize, lineBox, theme, type FontSpec, type SymbolSpec } from '../theme';
import { PlainButton, PrimaryButton } from './Button';
import { FittedLabel, Icon, Label, Spinner } from './primitives';

const c = theme.controls;

/**
 * The native consent view only accepts taps while visible, opaque and untransformed.
 * Nothing may be drawn over it, and nothing here or above it may animate opacity or transforms.
 */
function Consent({ promptId, actions }: { promptId: string; actions: Action[] }) {
  const { bindings: { ConsentView }, run } = useSession();
  const [height, setHeight] = useState(c.consentInitialHeight);
  const onHeight = useCallback((e: { height: number }) => { if (e.height > 0) setHeight(e.height); }, []);
  return (
    <View style={styles.consent}>
      <ConsentView promptId={promptId} theme={theme.consent} onHeight={onHeight} style={{ alignSelf: 'stretch', minWidth: c.consentMinWidth, height }} />
      {actions.length > 0 && (
        <View style={styles.consentActions}>
          {actions.map((a) => <PlainButton key={a.command} label={a.label} onPress={() => run(a.command)} />)}
        </View>
      )}
    </View>
  );
}

export function Controls({ style }: { style?: StyleProp<ViewStyle> }) {
  const snapshot = useSnapshot();
  const { bindings, run } = useSession();
  const { largeType } = useEnvironment();
  const render = (item: Control, i: number) => {
    switch (item.kind) {
      case 'text': return <Label key={i}>{item.text}</Label>;
      case 'spinner': return <Spinner key={i} />;
      case 'primary': return <PrimaryButton key={i} label={item.action.label} onPress={() => run(item.action.command)} />;
      case 'plain': return <PlainButton key={i} label={item.action.label} onPress={() => run(item.action.command)} />;
      case 'consent': return <Consent key={item.promptId} promptId={item.promptId} actions={item.actions} />;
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
  consent: { alignSelf: 'stretch', alignItems: 'center', gap: c.consentGap },
  consentActions: { flexDirection: 'row', flexWrap: 'wrap', justifyContent: 'center', columnGap: c.consentActionGap },
  privacy: { flexDirection: 'row', alignItems: 'flex-start', justifyContent: 'center', alignSelf: 'center', gap: theme.privacy.iconGap, paddingHorizontal: theme.privacy.padding },
});
