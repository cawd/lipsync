import type { Caption, SavedMac, Failure, FailureCode, LinkState, Snapshot } from '../contract';

type Prompt = NonNullable<Snapshot['pairing']['prompt']>;

/** The facts a fixture sets. Everything derived follows `Camera`. */
export interface MockState {
  app: Snapshot['app'];
  capture: Snapshot['capture'];
  link: LinkState;
  failure: Failure | null;
  updateRequired: Snapshot['link']['updateRequired'];
  remembersMac: boolean;
  /** Null plays an earlier build that keeps one unnamed Mac. */
  macs: SavedMac[] | null;
  paused: boolean;
  discovering: boolean;
  skippedMac: boolean;
  prompt: Prompt | null;
  storageIssue: Snapshot['pairing']['storageIssue'];
  reading: Pick<Snapshot['reading'], 'phase' | 'mode' | 'origin' | 'id' | 'continuous' | 'startedAt'>;
  session: Snapshot['session'];
  settings: Snapshot['settings'];
  policy: Snapshot['policy'];
}

export interface Fixture {
  state: MockState;
  caption?: Omit<Caption, 'readingId'>;
  /** Where a simulated finger holds, in points inside the safe area. */
  touch?: { x: number; y: number; progress: number };
}

const peers: LinkState[] = ['connected', 'pairing', 'reconnecting', 'restoring', 'confirm', 'compare', 'reading', 'starting', 'finishing'];
const paired: LinkState[] = ['reading', 'starting', 'finishing'];

export const noReading: MockState['reading'] = {
  phase: 'unavailable', mode: null, origin: null, id: null, continuous: false, startedAt: null,
};

export function blank(): MockState {
  return {
    app: 'active',
    capture: { state: 'idle', error: null, tracked: false },
    link: 'stopped',
    failure: null,
    updateRequired: null,
    remembersMac: false,
    macs: [],
    paused: false,
    discovering: false,
    skippedMac: false,
    prompt: null,
    storageIssue: null,
    reading: { ...noReading },
    session: null,
    settings: { values: {}, notice: null },
    policy: { autoDiscover: true, autoReconnect: true },
  };
}

export function savedMacs(s: MockState): SavedMac[] {
  if (!s.remembersMac || !s.macs) return [];
  return s.macs.length ? s.macs : [{ id: 'mac-1', name: 'MacBook Pro' }];
}

export function toSnapshot(s: MockState, seq: number): Snapshot {
  const idle = s.capture.state === 'idle';
  const searching = idle && s.discovering;
  const connected = paired.includes(s.link);
  let phase = s.reading.phase;
  if (!connected) phase = 'unavailable';
  else if (s.link === 'starting') phase = 'starting';
  else if (s.link === 'finishing') phase = 'finishing';
  else if (phase !== 'active') phase = 'ready';
  return {
    seq,
    app: s.app,
    capture: { ...s.capture },
    link: {
      state: s.link,
      hasPeer: peers.includes(s.link),
      connected,
      reconnecting: s.link === 'reconnecting' || s.link === 'restoring',
      failure: s.link === 'failed' ? s.failure : null,
      updateRequired: s.link === 'updateRequired' ? s.updateRequired : null,
    },
    pairing: {
      ...(s.macs ? { macs: savedMacs(s) } : {}),
      remembersMac: s.remembersMac,
      paused: s.paused,
      discovering: s.discovering,
      searching,
      skippedMac: s.skippedMac,
      waitingForSavedMac: s.remembersMac && !s.paused && idle && !searching && (s.link === 'stopped' || s.link === 'listening'),
      canResumeSavedMac: s.paused && s.remembersMac && idle,
      prompt: s.discovering && s.link === 'compare' && s.prompt ? { ...s.prompt } : null,
      storageIssue: s.storageIssue,
    },
    reading: {
      ...(connected ? s.reading : noReading),
      phase,
      canStart: s.capture.tracked && phase === 'ready',
    },
    session: connected ? s.session : null,
    settings: peers.includes(s.link) ? s.settings : { values: {}, notice: null },
    policy: { ...s.policy },
  };
}

export const failureMessages: Record<FailureCode, string> = {
  localNetworkDenied: 'Allow Local Network access for LipSync in Settings.',
  cancelledOnMac: 'Pairing was cancelled on your Mac.',
  pairingTimedOut: 'Pairing timed out. Try again.',
  pairingInterrupted: 'The connection was interrupted. Try again.',
  pairingFailed: 'Your Mac couldn’t finish pairing. Check your Mac and try again.',
  tooManyAttempts: 'Too many pairing attempts. Try again in 5 minutes.',
  setupFailed: 'Scan the code on your Mac again.',
  other: 'The operation couldn’t be completed. Network is down',
};

export const session: NonNullable<Snapshot['session']> = {
  protocolVersion: 2,
  features: ['continuous', 'settings', 'jsChannel'],
  macAppVersion: '1.0.0 (1)',
  legacy: false,
  capture: { id: 1, side: 88, views: 2, fps: 25 },
  macPreview: false,
};

export function prompt(overrides: Partial<Prompt> = {}): Prompt {
  return { id: 'prompt-1', macName: 'MacBook Pro', code: '482915', approvedHere: false, approvedOnMac: false, replacesSavedMac: false, ...overrides };
}

export const sampleText = 'Meet me at the station at noon and bring the blue notebook';
export const longText = 'The quick brown fox jumps over the lazy dog near the river. '.repeat(20);

const running = (tracked = false): Snapshot['capture'] => ({ state: 'running', error: null, tracked });
const capture = (state: Snapshot['capture']['state'], error: string | null = null): Snapshot['capture'] => ({ state, error, tracked: false });

function make(patch: Partial<MockState>, extra: Omit<Fixture, 'state'> = {}): Fixture {
  return { state: { ...blank(), ...patch }, ...extra };
}

const saved = { remembersMac: true };
const several = { remembersMac: true, macs: [{ id: 'mac-1', name: 'MacBook Pro' }, { id: 'mac-2', name: 'Mac Studio' }, { id: 'mac-3', name: 'iMac' }] };
const many = { remembersMac: true, macs: ['MacBook Pro', 'Mac Studio', 'iMac', 'Mac mini', 'MacBook Air', 'Office Mac', 'Kitchen iMac', 'Mac Pro', 'Home iMac', 'Travel MacBook', 'Lab Mac mini', 'Editing Mac'].map((name, i) => ({ id: `mac-${i + 1}`, name })) };
const looking = { discovering: true, link: 'listening' as LinkState };
const comparing = (p: Partial<Prompt> = {}) => ({ discovering: true, link: 'compare' as LinkState, prompt: prompt(p) });
const ready: Partial<MockState> = { ...saved, capture: running(true), link: 'reading', session, reading: { ...noReading, phase: 'ready' } };
const reading = (mode: 'hold' | 'handsFree', origin: 'phone' | 'mac' = 'phone'): MockState['reading'] => ({
  phase: 'active', mode, origin, id: 1, continuous: true, startedAt: 1_798_000_000_000,
});
const draft = (text: string) => ({ caption: { text, final: false } });
const failed = (code: FailureCode, patch: Partial<MockState> = {}) =>
  make({ link: 'failed', failure: { code, message: failureMessages[code], retryAfterMs: code === 'tooManyAttempts' ? 300_000 : null }, ...patch });

const failures = Object.fromEntries(
  (Object.keys(failureMessages) as FailureCode[]).map((code) => [`failed-${code}`, failed(code)]),
);

/** One entry for every screen state. Launch a simulator build with LIPSYNC_PREVIEW=<name>. */
export const fixtures: Record<string, Fixture> = {
  // Discovery and pairing
  discovering: make(looking),
  'discovering-another': make({ ...looking, skippedMac: true }),
  'discovering-saved': make({ ...looking, ...saved }),
  'discovering-reconnecting': make({ discovering: true, link: 'reconnecting' }),
  idle: make({ paused: true }),
  compare: make(comparing()),
  'compare-replace': make({ ...comparing({ replacesSavedMac: true }), ...saved }),
  'compare-long-name': make(comparing({ macName: 'Alexandra’s 16-inch MacBook Pro in the upstairs studio' })),
  'compare-approved-on-mac': make(comparing({ approvedOnMac: true })),
  approved: make({ ...comparing({ approvedHere: true }), capture: running() }),
  'approved-idle': make(comparing({ approvedHere: true })),
  requesting: make({ ...comparing({ approvedHere: true }), capture: capture('requesting') }),
  'discovering-preparing': make({ discovering: true, link: 'restoring', capture: running() }),

  // Saved Mac
  waiting: make({ ...saved, link: 'listening' }),
  paused: make({ ...saved, paused: true }),
  'several-paused': make({ ...several, paused: true }),
  'many-paused': make({ ...many, paused: true }),
  'several-waiting': make({ ...several, link: 'listening' }),
  'several-ready': make({ ...ready, ...several }),
  'earlier-paused': make({ ...saved, macs: null, paused: true }),
  connecting: make({ ...saved, link: 'restoring' }),
  preparing: make({ ...saved, link: 'restoring', capture: running() }),
  reconnecting: make({ ...saved, link: 'reconnecting', capture: running() }),
  'running-listening': make({ ...saved, link: 'listening', capture: running() }),
  'running-pairing': make({ ...saved, link: 'pairing', capture: running() }),
  'running-connected': make({ ...saved, link: 'connected', capture: running() }),
  'running-confirm': make({ ...saved, link: 'confirm', capture: running() }),

  // Problems
  failed: failed('pairingTimedOut', saved),
  ...failures,
  'failed-local-network': failed('localNetworkDenied', { discovering: true }),
  update: make({ link: 'updateRequired', updateRequired: { device: 'phone', message: 'Update LipSync on your iPhone.', hasStoreLink: true } }),
  'update-mac': make({ ...saved, link: 'updateRequired', updateRequired: { device: 'mac', message: 'Update LipSync on your Mac.', hasStoreLink: false } }),
  denied: make({ capture: capture('denied') }),
  unsupported: make({ ...saved, capture: capture('unsupported') }),
  'camera-failed': make({ ...saved, capture: capture('failed', 'Required sensor failed.') }),
  interrupted: make({ ...saved, capture: capture('interrupted') }),
  'save-failed': make({ ...ready, storageIssue: { code: 'saveFailed', message: 'Couldn’t save this pairing. You may need to pair again.' } }),
  'forget-failed': make({ ...saved, paused: true, storageIssue: { code: 'forgetFailed', message: 'Couldn’t remove the pairing from Keychain. Try again.' } }),

  // Reading
  ready: make(ready),
  notice: make({ ...ready, settings: { values: { leaseSeconds: 8 }, notice: 'Dictation is paused on your Mac.' } }),
  untracked: make({ ...ready, capture: running(false) }),
  starting: make({ ...ready, link: 'starting', reading: { ...reading('handsFree'), phase: 'starting' } }),
  holding: make({ ...ready, reading: reading('hold') }, { ...draft('Meet me at the station at noon'), touch: { x: 200, y: 480, progress: 0.5 } }),
  locked: make({ ...ready, reading: reading('handsFree') }, draft(sampleText)),
  'locked-mac': make({ ...ready, reading: reading('handsFree', 'mac') }, draft(sampleText)),
  'locked-untracked': make({ ...ready, capture: running(false), reading: reading('handsFree') }, draft(sampleText)),
  long: make({ ...ready, reading: reading('handsFree') }, draft(longText)),
  finishing: make({ ...ready, link: 'finishing', reading: { ...reading('hold'), phase: 'finishing', mode: null } }, draft('Meet me at the station')),
  finished: make(ready, { caption: { text: `${sampleText}.`, final: true } }),
  legacy: make({ ...ready, session: { ...session, protocolVersion: 1, features: [], legacy: true } }),
};

export function findFixture(name: string | null | undefined): Fixture | null {
  return name && Object.prototype.hasOwnProperty.call(fixtures, name) ? fixtures[name] : null;
}
