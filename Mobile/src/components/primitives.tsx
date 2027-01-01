import { Image } from 'expo-image';
import { useState } from 'react';
import { ActivityIndicator, Text, View, type StyleProp, type TextProps, type ViewStyle } from 'react-native';
import { usePalette, useTypeSize } from '../state/environment';
import { strings } from '../strings';
import { fontSize, fontStyle, theme, weights, type SymbolSpec } from '../theme';

export type FontName = keyof typeof theme.fonts;
export type SymbolName = keyof typeof theme.symbols;

export const hidden = { accessibilityElementsHidden: true, importantForAccessibility: 'no-hide-descendants' } as const;

export function Label({ font = 'body', color, style, ...rest }: TextProps & { font?: FontName; color?: string }) {
  const size = useTypeSize();
  const { secondary } = usePalette();
  return (
    <Text
      allowFontScaling={false}
      lineBreakStrategyIOS="standard"
      {...rest}
      style={[{ color: color ?? secondary, textAlign: 'center' }, fontStyle(theme.fonts[font], size), style]}
    />
  );
}

/** A label that hugs its longest line when it wraps, as SwiftUI text does. */
export function FittedLabel({ limit, style, children, ...rest }: TextProps & { font?: FontName; color?: string; limit: number; children: string }) {
  const size = useTypeSize();
  const key = `${children}|${limit}|${size}`;
  const [fit, setFit] = useState<{ key: string; width: number } | null>(null);
  const width = fit?.key === key ? fit.width : undefined;
  return (
    <Label
      key={key}
      {...rest}
      style={[style, width !== undefined && { width }]}
      onTextLayout={({ nativeEvent: { lines } }) => {
        if (width !== undefined || !lines || lines.length < 2) return;
        setFit({ key, width: Math.ceil(Math.max(...lines.map((l) => l.width))) + 1 });
      }}
    >
      {children}
    </Label>
  );
}

/** A decorative SF Symbol drawn at the point size of text in `font`. */
export function Icon({ name, font = 'body', color, style }: { name: SymbolName; font?: FontName; color?: string; style?: StyleProp<ViewStyle> }) {
  const index = useTypeSize();
  const { secondary } = usePalette();
  const spec: SymbolSpec = theme.symbols[name];
  const size = spec.size ?? fontSize(theme.fonts[font], index);
  const width = size * spec.width;
  const height = size * spec.height;
  // The image view clips, so draw into a roomier canvas centered on the layout box.
  const canvas = Math.ceil(size * 2.5);
  return (
    <View style={[{ width, height }, style]} accessible={false} pointerEvents="none" {...hidden}>
      <Image
        source={spec.name}
        pointerEvents="none"
        tintColor={color ?? secondary}
        contentFit="none"
        accessible={false}
        style={{
          position: 'absolute', left: (width - canvas) / 2, top: (height - canvas) / 2, width: canvas, height: canvas,
          fontSize: size, fontWeight: weights[spec.weight],
        }}
      />
    </View>
  );
}

export function Spinner() {
  const side = theme.controls.spinnerSize;
  const colors = usePalette();
  return (
    <View style={{ width: side, height: side, alignItems: 'center', justifyContent: 'center' }} accessible accessibilityRole="progressbar" accessibilityLabel={strings.accessibility.loading}>
      <ActivityIndicator color={colors.spinner} />
    </View>
  );
}
