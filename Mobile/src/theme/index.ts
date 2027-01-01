import type { LipSyncModule, SwarmViewProps } from 'lipsync/contract';
import type { ImageProps } from 'expo-image';
import type { FontSpec, TypeSize, Weight } from './typography';

export * from './typography';

type Haptic = Parameters<LipSyncModule['haptic']>[0];
type SymbolName = Extract<ImageProps['source'], `sf:${string}`>;

export interface SymbolSpec {
  name: SymbolName;
  weight: Weight;
  /** The box the glyph takes in layout, as multiples of the font size. The glyph itself draws at its natural size. */
  width: number;
  height: number;
  /** Fixed point size. Omit to follow the surrounding text. */
  size?: number;
}

/** [red, green, blue, alpha] in 0..1, and a location in 0..1. */
export type GradientStop = readonly [location: number, r: number, g: number, b: number, a: number];

const white = '#FFFFFF';
const secondary = 'rgba(235, 235, 245, 0.6)';
const ink = '#1F1F1F';

export type Scheme = 'light' | 'dark';

export interface Palette {
  scheme: Scheme;
  background: string;
  primary: string;
  secondary: string;
  spinner: string;
  guideIdle: string;
  guideActive: string;
  caption: string;
  buttonText: string;
  /** Fill whenever the button isn't glass. */
  buttonFill: string;
  buttonGlass: boolean;
  buttonGlassTint: string | undefined;
  /** The reading light. The last field stop matches `background`. */
  field: GradientStop[];
  glint: GradientStop[];
}

export const palettes: Record<Scheme, Palette> = {
  dark: {
    scheme: 'dark',
    background: '#000000',
    primary: white,
    secondary,
    spinner: '#EBEBF5',
    guideIdle: 'rgba(255, 255, 255, 0.78)',
    guideActive: 'rgba(255, 255, 255, 0.96)',
    caption: white,
    buttonText: white,
    buttonFill: 'rgba(255, 255, 255, 0.18)',
    buttonGlass: true,
    buttonGlassTint: undefined,
    field: [
      [0, 0.21, 0.15, 0.46, 1],
      [0.22, 0.13, 0.09, 0.3, 1],
      [0.45, 0.04, 0.06, 0.17, 1],
      [0.68, 0.02, 0.03, 0.09, 1],
      [1, 0, 0, 0, 1],
    ],
    glint: [
      [0, 0.26, 0.44, 0.79, 1],
      [0.23, 0.1, 0.36, 0.64, 0.89],
      [0.57, 0.05, 0.3, 0.61, 0.35],
      [1, 0.05, 0.3, 0.61, 0],
    ],
  },
  // Ink and soft tints from the consent screen and Mac setup.
  light: {
    scheme: 'light',
    background: white,
    primary: ink,
    secondary: 'rgba(0, 0, 0, 0.6)',
    spinner: '#3C3C43',
    guideIdle: 'rgba(0, 0, 0, 0.72)',
    guideActive: 'rgba(0, 0, 0, 0.88)',
    caption: ink,
    buttonText: white,
    buttonFill: ink,
    buttonGlass: false,
    buttonGlassTint: undefined,
    field: [
      [0, 0.8, 0.74, 1, 1],
      [0.22, 0.86, 0.83, 1, 1],
      [0.45, 0.92, 0.92, 1, 1],
      [0.68, 0.96, 0.96, 1, 1],
      [1, 1, 1, 1, 1],
    ],
    glint: [
      [0, 0.62, 0.82, 1, 1],
      [0.23, 0.7, 0.87, 1, 0.89],
      [0.57, 0.78, 0.91, 1, 0.35],
      [1, 0.78, 0.91, 1, 0],
    ],
  },
};

export const theme = {
  fonts: {
    status: { style: 'subheadline', weight: 'medium' },
    body: { style: 'subheadline', weight: 'regular' },
    button: { style: 'body', weight: 'semibold' },
    privacy: { style: 'caption', weight: 'regular' },
    guide: { style: 'subheadline', weight: 'medium' },
    guideIcon: { style: 'body', weight: 'semibold' },
    notice: { style: 'footnote', weight: 'regular' },
    consentTitle: { style: 'title3', weight: 'semibold' },
    consentCode: { style: 'largeTitle', weight: 'medium', factor: 40 / 34, family: 'ui-rounded', letterSpacing: 1.5 },
    caption: { style: 'title2', weight: 'medium', lineSpacing: 3 },
  } satisfies Record<string, FontSpec>,

  /** Largest Dynamic Type size used outside the scrolling layout. */
  maxFixedTypeSize: 'accessibility2' as TypeSize,

  symbols: {
    mac: { name: 'sf:laptopcomputer', weight: 'medium', width: 1.55, height: 1.0 },
    menu: { name: 'sf:chevron.down', weight: 'semibold', width: 1.05, height: 0.7, size: 12 },
    privacy: { name: 'sf:lock.fill', weight: 'regular', width: 0.9, height: 1.15 },
    slideUp: { name: 'sf:chevron.up', weight: 'semibold', width: 1.1, height: 0.7 },
    locked: { name: 'sf:lock.fill', weight: 'semibold', width: 0.95, height: 1.15 },
  } satisfies Record<string, SymbolSpec>,

  layout: {
    headerTop: 12,
    headerTopWide: 4,
    sidePaddingWide: 16,
    columnGapWide: 12,
    controlsBottom: { max: 80, ratio: 0.09 },
    guideBottom: { max: 86, ratio: 0.105 },
    privacyBottom: 18,
    privacyBottomWide: 4,
    wideGuideBottom: 14,
    wideGuideGap: 12,
    wideControlsPadding: 8,
    scrollGap: 28,
    scrollPadding: 16,
    scrollArtwork: { max: 210, ratio: 0.28 },
  },

  status: {
    minHeight: 44,
    outerPadding: 16,
    innerPadding: 24,
    iconGap: 6,
    connectIconGap: 8,
    chevronInset: 4,
  },

  controls: {
    gap: 18,
    maxWidth: 320,
    padding: 20,
    minTouch: 44,
    spinnerSize: 20,
  },

  button: {
    minWidth: 142,
    minHeight: 34,
    innerPadding: 5,
    paddingHorizontal: 12,
    paddingVertical: 7,
    /** Corner radius. Null draws a capsule. */
    radius: null as number | null,
    pressedOpacity: 0.7,
    plainPressedOpacity: 0.4,
  },

  privacy: { padding: 20, iconGap: 8.5 },

  artwork: {
    center: 0.34,
    centerLarge: 0.2,
    widthRatio: 0.38,
    heightRatio: 0.65,
    maxSide: 174,
    bottomClearance: 0.65,
    captionGap: { max: 86, ratio: 0.19 },
    /** Passed to the native swarm. Leave empty for the default look. */
    swarm: {} as Omit<SwarmViewProps, 'style' | 'expanded' | 'live' | 'reduceMotion' | 'onLight'>,
  },

  caption: {
    paddingHorizontal: 28,
    paddingVertical: 12,
    fade: 12,
    minBytes: 1000,
    maxBytes: 1600,
  },

  guide: {
    gap: 11,
    iconHeight: 20,
    minHeight: 56,
    paddingHorizontal: 24,
    paddingVertical: 8,
    iconLift: 12,
    noticeLines: 4,
    /** A thumb landing this close to the bottom raises the hint. */
    raiseZone: 178,
    raise: { max: 108, ratio: 0.14 },
  },

  motion: {
    status: 200,
    artwork: 420,
    caption: 160,
    guide: 200,
  },

  haptics: {
    start: 'start' as Haptic | null,
    stop: 'stop' as Haptic | null,
    lock: 'medium' as Haptic | null,
  },

  light: {
    rest: { x: 0.5, y: 1 },
    settled: { x: 0.7, y: 0.79 },
    /** Where the light sits when a held reading has no known touch. */
    fallbackTouch: { x: 0.5, y: 0.62 },
    contact: 0.16,
    liftGain: 0.62,
    radius: 1.24,
    glintRadius: 0.53,
    glintDrop: 0.2,
    glintFade: 0.44,
    timing: { contact: 140, release: 240, settle: 440, fall: 540, crossfade: 140 },
  },
};

/** `min(max, size * ratio)` */
export function capped(value: { max: number; ratio: number }, size: number): number {
  return Math.min(value.max, size * value.ratio);
}
