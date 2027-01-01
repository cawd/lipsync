/* eslint-disable @typescript-eslint/no-require-imports */
/**
 * Stand-ins for native view libraries under Jest. Import this before anything
 * that loads the interface.
 */

jest.mock('react-native-reanimated', () => {
  const React = require('react');
  const { View } = require('react-native');
  const animations: unknown[] = [];
  const log = (kind: string, to: number) => { animations.push({ kind, to }); return to; };
  return {
    __esModule: true,
    animations,
    default: { View },
    Easing: { bezier: () => (t: number) => t },
    ReduceMotion: { Never: 'never' },
    useSharedValue: (initial: unknown) => React.useRef({ value: initial }).current,
    useDerivedValue: (f: () => unknown) => ({ get value() { return f(); } }),
    useAnimatedStyle: (f: () => unknown) => f(),
    useFrameCallback: () => React.useRef({ setActive() {} }).current,
    useReducedMotion: () => false,
    withSpring: (to: number) => log('spring', to),
    withTiming: (to: number) => log('timing', to),
    cancelAnimation() {},
  };
});

jest.mock('react-native-worklets', () => ({
  scheduleOnUI: (f: (...args: unknown[]) => void, ...args: unknown[]) => f(...args),
}));

jest.mock('@shopify/react-native-skia', () => {
  const React = require('react');
  const { View } = require('react-native');
  const host = (testID: string) => ({ children, uniforms }: { children?: unknown; uniforms?: { value: unknown } }) =>
    React.createElement(View, { testID, uniforms: uniforms?.value }, children);
  const Shader = ({ source, uniforms }: { source: { source: string }; uniforms?: { value: unknown } }) =>
    React.createElement(View, { testID: 'skia-shader', uniforms: uniforms?.value, shader: source.source });
  // Like Skia, the canvas renders its children without the surrounding context.
  const Canvas = ({ children }: { children?: unknown }) => {
    const { EnvironmentContext } = require('../state/environment');
    return React.createElement(View, { testID: 'skia-canvas' },
      React.createElement(EnvironmentContext.Provider, { value: { typeSize: 3, largeType: false, reduceMotion: false, voiceOver: false, scheme: 'dark' } }, children));
  };
  return {
    Canvas, Fill: host('skia-fill'), Shader, Points: host('skia-points'),
    Skia: { RuntimeEffect: { Make: (source: string) => ({ source }) } },
    vec: (x: number, y: number) => ({ x, y }),
  };
});

jest.mock('@expo/ui/swift-ui', () => {
  const React = require('react');
  const { Pressable, Text, View } = require('react-native');
  const pass = ({ children }: { children?: unknown }) => React.createElement(View, null, children);
  return {
    Host: pass,
    RNHostView: pass,
    ContextMenu: Object.assign(({ children }: any) => React.createElement(View, { testID: 'native-menu' }, children), { Trigger: pass, Items: pass }),
    Menu: ({ label, children, onPrimaryAction, modifiers }: any) => {
      const find = (key: string) => modifiers.find((m: any) => key in m)?.[key];
      return React.createElement(View, { testID: 'native-menu' },
        React.createElement(Pressable, {
          testID: 'native-menu-trigger', accessibilityRole: 'button',
          accessibilityLabel: find('label'), accessibilityHint: find('hint'), onPress: onPrimaryAction,
        }, label),
        children);
    },
    Button: ({ label, role, onPress }: any) =>
      React.createElement(Pressable, { testID: `menu-item-${role}`, accessibilityRole: 'menuitem', accessibilityLabel: label, onPress },
        React.createElement(Text, null, label)),
  };
});

jest.mock('@expo/ui/swift-ui/modifiers', () => ({
  accessibilityLabel: (label: string) => ({ label }),
  accessibilityHint: (hint: string) => ({ hint }),
  buttonStyle: (style: string) => ({ style }),
  menuIndicator: (indicator: string) => ({ indicator }),
}));

jest.mock('@expo/ui/community/masked-view', () => ({ MaskedView: require('react-native').View }));

jest.mock('expo-image', () => {
  const React = require('react');
  const { View } = require('react-native');
  return { Image: ({ source, style }: any) => React.createElement(View, { testID: source, style }) };
});

jest.mock('expo-glass-effect', () => ({ GlassView: require('react-native').View, isLiquidGlassAvailable: () => true }));
jest.mock('expo-linear-gradient', () => ({ LinearGradient: require('react-native').View }));
jest.mock('expo-status-bar', () => ({ StatusBar: () => null }));
jest.mock('react-native-safe-area-context', () => require('react-native-safe-area-context/jest/mock').default);

/** Every animation started, so tests can tell motion from instant changes. */
export const animations: { kind: 'spring' | 'timing'; to: number }[] = require('react-native-reanimated').animations;
