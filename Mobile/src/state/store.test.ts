import { createMock } from 'lipsync/mock/engine';
import { captionStore, nativeStore, snapshotStore } from './store';

it('listens only while observed and catches up on subscribe', () => {
  let value = 1;
  const remove = jest.fn();
  const store = nativeStore(() => value, () => ({ remove }));
  value = 2;
  const listener = jest.fn();
  const stop = store.subscribe(listener);
  expect(store.get()).toBe(2);
  expect(listener).toHaveBeenCalledTimes(1);
  stop();
  expect(remove).toHaveBeenCalledTimes(1);
});

it('keeps a stable value between changes', () => {
  const engine = createMock({ fixture: 'ready' });
  const snapshots = snapshotStore(engine.core);
  const captions = captionStore(engine.core);
  const seen = jest.fn();
  snapshots.subscribe(seen);
  captions.subscribe(seen);
  const before = snapshots.get();
  expect(snapshots.get()).toBe(before);
  engine.setCaption('hello');
  engine.update((s) => { s.capture.tracked = false; });
  expect(seen).toHaveBeenCalledTimes(2);
  expect(captions.get().text).toBe('hello');
  expect(snapshots.get().capture.tracked).toBe(false);
});
