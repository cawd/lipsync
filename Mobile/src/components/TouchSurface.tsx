import { useEffect, useRef, useState } from 'react';
import { AppState, StyleSheet, View, type GestureResponderEvent } from 'react-native';
import { TouchTracker, type Point } from '../gestures/readingGesture';
import { useSession } from '../state/session';
import { hidden } from './primitives';

const point = ({ nativeEvent: e }: GestureResponderEvent): Point => ({ x: e.locationX, y: e.locationY });

/**
 * Fills the safe area behind the reading interface. Everything above it lets
 * touches through, except controls that act on them.
 */
export function TouchSurface() {
  const { reading, snapshots, feel } = useSession();
  const [tracker] = useState(() => new TouchTracker(reading.handle));
  const size = useRef({ width: 0, height: 0 });

  useEffect(() => {
    // Follow the controller directly so a second touch in the same frame sees the new mode.
    const follow = () => tracker.setMode(reading.getState().mode);
    const check = () => { if (snapshots.get().app !== 'active') tracker.interrupt(); };
    follow();
    const stops = [reading.subscribe(follow), snapshots.subscribe(check)];
    const app = AppState.addEventListener('change', (state) => { if (state !== 'active') tracker.interrupt(); });
    return () => {
      stops.forEach((stop) => stop());
      app.remove();
      tracker.interrupt();
    };
  }, [tracker, reading, snapshots]);

  return (
    <View
      testID="touch-surface"
      style={StyleSheet.absoluteFill}
      collapsable={false}
      accessible={false}
      {...hidden}
      onLayout={({ nativeEvent: { layout } }) => {
        // A rotation changes the coordinate space under a stationary finger.
        if (layout.width !== size.current.width || layout.height !== size.current.height) tracker.interrupt();
        size.current = { width: layout.width, height: layout.height };
      }}
      onTouchStart={(e) => {
        const { touches, changedTouches, force } = e.nativeEvent;
        const at = point(e);
        feel.landingAt(at, force);
        tracker.down(at, Math.max(1, touches?.length ?? 0, changedTouches?.length ?? 0));
        feel.landed();
      }}
      onTouchMove={(e) => {
        tracker.move(point(e));
        feel.moved(e.nativeEvent.force);
      }}
      onTouchEnd={(e) => tracker.up(point(e))}
      onTouchCancel={() => tracker.interrupt()}
    />
  );
}
