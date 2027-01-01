import { createContext, useContext, useEffect, useState, type ReactNode } from 'react';
import { AccessibilityInfo, useColorScheme, useWindowDimensions } from 'react-native';
import { firstAccessibilitySize, palettes, theme, typeSizeIndex, typeSizes, type Palette, type Scheme } from '../theme';

export interface Environment {
  /** Index into `typeSizes` chosen in iOS Settings. */
  typeSize: number;
  largeType: boolean;
  reduceMotion: boolean;
  voiceOver: boolean;
  scheme: Scheme;
}

export const EnvironmentContext = createContext<Environment>({ typeSize: 3, largeType: false, reduceMotion: false, voiceOver: false, scheme: 'dark' });

export function usePalette(): Palette { return palettes[useEnvironment().scheme]; }

/** The type size text in this subtree uses. */
const TypeSizeContext = createContext<number | null>(null);

export function useEnvironment(): Environment { return useContext(EnvironmentContext); }

export function useTypeSize(): number {
  const capped = useContext(TypeSizeContext);
  const { typeSize } = useEnvironment();
  return capped ?? typeSize;
}

export function CappedType({ children }: { children: ReactNode }) {
  const { typeSize } = useEnvironment();
  return <TypeSizeContext.Provider value={Math.min(typeSize, typeSizes.indexOf(theme.maxFixedTypeSize))}>{children}</TypeSizeContext.Provider>;
}

function useSystemFlag(read: () => Promise<boolean>, event: 'reduceMotionChanged' | 'screenReaderChanged', initial: boolean): boolean {
  const [value, setValue] = useState(initial);
  useEffect(() => {
    let live = true;
    read().then((v) => { if (live) setValue(v); }).catch(() => {});
    const sub = AccessibilityInfo.addEventListener(event, setValue);
    return () => { live = false; sub.remove(); };
  }, [event]);
  return value;
}

/** Builds from before "ui.appearance" are locked dark and have no swarm for a light background. */
export function useSystemScheme(capabilities: readonly string[]): Scheme {
  const system = useColorScheme();
  return system === 'light' && capabilities.includes('ui.appearance') ? 'light' : 'dark';
}

export function useSystemEnvironment(initialReduceMotion: boolean, capabilities: readonly string[]): Environment {
  const scheme = useSystemScheme(capabilities);
  const { fontScale } = useWindowDimensions();
  const typeSize = typeSizeIndex(fontScale);
  const reduceMotion = useSystemFlag(() => AccessibilityInfo.isReduceMotionEnabled(), 'reduceMotionChanged', initialReduceMotion);
  const voiceOver = useSystemFlag(() => AccessibilityInfo.isScreenReaderEnabled(), 'screenReaderChanged', false);
  return { typeSize, largeType: typeSize >= firstAccessibilitySize, reduceMotion, voiceOver, scheme };
}
