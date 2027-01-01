import type { Caption, LipSyncModule, Snapshot, Subscription } from 'lipsync/contract';

export interface Store<T> {
  get(): T;
  subscribe(listener: () => void): () => void;
}

/** Mirrors a cached native value, listening only while observed. */
export function nativeStore<T>(
  read: () => T,
  listen: (f: (value: T) => void) => Subscription,
  newer: (next: T, current: T) => boolean = () => true,
): Store<T> {
  let value = read();
  let subscription: Subscription | null = null;
  const listeners = new Set<() => void>();
  const accept = (next: T) => {
    if (next === value || !newer(next, value)) return;
    value = next;
    listeners.forEach((l) => l());
  };
  return {
    get: () => value,
    subscribe(listener) {
      listeners.add(listener);
      if (!subscription) {
        subscription = listen(accept);
        accept(read());
      }
      return () => {
        listeners.delete(listener);
        if (!listeners.size) {
          subscription?.remove();
          subscription = null;
        }
      };
    },
  };
}

export function snapshotStore(core: LipSyncModule) {
  return nativeStore<Snapshot>(
    () => core.getSnapshot(),
    (f) => core.addListener('onSnapshot', f),
    (next, current) => next.seq !== current.seq,
  );
}

export function captionStore(core: LipSyncModule) {
  return nativeStore<Caption>(
    () => core.getCaption(),
    (f) => core.addListener('onCaption', f),
    (next, current) => next.text !== current.text || next.final !== current.final || next.readingId !== current.readingId,
  );
}
