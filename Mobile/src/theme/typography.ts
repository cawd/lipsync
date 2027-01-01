import type { TextStyle } from 'react-native';

/** iOS Dynamic Type categories, smallest first. */
export const typeSizes = [
  'xSmall', 'small', 'medium', 'large', 'xLarge', 'xxLarge', 'xxxLarge',
  'accessibility1', 'accessibility2', 'accessibility3', 'accessibility4', 'accessibility5',
] as const;
export type TypeSize = (typeof typeSizes)[number];

/** The `fontScale` React Native reports for each category. */
const fontScales = [0.823, 0.882, 0.941, 1, 1.118, 1.235, 1.353, 1.786, 2.143, 2.643, 3.143, 3.571];

/** Apple's point size for each text style in each category. */
export const scale = {
  largeTitle: [31, 32, 33, 34, 36, 38, 40, 44, 48, 52, 56, 60],
  title: [25, 26, 27, 28, 30, 32, 34, 38, 43, 48, 53, 58],
  title2: [19, 20, 21, 22, 24, 26, 28, 34, 39, 44, 50, 56],
  title3: [17, 18, 19, 20, 22, 24, 26, 31, 37, 43, 49, 55],
  headline: [14, 15, 16, 17, 19, 21, 23, 28, 33, 40, 47, 53],
  body: [14, 15, 16, 17, 19, 21, 23, 28, 33, 40, 47, 53],
  callout: [13, 14, 15, 16, 18, 20, 22, 26, 32, 38, 44, 51],
  subheadline: [12, 13, 14, 15, 17, 19, 21, 25, 30, 36, 42, 49],
  footnote: [12, 12, 12, 13, 15, 17, 19, 23, 27, 33, 38, 44],
  caption: [11, 11, 11, 12, 14, 16, 18, 22, 26, 32, 37, 43],
  caption2: [11, 11, 11, 11, 13, 15, 17, 20, 24, 29, 34, 40],
} as const;
export type TextStyleName = keyof typeof scale;

/** Apple's leading for each text style in each category. */
export const leading: Record<TextStyleName, readonly number[]> = {
  largeTitle: [38, 39, 40, 41, 43, 46, 48, 52, 57, 61, 66, 70],
  title: [31, 32, 33, 34, 37, 39, 41, 46, 51, 57, 62, 68],
  title2: [24, 25, 26, 28, 30, 32, 34, 41, 47, 52, 59, 66],
  title3: [22, 23, 24, 25, 28, 30, 32, 38, 44, 51, 58, 65],
  headline: [19, 20, 21, 22, 24, 26, 29, 34, 40, 48, 56, 62],
  body: [19, 20, 21, 22, 24, 26, 29, 34, 40, 48, 56, 62],
  callout: [18, 19, 20, 21, 23, 25, 28, 32, 39, 46, 52, 60],
  subheadline: [16, 18, 19, 20, 22, 24, 28, 31, 37, 43, 50, 58],
  footnote: [16, 16, 16, 18, 20, 22, 24, 29, 33, 40, 46, 52],
  caption: [13, 13, 13, 16, 19, 21, 23, 28, 32, 39, 44, 51],
  caption2: [13, 13, 13, 13, 18, 20, 22, 25, 30, 35, 41, 48],
};

export type Weight = 'regular' | 'medium' | 'semibold' | 'bold';
export const weights: Record<Weight, TextStyle['fontWeight']> = {
  regular: '400', medium: '500', semibold: '600', bold: '700',
};

export interface FontSpec {
  style: TextStyleName;
  weight: Weight;
  /** Extra points between lines, in place of the style's standard leading. */
  lineSpacing?: number;
  /** Multiplies the Dynamic Type size. */
  factor?: number;
  family?: string;
  letterSpacing?: number;
}

export const defaultTypeSize = 3;
export const firstAccessibilitySize = 7;

/** Index into `typeSizes` for a React Native font scale. */
export function typeSizeIndex(fontScale: number): number {
  let best = defaultTypeSize;
  fontScales.forEach((value, index) => {
    if (Math.abs(value - fontScale) < Math.abs(fontScales[best] - fontScale)) best = index;
  });
  return best;
}

export function fontSize(spec: FontSpec, index: number): number {
  return scale[spec.style][index] * (spec.factor ?? 1);
}

/** Height of one line of the system font, as a multiple of its size. */
const naturalLine = 1.1934;

/** Height of a single line of text in layout. */
export function lineBox(spec: FontSpec, index: number): number {
  return fontSize(spec, index) * naturalLine;
}

export function fontStyle(spec: FontSpec, index: number): TextStyle {
  const box = lineBox(spec, index);
  const pitch = spec.lineSpacing !== undefined ? box + spec.lineSpacing : Math.max(box, leading[spec.style][index] * (spec.factor ?? 1));
  return {
    fontSize: fontSize(spec, index),
    fontWeight: weights[spec.weight],
    lineHeight: pitch,
    // SwiftUI adds leading only between lines. React Native spreads it above
    // and below every line, so pull the outer halves back in.
    marginVertical: (box - pitch) / 2,
    ...(spec.family ? { fontFamily: spec.family } : null),
    ...(spec.letterSpacing !== undefined ? { letterSpacing: spec.letterSpacing } : null),
  };
}
