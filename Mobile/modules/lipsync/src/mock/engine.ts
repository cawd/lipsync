import type {
  AppInfo, Caption, ChannelMessage, Json, LipSyncDataModule, LipSyncModule, LipSyncUpdatesModule,
  MeshFrame, MotionFrame, MotionOptions, RawMessage, Snapshot, Subscription, UpdateStatus,
} from '../contract';
import { blank, findFixture, noReading, prompt, sampleText, savedMacs, session, toSnapshot, type Fixture, type MockState } from './fixtures';

type Haptic = Parameters<LipSyncModule['haptic']>[0];

export interface MockOptions {
  /** Start in this fixture and hold still. Without one the mock plays through pairing. */
  fixture?: string | null;
  /** Whether a simulated Mac answers on its own. Defaults to true without a fixture. */
  autoplay?: boolean;
  /** Scales simulated delays. */
  pace?: number;
  info?: Partial<AppInfo>;
  confirmForget?: () => Promise<boolean>;
}

export interface MockCall { name: string; args: unknown[] }

export interface MockEngine {
  core: LipSyncModule;
  data: LipSyncDataModule;
  updates: LipSyncUpdatesModule;
  fixture: Fixture | null;
  /** Every command received, oldest first. */
  calls: MockCall[];
  load(name: string): boolean;
  update(change: (state: MockState) => void): void;
  state(): MockState;
  setCaption(text: string, final?: boolean): void;
  approve(promptId: string): boolean;
  beginFromMac(): void;
  receive(message: ChannelMessage): void;
  receiveRaw(message: RawMessage): void;
  setUpdateStatus(status: Partial<UpdateStatus>): void;
  /** Refuse the next call of a command. */
  refuse(name: string): void;
  /** Motion for the mock swarm, independent of the single `subscribeMotion` subscription. */
  watchMotion(f: (m: MotionFrame) => void): Subscription;
  dispose(): void;
}

class Emitter<E extends Record<string, unknown>> {
  private listeners = new Map<keyof E, Set<(value: never) => void>>();
  on<K extends keyof E>(event: K, f: (value: E[K]) => void): Subscription {
    const set = this.listeners.get(event) ?? new Set();
    this.listeners.set(event, set);
    set.add(f);
    return { remove: () => { set.delete(f); } };
  }
  emit<K extends keyof E>(event: K, value: E[K]) {
    this.listeners.get(event)?.forEach((f) => (f as (value: E[K]) => void)(value));
  }
  count(event: keyof E) { return this.listeners.get(event)?.size ?? 0; }
}

const signalNames = ['jawOpen', 'mouthClose', 'mouthFunnel', 'mouthPucker', 'mouthSmileLeft', 'mouthSmileRight', 'eyeBlinkLeft', 'eyeBlinkRight'];
const identity = [1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, -0.4, 1];
const meshColumns = 40;
const meshRows = 31;

function makeMesh(timestamp: number): MeshFrame {
  const vertices = new Float32Array(meshColumns * meshRows * 3);
  for (let r = 0; r < meshRows; r++) {
    for (let c = 0; c < meshColumns; c++) {
      const u = (c / (meshColumns - 1)) * 2 - 1;
      const v = (r / (meshRows - 1)) * 2 - 1;
      const i = (r * meshColumns + c) * 3;
      vertices[i] = u * 0.07;
      vertices[i + 1] = -v * 0.09;
      vertices[i + 2] = 0.05 * Math.max(0, 1 - u * u - v * v);
    }
  }
  return { timestamp, vertices };
}

function makeIndices(): Uint16Array {
  const out: number[] = [];
  for (let r = 0; r < meshRows - 1; r++) {
    for (let c = 0; c < meshColumns - 1; c++) {
      const i = r * meshColumns + c;
      out.push(i, i + 1, i + meshColumns, i + 1, i + meshColumns + 1, i + meshColumns);
    }
  }
  return Uint16Array.from(out);
}

export function createMock(options: MockOptions = {}): MockEngine {
  let fixture: Fixture | null = findFixture(options.fixture);
  const autoplay = options.autoplay ?? !fixture;
  const pace = options.pace ?? 1;
  const calls: MockCall[] = [];
  const refused = new Set<string>();
  const timers = new Set<ReturnType<typeof setTimeout>>();

  let state: MockState = fixture ? clone(fixture.state) : { ...blank(), discovering: true, link: 'listening' };
  let snapshot: Snapshot = toSnapshot(state, 0);
  let caption: Caption = initialCaption();
  let pausedBefore = false;
  let readings = 1;
  let prompts = 1;
  let started = false;

  const coreEvents = new Emitter<{ onSnapshot: Snapshot; onCaption: Caption }>();
  const dataEvents = new Emitter<{ onMotion: MotionFrame; onMessage: ChannelMessage; onRaw: RawMessage }>();
  const updateEvents = new Emitter<{ onStatus: UpdateStatus }>();

  function clone(s: MockState): MockState { return JSON.parse(JSON.stringify(s)); }
  function initialCaption(): Caption {
    return { readingId: fixture?.caption ? state.reading.id ?? 1 : null, text: fixture?.caption?.text ?? '', final: fixture?.caption?.final ?? false };
  }

  function later(ms: number, f: () => void) {
    const timer = setTimeout(() => { timers.delete(timer); f(); }, ms * pace);
    timers.add(timer);
  }
  function cancelTimers() { timers.forEach(clearTimeout); timers.clear(); }

  function commit() {
    snapshot = toSnapshot(state, snapshot.seq + 1);
    if (!snapshot.link.connected || state.link === 'starting') setCaption('');
    coreEvents.emit('onSnapshot', snapshot);
  }
  function setCaption(text: string, final = false) {
    if (text === caption.text && final === caption.final) return;
    caption = { readingId: text ? state.reading.id ?? caption.readingId : null, text, final };
    coreEvents.emit('onCaption', caption);
  }

  function reset() {
    cancelTimers();
    Object.assign(state, { link: 'stopped', failure: null, updateRequired: null, prompt: null, reading: { ...noReading }, session: null });
    state.capture = { state: 'idle', error: null, tracked: false };
  }
  function connect() {
    if (state.macs && state.discovering) {
      const name = state.prompt?.macName ?? 'MacBook Pro';
      const others = savedMacs(state);
      const id = others.find((m) => m.name === name)?.id ?? `mac-${++prompts + 10}`;
      state.macs = [{ id, name }, ...others.filter((m) => m.id !== id)];
    }
    Object.assign(state, { link: 'reading', remembersMac: true, paused: false, discovering: false, skippedMac: false, prompt: null, session, reading: { ...noReading, phase: 'ready' } });
    state.capture = { state: 'running', error: null, tracked: true };
    commit();
  }
  function offer() {
    state.link = 'compare';
    state.prompt = prompt({ id: `prompt-${++prompts}`, macName: state.skippedMac ? 'Mac mini' : 'MacBook Pro', replacesSavedMac: state.remembersMac });
    commit();
  }
  function listen() {
    if (state.paused) return;
    if (state.discovering) {
      state.link = 'listening';
      if (autoplay) later(1800, offer);
    } else if (state.remembersMac) {
      state.link = 'listening';
      if (autoplay) {
        later(900, () => {
          state.link = 'restoring';
          state.capture = { state: 'running', error: null, tracked: false };
          commit();
          later(700, connect);
        });
      }
    }
  }
  function discover() {
    if (!state.discovering) pausedBefore = state.paused && state.remembersMac;
    reset();
    Object.assign(state, { discovering: true, skippedMac: false, paused: false });
    listen();
    commit();
    return true;
  }
  function disconnect() {
    const wasDiscovering = state.discovering;
    reset();
    if (wasDiscovering) {
      Object.assign(state, { discovering: false, skippedMac: false, paused: state.remembersMac ? pausedBefore : true });
      pausedBefore = false;
      listen();
    } else {
      state.paused = true;
    }
    commit();
    return true;
  }
  function approve(id: string) {
    if (state.prompt?.id !== id || state.prompt.approvedHere || state.capture.state !== 'idle') return false;
    state.prompt.approvedHere = true;
    state.capture = { state: 'running', error: null, tracked: false };
    commit();
    if (autoplay) later(1500, connect);
    return true;
  }

  const busy = () => state.capture.state === 'running' || state.capture.state === 'interrupted' || state.capture.state === 'requesting';
  const inProgress = () => snapshot.reading.phase === 'starting' || snapshot.reading.phase === 'active';

  function begin(mode: 'hold' | 'handsFree', origin: 'phone' | 'mac') {
    state.reading = { phase: 'starting', mode, origin, id: ++readings, continuous: true, startedAt: Date.now() };
    state.link = origin === 'mac' ? 'reading' : 'starting';
    if (origin === 'mac') state.reading.phase = 'active';
    commit();
    if (origin === 'phone') {
      later(120, () => {
        state.link = 'reading';
        state.reading.phase = 'active';
        commit();
        speak();
      });
    } else speak();
  }
  function speak() {
    if (!autoplay) return;
    const words = sampleText.split(' ');
    words.forEach((_, i) => later(500 + i * 280, () => setCaption(words.slice(0, i + 1).join(' '))));
  }
  function finish(discard: boolean) {
    cancelTimers();
    const spoken = caption.text;
    if (discard || state.link === 'starting') {
      state.link = 'reading';
      state.reading = { ...noReading, phase: 'ready' };
      setCaption('');
      commit();
      return;
    }
    state.link = 'finishing';
    state.reading = { ...state.reading, phase: 'finishing', mode: null };
    commit();
    later(700, () => {
      if (spoken) setCaption(`${spoken}.`, true);
      state.link = 'reading';
      state.reading = { ...noReading, phase: 'ready' };
      commit();
    });
  }

  function command<A extends unknown[]>(name: string, run: (...args: A) => boolean | Promise<boolean>) {
    return async (...args: A) => {
      calls.push({ name, args });
      if (refused.delete(name)) return false;
      return run(...args);
    };
  }

  async function forget(id?: string) {
    if (options.confirmForget && !(await options.confirmForget())) return false;
    const macs = savedMacs(state);
    const rest = macs.filter((m) => m.id !== id);
    if (state.macs) state.macs = rest;
    if (rest.length) {
      if (macs[0]?.id === id) { reset(); state.paused = true; }
      commit();
      return true;
    }
    reset();
    Object.assign(state, { remembersMac: false, discovering: false, skippedMac: false, paused: true, storageIssue: null });
    commit();
    return true;
  }

  const core: LipSyncModule = {
    info: {
      apiVersion: 1, capabilities: ['data.motion', 'data.mesh', 'data.stats', 'data.channel', 'data.raw', 'data.features', 'ui.swarm', 'ui.mesh', 'ui.appearance', 'core.macs'], channel: 'lab', appName: 'LipSync Lab',
      version: '1.0.0', build: '1', bundleId: 'com.jasonstock.lipsync.capture.lab', simulator: true,
      preview: fixture ? options.fixture! : null, ...options.info,
    },
    getSnapshot: () => snapshot,
    getCaption: () => caption,
    discover: command('discover', () => !busy() && discover()),
    retry: command('retry', () => {
      if (busy()) return false;
      if (state.discovering || !state.remembersMac) return discover();
      reset();
      state.paused = false;
      listen();
      commit();
      return true;
    }),
    resume: command('resume', () => {
      if (!snapshot.pairing.canResumeSavedMac) return false;
      state.paused = false;
      listen();
      commit();
      return true;
    }),
    disconnect: command('disconnect', disconnect),
    declineMac: command('declineMac', (id: string) => {
      if (state.prompt?.id !== id || state.prompt.approvedHere) return false;
      cancelTimers();
      state.prompt = null;
      state.skippedMac = true;
      listen();
      commit();
      return true;
    }),
    connectMac: command('connectMac', (id: string) => {
      const macs = savedMacs(state);
      const mac = macs.find((m) => m.id === id);
      if (!mac || state.discovering) return false;
      reset();
      state.macs = [mac, ...macs.filter((m) => m !== mac)];
      state.paused = false;
      listen();
      commit();
      return true;
    }),
    forgetSavedMac: command('forgetSavedMac', (id: string) => forget(id)),
    forgetMac: command('forgetMac', () => forget(savedMacs(state)[0]?.id)),
    dismissStorageIssue: async () => {
      calls.push({ name: 'dismissStorageIssue', args: [] });
      state.storageIssue = null;
      commit();
    },
    startReading: command('startReading', (mode: 'hold' | 'handsFree') => {
      if (!snapshot.reading.canStart) return false;
      cancelTimers();
      begin(mode, 'phone');
      return true;
    }),
    lockReading: command('lockReading', () => {
      if (!inProgress() || state.reading.mode !== 'hold') return false;
      state.reading.mode = 'handsFree';
      commit();
      return true;
    }),
    stopReading: command('stopReading', (discard?: boolean) => {
      if (!inProgress()) return false;
      finish(!!discard);
      return true;
    }),
    setPolicy: async (policy) => {
      calls.push({ name: 'setPolicy', args: [policy] });
      state.policy = { ...state.policy, ...policy };
      commit();
      return { ...state.policy };
    },
    openSettings: command('openSettings', disconnect),
    openAppStore: command('openAppStore', () => true),
    openURL: command('openURL', (url: string) => url.startsWith('https://')),
    copyText: command('copyText', (_text: string) => true),
    share: command('share', (_text: string) => true),
    haptic: (kind: Haptic, intensity?: number) => { calls.push({ name: 'haptic', args: intensity === undefined ? [kind] : [kind, intensity] }); },
    addListener: (event: 'onSnapshot' | 'onCaption', f: (value: any) => void) => {
      // Start the simulated Mac only once something is watching.
      if (!started) { started = true; if (!fixture && autoplay) listen(); }
      return coreEvents.on(event, f);
    },
  };

  // ---------- data ----------
  let motionTimer: ReturnType<typeof setInterval> | null = null;
  let features: string[] = [];
  const inbox: ChannelMessage[] = [];
  const clock = () => Date.now() / 1000;
  const stopMotion = () => { if (motionTimer) clearInterval(motionTimer); motionTimer = null; };
  const watchers = new Set<ReturnType<typeof setInterval>>();
  let streaming = false;
  const sharing = () => snapshot.capture.state === 'running' && snapshot.reading.phase === 'active';
  const channelOpen = () => !!snapshot.session?.features.includes('jsChannel');

  function motion(o: MotionOptions): MotionFrame {
    const t = clock();
    const live = snapshot.reading.phase === 'active';
    const opening = live ? 0.5 + 0.5 * Math.sin(t * 7) * Math.sin(t * 1.3) : 0;
    const frame: MotionFrame = {
      timestamp: t, tracked: snapshot.capture.tracked,
      activity: live ? 0.45 + 0.3 * Math.sin(t * 2.1) : 0, opening, lateral: live ? 0.2 * Math.sin(t * 0.8) : 0,
    };
    if (o.signals) {
      const names = o.signals === '*' ? signalNames : o.signals;
      frame.signals = Object.fromEntries(names.map((n, i) => [n, n === 'jawOpen' ? opening : 0.5 + 0.5 * Math.sin(t + i)]));
    }
    if (o.pose) frame.pose = [...identity];
    return frame;
  }

  const data: LipSyncDataModule = {
    subscribeMotion: command('subscribeMotion', (o: MotionOptions) => {
      stopMotion();
      const hz = Math.min(30, Math.max(1, o.hz ?? 15));
      motionTimer = setInterval(() => {
        if (sharing()) {
          streaming = true;
          dataEvents.emit('onMotion', motion(o));
        } else if (streaming) {
          streaming = false;
          dataEvents.emit('onMotion', { timestamp: clock(), tracked: false, activity: 0, opening: 0, lateral: 0 });
        }
      }, 1000 / hz);
      return true;
    }),
    unsubscribeMotion: async () => { calls.push({ name: 'unsubscribeMotion', args: [] }); stopMotion(); },
    signalNames: () => [...signalNames],
    getMesh: () => (sharing() && snapshot.capture.tracked ? makeMesh(clock()) : null),
    getMeshIndices: () => (sharing() && snapshot.capture.tracked ? makeIndices() : null),
    getStats: () => (snapshot.capture.state === 'running' ? { fps: 25, samples: 250, dropped: 0, queued: 0, thermal: 'nominal' } : null),
    setFeatures: command('setFeatures', (list: string[]) => {
      if (list.length > 32 || !list.every((f) => /^js\.[a-z0-9.-]{1,40}$/.test(f))) return false;
      features = [...list];
      return true;
    }),
    send: command('send', (topic: string, payload: Json) =>
      channelOpen() && topic.length >= 1 && topic.length <= 256 && JSON.stringify({ topic, data: payload }).length <= 256 * 1024),
    sendRaw: command('sendRaw', (tag: number, base64: string) => channelOpen() && tag >= 201 && tag <= 255 && base64.length * 0.75 <= 8192),
    pending: () => inbox.splice(0, 64),
    addListener: (event: 'onMotion' | 'onMessage' | 'onRaw', f: (value: any) => void) => dataEvents.on(event, f),
  };

  // ---------- updates ----------
  let status: UpdateStatus = {
    enabled: false, runtime: `${core.info.channel}-1`, updateId: null, embedded: true, createdAt: null,
    state: 'idle', rolledBackFrom: null, extra: {},
  };
  const setUpdateStatus = (patch: Partial<UpdateStatus>) => {
    status = { ...status, ...patch };
    updateEvents.emit('onStatus', status);
  };
  const updates: LipSyncUpdatesModule = {
    getStatus: () => status,
    markHealthy: () => { calls.push({ name: 'markHealthy', args: [] }); },
    reportFatal: (message) => { calls.push({ name: 'reportFatal', args: [message] }); },
    check: async () => { calls.push({ name: 'check', args: [] }); return status; },
    applyNow: command('applyNow', () => status.state === 'ready' && !inProgress() && !snapshot.pairing.prompt),
    addListener: (event, f) => updateEvents.on(event, f),
  };

  return {
    core, data, updates, calls,
    get fixture() { return fixture; },
    load(name) {
      const next = findFixture(name);
      if (!next) return false;
      cancelTimers();
      fixture = next;
      state = clone(next.state);
      snapshot = toSnapshot(state, snapshot.seq + 1);
      caption = initialCaption();
      coreEvents.emit('onSnapshot', snapshot);
      coreEvents.emit('onCaption', caption);
      return true;
    },
    update(change) {
      change(state);
      if (state.session && features.length) state.session = { ...state.session, features: [...new Set([...state.session.features, ...features])] };
      commit();
    },
    state: () => clone(state),
    setCaption, approve,
    beginFromMac: () => { if (snapshot.reading.canStart) begin('handsFree', 'mac'); },
    receive(message) {
      if (dataEvents.count('onMessage')) dataEvents.emit('onMessage', message);
      else if (inbox.length < 64) inbox.push(message);
    },
    receiveRaw: (message) => dataEvents.emit('onRaw', message),
    setUpdateStatus,
    refuse: (name) => { refused.add(name); },
    watchMotion(f) {
      const timer = setInterval(() => f(motion({})), 1000 / 15);
      watchers.add(timer);
      return { remove: () => { clearInterval(timer); watchers.delete(timer); } };
    },
    dispose() { cancelTimers(); stopMotion(); watchers.forEach(clearInterval); watchers.clear(); },
  };
}
