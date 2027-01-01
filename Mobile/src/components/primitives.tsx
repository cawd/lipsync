import { SymbolView } from 'expo-symbols';
import { ActivityIndicator, Text, View, type StyleProp, type TextProps, type ViewStyle } from 'react-native';
import { useTypeSize } from '../state/environment';
import { strings } from '../strings';
import { fontSize, fontStyle, theme } from '../theme';

export type FontName = keyof typeof theme.fonts;
export type SymbolName = keyof typeof theme.symbols;

export const hidden = { accessibilityElementsHidden: true, importantForAccessibility: 'no-hide-descendants' } as const;

export function Label({ font = 'body', color = theme.colors.secondary, style, ...rest }: TextProps & { font?: FontName; color?: string }) {
  const size = useTypeSize();
  return (
    <Text
      allowFontScaling={false}
      lineBreakStrategyIOS="standard"
      {...rest}
      style={[{ color, textAlign: 'center' }, fontStyle(theme.fonts[font], size), style]}
    />
  );
}

/** A decorative SF Symbol sized like text in `font`. */
export function Icon({ name, font = 'body', color = theme.colors.secondary, style }: { name: SymbolName; font?: FontName; color?: string; style?: StyleProp<ViewStyle> }) {
  const index = useTypeSize();
  const spec: { size?: number } & (typeof theme.symbols)[SymbolName] = theme.symbols[name];
  const size = spec.size ?? fontSize(theme.fonts[font], index);
  return (
    <SymbolView
      name={spec.name}
      weight={spec.weight}
      tintColor={color}
      resizeMode="scaleAspectFit"
      accessible={false}
      {...hidden}
      style={[{ width: size * spec.width, height: size * spec.height }, style]}
    />
  );
}

export function Spinner() {
  const side = theme.controls.spinnerSize;
  return (
    <View style={{ width: side, height: side, alignItems: 'center', justifyContent: 'center' }} accessible accessibilityRole="progressbar" accessibilityLabel={strings.accessibility.loading}>
      <ActivityIndicator color={theme.colors.spinner} />
    </View>
  );
}
