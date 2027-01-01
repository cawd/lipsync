import type { CaptureState, FailureCode, LinkState } from 'lipsync/contract';
import { failureMessages, findFixture, fixtures, toSnapshot } from 'lipsync/mock/fixtures';
import type { TouchMode } from '../gestures/readingGesture';
import { chooseLayout } from '../screens/layout';
import { controls, failureText, guideNotice, guideTitle, header, showsControls } from './model';

const snap = (name: string) => toSnapshot(fixtures[name].state, 0);

function modeOf(name: string): TouchMode {
  const { reading } = snap(name);
  if (reading.phase === 'active' || reading.phase === 'starting') return reading.mode === 'hold' ? 'holding' : 'locked';
  return reading.canStart ? 'idle' : 'disabled';
}

function body(name: string): string {
  const s = snap(name);
  if (s.link.connected) return guideTitle(s, modeOf(name));
  if (!showsControls(s)) return '';
  return controls(s, 'LipSync').map((c) => {
    if (c.kind === 'text') { expect(c.text).not.toBe(''); return 'text'; }
    if (c.kind === 'consent') return ['consent', ...c.actions.map((a) => a.label)].join('+');
    return c.kind === 'spinner' ? 'spinner' : c.action.label;
  }).join(' | ');
}

/** Title, menu items and body for every fixture. */
const expected: Record<string, [string, string, string]> = {
  'discovering': ['Looking for Mac', '', 'text | spinner | Cancel'],
  'discovering-another': ['Looking for Mac', '', 'text | spinner | Cancel'],
  'discovering-saved': ['Looking for Mac', '', 'text | spinner | Cancel'],
  'discovering-reconnecting': ['Looking for Mac', '', 'spinner'],
  'idle': ['Not connected', '', 'Find My Mac'],
  'compare': ['Mac found', '', 'consent+Not My Mac+Cancel'],
  'compare-replace': ['Mac found', '', 'consent+Not My Mac+Cancel'],
  'compare-long-name': ['Mac found', '', 'consent+Not My Mac+Cancel'],
  'compare-approved-on-mac': ['Mac found', '', 'consent+Not My Mac+Cancel'],
  'approved': ['Waiting for Mac', '', 'consent | Cancel'],
  'approved-idle': ['Waiting for Mac', '', 'consent'],
  'requesting': ['Waiting for Mac', '', 'spinner'],
  'discovering-preparing': ['Preparing to read', '', 'spinner | Cancel'],
  'waiting': ['Waiting for Mac', 'Stop Waiting, Pair with Another Mac, Forget Mac', ''],
  'paused': ['Connect', 'Pair with Another Mac, Forget Mac', ''],
  'connecting': ['Connecting to Mac', '', 'spinner'],
  'preparing': ['Preparing to read', '', 'spinner | Cancel'],
  'reconnecting': ['Preparing to read', '', 'spinner | Cancel'],
  'running-listening': ['Waiting for Mac', '', 'Cancel'],
  'running-pairing': ['Pairing with Mac', '', 'spinner | Cancel'],
  'running-connected': ['Mac available', '', 'text | Cancel'],
  'running-confirm': ['Pairing with Mac', '', 'text | Cancel'],
  'failed': ['Connection unavailable', 'Pair with Another Mac, Forget Mac', 'text | Try Again | Pair with Another Mac'],
  'failed-localNetworkDenied': ['Connection unavailable', '', 'text | Open Settings'],
  'failed-cancelledOnMac': ['Connection unavailable', '', 'text | Try Again'],
  'failed-pairingTimedOut': ['Connection unavailable', '', 'text | Try Again'],
  'failed-pairingInterrupted': ['Connection unavailable', '', 'text | Try Again'],
  'failed-pairingFailed': ['Connection unavailable', '', 'text | Try Again'],
  'failed-tooManyAttempts': ['Connection unavailable', '', 'text | Try Again'],
  'failed-setupFailed': ['Connection unavailable', '', 'text'],
  'failed-other': ['Connection unavailable', '', 'text | Try Again'],
  'failed-local-network': ['Connection unavailable', '', 'text | Open Settings'],
  'update': ['Update required', '', 'text | Open App Store | Try Again'],
  'update-mac': ['Update required', 'Pair with Another Mac, Forget Mac', 'text | Try Again'],
  'denied': ['Not connected', '', 'text | Open Settings | Not Now'],
  'unsupported': ['Waiting for Mac', '', 'text'],
  'camera-failed': ['Waiting for Mac', '', 'text | Try Again'],
  'interrupted': ['Waiting for Mac', '', 'text | Cancel'],
  'save-failed': ['Connected', 'Disconnect', 'Hold anywhere to read'],
  'forget-failed': ['Connect', 'Pair with Another Mac, Forget Mac', ''],
  'ready': ['Connected', 'Disconnect', 'Hold anywhere to read'],
  'notice': ['Connected', 'Disconnect', 'Hold anywhere to read'],
  'untracked': ['Connected', 'Disconnect', 'Face your iPhone'],
  'starting': ['Connected', '', 'Tap anywhere to stop'],
  'holding': ['Connected', '', 'Slide up to lock'],
  'locked': ['Connected', '', 'Tap anywhere to stop'],
  'locked-mac': ['Connected', '', 'Tap anywhere to stop'],
  'locked-untracked': ['Connected', '', 'Face your iPhone'],
  'long': ['Connected', '', 'Tap anywhere to stop'],
  'finishing': ['Connected', '', 'Transcribing…'],
  'finished': ['Connected', 'Disconnect', 'Hold anywhere to read'],
  'legacy': ['Connected', 'Disconnect', 'Hold anywhere to read'],
};

it('covers every fixture', () => {
  expect(Object.keys(expected).sort()).toEqual(Object.keys(fixtures).sort());
});

it.each(Object.entries(expected))('%s', (name, [title, menu, content]) => {
  const h = header(snap(name), modeOf(name));
  expect([h.title, h.actions.map((a) => a.label).join(', '), body(name)]).toEqual([title, menu, content]);
});

it('has a fixture for every capture state, link state and failure', () => {
  const all = Object.values(fixtures).map((f) => f.state);
  const capture: CaptureState[] = ['idle', 'requesting', 'running', 'denied', 'unsupported', 'interrupted', 'failed'];
  const links: LinkState[] = ['stopped', 'listening', 'connected', 'failed', 'pairing', 'reconnecting', 'restoring', 'starting', 'finishing', 'confirm', 'reading', 'updateRequired', 'compare'];
  expect(new Set(all.map((s) => s.capture.state))).toEqual(new Set(capture));
  expect(new Set(all.map((s) => s.link))).toEqual(new Set(links));
  expect(new Set(all.flatMap((s) => (s.failure ? [s.failure.code] : [])))).toEqual(new Set(Object.keys(failureMessages)));
});

it('ignores unknown fixture names', () => {
  expect(findFixture('ready')).toBe(fixtures.ready);
  expect(findFixture('toString')).toBeNull();
  expect(findFixture(null)).toBeNull();
});

it('matches the native wording for known failures', () => {
  for (const code of Object.keys(failureMessages) as FailureCode[]) {
    const message = failureMessages[code];
    expect(failureText({ code, message, retryAfterMs: code === 'tooManyAttempts' ? 300_000 : null })).toBe(message);
  }
  expect(failureText({ code: 'tooManyAttempts', message: '', retryAfterMs: 20_000 })).toBe('Too many pairing attempts. Try again in 1 minute.');
  expect(failureText({ code: 'future' as FailureCode, message: 'Something new', retryAfterMs: null })).toBe('Something new');
});

it('names the app in setup copy', () => {
  expect(controls(snap('discovering'), 'LipSync Lab')[0]).toEqual({ kind: 'text', text: 'Open LipSync Lab on your Mac. Keep Wi-Fi on for both devices.' });
  expect(controls(snap('denied'), 'LipSync')[0]).toEqual({ kind: 'text', text: 'Camera access is off. LipSync needs the camera to read your lips.' });
});

it('describes the header for accessibility', () => {
  expect(header(snap('ready'), 'idle')).toMatchObject({ kind: 'menu', accessibilityLabel: 'Connected to Mac', accessibilityHint: 'Show the option to disconnect.', icon: true, emphasized: true });
  expect(header(snap('ready'), 'holding').kind).toBe('label');
  expect(header(snap('paused'), 'disabled')).toMatchObject({ kind: 'connect', accessibilityLabel: 'Connect to Mac' });
  expect(header(snap('waiting'), 'disabled').accessibilityHint).toBe('Manage the saved pairing.');
  expect(header(snap('idle'), 'disabled').emphasized).toBe(false);
});

it('shows the Mac notice only while waiting to read', () => {
  const s = snap('notice');
  expect(guideNotice(s, 'idle')).toBe('Dictation is paused on your Mac.');
  expect(guideNotice(s, 'holding')).toBeNull();
  expect(guideNotice({ ...s, settings: { values: {}, notice: '  ' } }, 'idle')).toBeNull();
  expect(guideNotice({ ...s, settings: { values: {}, notice: 'x'.repeat(300) } }, 'idle')).toHaveLength(200);
  expect(guideTitle(snap('ready'), 'disabled')).toBe('Finishing…');
});

describe('layout', () => {
  it('places portrait content by the safe area height', () => {
    const l = chooseLayout(snap('ready'), 402, 778, false);
    expect(l.kind).toBe('portrait');
    expect(l.centerY).toBeCloseTo(264.52);
    expect(l.captionTop).toBeCloseTo(264.52 + 76.38);
    expect(l.bottom).toBeCloseTo(81.69);
    expect(chooseLayout(snap('idle'), 402, 778, false).bottom).toBeCloseTo(70.02);
  });

  it('uses columns in landscape', () => {
    expect(chooseLayout(snap('ready'), 750, 382, false)).toMatchObject({ kind: 'landscape', centerY: undefined, headerTop: 4, privacyBottom: 4 });
    expect(chooseLayout(snap('compare'), 750, 382, false).fullHeightControls).toBe(true);
    expect(chooseLayout(snap('approved'), 750, 382, false).fullHeightControls).toBe(false);
  });

  it('scrolls at accessibility sizes until connected', () => {
    expect(chooseLayout(snap('failed'), 402, 778, true)).toMatchObject({ kind: 'scroll', artwork: true, artworkMinHeight: 210 });
    expect(chooseLayout(snap('failed'), 750, 382, true).kind).toBe('scroll');
    expect(chooseLayout(snap('running-confirm'), 402, 778, true).artwork).toBe(false);
    expect(chooseLayout(snap('ready'), 402, 778, true)).toMatchObject({ kind: 'portrait', centerY: expect.closeTo(155.6) });
  });
});
