import bindings, { mocked, type Caption, type LipSyncBindings, type Snapshot } from 'lipsync';
import { createMockBindings, findFixture, mockEngine, type Fixture } from 'lipsync/mock';
import { createContext, useContext, useEffect, useMemo, useSyncExternalStore } from 'react';
import { Dimensions } from 'react-native';
import { ReadingController, type ReadingState } from '../gestures/readingController';
import { TouchFeel } from '../gestures/touchFeel';
import { theme } from '../theme';
import type { Command } from './model';
import { captionStore, snapshotStore, type Store } from './store';

export interface Session {
  bindings: LipSyncBindings;
  snapshots: Store<Snapshot>;
  captions: Store<Caption>;
  reading: ReadingController;
  feel: TouchFeel;
  run(command: Command, mac?: string): void;
}

export interface Source { bindings: LipSyncBindings; fixture?: Fixture | null }

/** The native modules, or a fixture when a simulator build is launched with LIPSYNC_PREVIEW. */
export function defaultSource(): Source {
  if (mocked.core) return { bindings, fixture: mockEngine.fixture };
  const { simulator, preview, channel, appName, capabilities } = bindings.core.info;
  if (simulator && findFixture(preview)) {
    const { engine, bindings: previewed } = createMockBindings({ fixture: preview, info: { channel, appName, capabilities } });
    // Keep the real swarm when it exists; it is driven explicitly.
    return { bindings: { ...previewed, SwarmView: bindings.SwarmView, updates: bindings.updates }, fixture: engine.fixture };
  }
  return { bindings };
}

export function createSession({ bindings: b, fixture }: Source): Session {
  const { core } = b;
  const snapshots = snapshotStore(core);
  const reading: ReadingController = new ReadingController(core, () => {
    if (fixture?.touch) return { point: { x: fixture.touch.x, y: fixture.touch.y }, progress: fixture.touch.progress };
    const { width, height } = Dimensions.get('window');
    return { point: { x: width * theme.light.fallbackTouch.x, y: height * theme.light.fallbackTouch.y }, progress: 0 };
  }, (): number | null => feel.strength());
  const feel: TouchFeel = new TouchFeel(core, reading, snapshots);
  return {
    bindings: b,
    snapshots,
    captions: captionStore(core),
    reading,
    feel,
    run(command, mac) {
      const { link, pairing } = core.getSnapshot();
      let done: Promise<boolean> | undefined;
      if (command === 'connectMac' || command === 'forgetSavedMac') done = core[command]?.(mac ?? '');
      // Earlier builds only look for a Mac once disconnected.
      else if (command === 'discover' && link.connected && !pairing.macs) done = core.disconnect().then(() => core.discover());
      else done = core[command]();
      done?.catch(() => false);
    },
  };
}

export function useCreateSession(source: Source): Session {
  const session = useMemo(() => createSession(source), [source]);
  useEffect(() => {
    const sync = () => session.reading.sync(session.snapshots.get());
    const stop = session.snapshots.subscribe(sync);
    sync();
    return () => { stop(); session.reading.dispose(); };
  }, [session]);
  return session;
}

export const SessionContext = createContext<Session | null>(null);

export function useSession(): Session {
  const session = useContext(SessionContext);
  if (!session) throw new Error('SessionContext is missing');
  return session;
}

export function useSnapshot(): Snapshot {
  const { snapshots } = useSession();
  return useSyncExternalStore(snapshots.subscribe, snapshots.get);
}

export function useCaption(): Caption {
  const { captions } = useSession();
  return useSyncExternalStore(captions.subscribe, captions.get);
}

export function useReading(): ReadingState {
  const { reading } = useSession();
  return useSyncExternalStore(reading.subscribe, reading.getState);
}
