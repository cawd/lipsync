import type { MotionFrame, MotionOptions } from 'lipsync/contract';
import { useEffect } from 'react';
import { useSharedValue, type SharedValue } from 'react-native-reanimated';
import { useSession } from '../state/session';

const still: MotionFrame = { timestamp: 0, tracked: false, activity: 0, opening: 0, lateral: 0 };

/**
 * Live lip motion as a shared value, for visuals drawn in JS.
 * Native keeps one subscription, so use this from one place at a time.
 */
export function useMotion(enabled: boolean, options: MotionOptions = { hz: 15 }): SharedValue<MotionFrame> {
  const { bindings: { data } } = useSession();
  const frame = useSharedValue<MotionFrame>(still);
  const key = JSON.stringify(options);
  useEffect(() => {
    if (!enabled) {
      frame.value = still;
      return;
    }
    const sub = data.addListener('onMotion', (m) => { frame.value = m; });
    data.subscribeMotion(JSON.parse(key)).catch(() => false);
    return () => {
      sub.remove();
      data.unsubscribeMotion().catch(() => {});
    };
  }, [enabled, key, data]);
  return frame;
}
