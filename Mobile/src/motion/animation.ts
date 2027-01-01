import { useEffect, useRef } from 'react';
import { Easing, ReduceMotion, useSharedValue, withSpring, withTiming, type SharedValue } from 'react-native-reanimated';

/** SwiftUI's `.smooth(duration:)`: a critically damped spring. */
export function smooth(to: number, durationMs: number): number {
  'worklet';
  const omega = (2 * Math.PI) / (durationMs / 1000);
  return withSpring(to, { mass: 1, stiffness: omega * omega, damping: 2 * omega, overshootClamping: true, reduceMotion: ReduceMotion.Never });
}

export function easeOut(to: number, durationMs: number): number {
  'worklet';
  return withTiming(to, { duration: durationMs, easing: Easing.bezier(0, 0, 0.58, 1), reduceMotion: ReduceMotion.Never });
}

export function easeInOut(to: number, durationMs: number): number {
  'worklet';
  return withTiming(to, { duration: durationMs, easing: Easing.bezier(0.42, 0, 0.58, 1), reduceMotion: ReduceMotion.Never });
}

/** Follows `target`, animating changes unless `instant`. */
export function useFollow(target: number, animate: (to: number) => number, instant: boolean): SharedValue<number> {
  const value = useSharedValue(target);
  const last = useRef(target);
  useEffect(() => {
    if (last.current === target) return;
    last.current = target;
    value.value = instant ? target : animate(target);
  }, [target, instant]);
  return value;
}

/** A spring with some give. `response` is in seconds; a damping ratio below 1 overshoots. */
export function bounce(to: number, response: number, ratio: number): number {
  'worklet';
  const omega = (2 * Math.PI) / response;
  return withSpring(to, { mass: 1, stiffness: omega * omega, damping: 2 * ratio * omega, reduceMotion: ReduceMotion.Never });
}
