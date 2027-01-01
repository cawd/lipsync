import { firstAccessibilitySize, fontSize, fontStyle, leading, lineBox, scale, typeSizeIndex, typeSizes } from './typography';

it('maps React Native font scales to Dynamic Type sizes', () => {
  expect(typeSizes[typeSizeIndex(1)]).toBe('large');
  expect(typeSizes[typeSizeIndex(0.823)]).toBe('xSmall');
  expect(typeSizeIndex(1.353)).toBeLessThan(firstAccessibilitySize);
  expect(typeSizeIndex(1.786)).toBe(firstAccessibilitySize);
  expect(typeSizes[typeSizeIndex(2.643)]).toBe('accessibility3');
  expect(typeSizes[typeSizeIndex(3.571)]).toBe('accessibility5');
});

it('has a size and leading for every category', () => {
  for (const style of Object.keys(scale) as (keyof typeof scale)[]) {
    expect(scale[style]).toHaveLength(typeSizes.length);
    expect(leading[style]).toHaveLength(typeSizes.length);
  }
});

it('spaces lines like SwiftUI', () => {
  const body = { style: 'subheadline', weight: 'regular' } as const;
  const style = fontStyle(body, 3);
  expect(fontSize(body, 3)).toBe(15);
  expect(style.lineHeight).toBe(20);
  expect((style.lineHeight as number) + 2 * (style.marginVertical as number)).toBeCloseTo(lineBox(body, 3));
  expect(fontStyle({ style: 'title2', weight: 'medium', lineSpacing: 3 }, 3).lineHeight).toBeCloseTo(29.25, 1);
});
