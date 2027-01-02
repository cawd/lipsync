import type { LipSyncModule, SwarmViewProps } from 'lipsync/contract';
import type { ImageProps } from 'expo-image';
import type { FontSpec, TypeSize, Weight } from './typography';

export * from './typography';

export type Haptic = Parameters<LipSyncModule['haptic']>[0];
/** A tap and its strength in 0..1. */
export type Pulse = readonly [kind: Haptic, intensity: number];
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
  surface: string;
  pressed: string;
  destructive: string;
  /** The reading light. The last field stop matches `background`. */
  field: GradientStop[];
  glint: GradientStop[];
  /** The light right under the finger. */
  touch: {
    core: readonly [number, number, number];
    rim: readonly [number, number, number];
    /** Opacity of the core, its rim and ripples, and the trail left while sliding. */
    coreAlpha: number;
    rimAlpha: number;
    trailAlpha: number;
    /** How much a firmer press deepens the glow on a light background. */
    deepen: number;
    /** Approximate luminance the light under a finger eases toward, so text over it stays legible. */
    limit: number;
  };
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
    surface: '#1C1C1E',
    pressed: 'rgba(255, 255, 255, 0.1)',
    destructive: '#FF453A',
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
    touch: { core: [0.42, 0.62, 1], rim: [0.5, 0.68, 1], coreAlpha: 0.85, rimAlpha: 0.4, trailAlpha: 0.35, deepen: 0, limit: 0.27 },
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
    surface: '#F2F2F7',
    pressed: 'rgba(0, 0, 0, 0.07)',
    destructive: '#FF3B30',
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
    touch: { core: [0.36, 0.6, 1], rim: [0.36, 0.58, 1], coreAlpha: 0.75, rimAlpha: 0.35, trailAlpha: 0.35, deepen: 1, limit: 0.42 },
  },
};

/** A spring described as SwiftUI does: response in seconds and damping ratio. */
const spring = (response: number, damping: number): readonly [number, number] => [response, damping];

export const theme = {
  fonts: {
    status: { style: 'subheadline', weight: 'medium' },
    body: { style: 'subheadline', weight: 'regular' },
    button: { style: 'body', weight: 'semibold' },
    macName: { style: 'body', weight: 'medium' },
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
    add: { name: 'sf:plus', weight: 'medium', width: 1.55, height: 1.0 },
    forget: { name: 'sf:trash.fill', weight: 'semibold', width: 1.15, height: 1.2 },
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

  macs: {
    rowHeight: 50, spacing: 8, padding: 20, inset: 14, gap: 12,
    /** Most rows shown whole before the list scrolls, and how many always do. */
    visible: 5, minVisible: 4,
    /** Share of the next row left showing, and the height of the fade over it. */
    peek: 0.6, fade: 26,
    /** Space kept below the wave's center, as a share of its height. The wave itself is much thinner than its box. */
    waveClearance: 0.05,
    /** Width of the Forget capsule at the default text size, and its distance from the row. */
    action: 104, actionGap: 8, actionIconGap: 6,
    /** Drag before a swipe starts, share of the row for a full swipe, and settling time. */
    slop: 10, full: 0.6, settle: 280,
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
    iconGrow: 0.18,
    /** Scale the lock glyph springs from. */
    lockPop: 0.55,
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

  // SwiftUI's "start" and "stop" feedback only play on Apple Watch, so every tap here is an impact.
  haptics: {
    /** The finger lands. Strength follows the press between these bounds. */
    press: { kind: 'soft' as Haptic, min: 0.5, max: 0.9 },
    /** Reading began. */
    start: ['medium', 0.75] as Pulse,
    /** The finger lifted. */
    release: ['light', 0.7] as Pulse,
    /** A tap ended a locked reading. */
    unlock: ['medium', 0.6] as Pulse,
    /** Reading ended elsewhere, or was interrupted. */
    stop: ['soft', 0.6] as Pulse,
    /** A latch: a crisp click, then the weight settling behind it. */
    lock: ['rigid', 1] as Pulse,
    lockSettle: ['medium', 0.55] as Pulse,
    lockSettleMs: 75,
    /** Detents on the way up to the lock. */
    slide: [[0.3, ['light', 0.35]], [0.55, ['light', 0.5]], [0.8, ['rigid', 0.45]]] as [number, Pulse][],
    slideBack: ['light', 0.3] as Pulse,
    /** How far back past a detent before it can tick again. */
    slideHysteresis: 0.12,
    /** A measured press that turns firm. */
    firm: ['soft', 0.8] as Pulse,
    /** Taps closer than this blur together. */
    gapMs: 60,
  },

  /** Estimating how hard a finger presses. */
  pressure: {
    /** Share of the estimate that builds with hold time, and its time constants in seconds. */
    hold: 0.62,
    holdFast: 0.16,
    holdSlow: 1.6,
    /** Weight of a measured signal against the estimate. */
    measured: 0.75,
    /** Force, as a share of the maximum, that counts as a full press. */
    fullForce: 0.5,
    /** Contact radius in points: plausible bounds, and the span from a light fingertip to a flat thumb. */
    radius: { min: 6, max: 120, light: 14, firm: 60 },
    /** Growth over this touch's own baseline that counts as a full press. */
    growth: 0.7,
    settleMs: 120,
    /** How much fast movement lightens the press. */
    glide: 0.25,
    firmOn: 0.82,
    firmOff: 0.6,
    sampleMs: 33,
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
    timing: { crossfade: 140 },
  },

  /** Physics of the light under a finger. Springs are [response in seconds, damping ratio]. */
  feel: {
    /** Radius of the core in points, from the lightest to the firmest press. */
    core: { light: 28, firm: 54 },
    /** Scale of the glow from the lightest to the firmest press. */
    glow: { light: 0.7, firm: 1.45 },
    /** Longest stretch of the glow while moving, and the speed in points per second that reaches it. */
    stretch: 0.32,
    stretchSpeed: 1400,
    /** Farthest the glow trails the finger, in points. */
    trail: 70,
    /** The trail behind an upward slide appears over this span of progress. */
    trailIn: { from: 0.06, to: 0.4 },
    /** How much the core tightens as the lock nears. */
    tension: 0.18,
    ring: { from: 28, to: 130, seconds: 0.6 },
    breath: { amount: 0.025, seconds: 3.2 },
    springs: {
      core: spring(0.07, 0.9),
      halo: spring(0.2, 0.72),
      field: spring(0.34, 0.8),
      press: spring(0.3, 0.62),
      bloom: spring(0.42, 0.7),
      pressure: spring(0.28, 0.85),
      lift: spring(0.22, 0.8),
      release: spring(0.26, 1),
      settle: spring(0.62, 0.78),
      drift: spring(0.6, 1),
      fall: spring(0.54, 1),
    },
    /** Kicks, in units per second. */
    kick: { engage: 5, lock: 9, lockBloom: 1.6 },
  },
};

/** `min(max, size * ratio)` */
export function capped(value: { max: number; ratio: number }, size: number): number {
  return Math.min(value.max, size * value.ratio);
}
