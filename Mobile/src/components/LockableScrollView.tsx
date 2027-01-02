import { createContext, useCallback, useContext, useState } from 'react';
import { ScrollView, type ScrollViewProps } from 'react-native';

const ScrollLock = createContext<(locked: boolean) => void>(() => {});

/** Holds every enclosing `LockableScrollView` still while a sideways swipe is under way. */
export const useScrollLock = () => useContext(ScrollLock);

/**
 * A scroll view that gestures inside it can pause. On iOS a native scroll view
 * takes over a touch even when the responder refuses to give it up.
 */
export function LockableScrollView({ children, ...rest }: ScrollViewProps) {
  const outer = useScrollLock();
  const [locked, setLocked] = useState(false);
  const lock = useCallback((on: boolean) => { setLocked(on); outer(on); }, [outer]);
  return (
    <ScrollView {...rest} scrollEnabled={!locked}>
      <ScrollLock.Provider value={lock}>{children}</ScrollLock.Provider>
    </ScrollView>
  );
}
