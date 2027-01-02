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
    if (c.kind === 'macs') return `macs | ${c.add.label}`;
    if (c.kind === 'paired') return c.kind;
    return c.kind === 'spinner' ? 'spinner' : c.action.label;
  }).join(' | ');
}

/** Title, menu items and body for every fixture. */
const expected: Record<string, [string, string, string]> = {
  'discovering': ['Looking for Mac', '', 'text | spinner | Cancel'],
  'discovering-another': ['Looking for Mac', '', 'text | spinner | Cancel'],
  'discovering-saved': ['Looking for Mac', '', 'text | spinner | Cancel'],
  'discovering-reconnecting': ['Looking for Mac', '', 'spinner'],
  'idle': ['Not connected', '', 'Find Mac'],
  'compare': ['Mac found', '', 'spinner'],
  'compare-replace': ['Mac found', '', 'spinner'],
  'compare-long-name': ['Mac found', '', 'spinner'],
  'compare-approved-on-mac': ['Mac found', '', 'spinner'],
  'approved': ['Connecting', '', 'paired | spinner | Cancel'],
  'approved-idle': ['Connecting', '', 'paired | spinner'],
  'requesting': ['Connecting', '', 'spinner'],
  'discovering-preparing': ['Connecting', '', 'spinner | Cancel'],
  'waiting': ['Connecting', 'Add Mac, Forget Mac', 'text | spinner | Cancel'],
  'several-paused': ['Not connected', '', 'macs | Add Mac'],
  'many-paused': ['Not connected', '', 'macs | Add Mac'],
  'several-waiting': ['Connecting', 'MacBook Pro, Mac Studio, iMac, Add Mac, Forget Mac', 'text | spinner | Cancel'],
  'several-ready': ['MacBook Pro', 'MacBook Pro, Mac Studio, iMac, Disconnect, Add Mac, Forget Mac', 'Hold anywhere to read'],
  'earlier-paused': ['Not connected', '', 'macs | Pair Another Mac'],
  'paused': ['Not connected', '', 'macs | Add Mac'],
  'connecting': ['Connecting', 'Add Mac, Forget Mac', 'text | spinner | Cancel'],
  'preparing': ['Connecting', 'Add Mac, Forget Mac', 'text | spinner | Cancel'],
  'reconnecting': ['Connecting', 'Add Mac, Forget Mac', 'text | spinner | Cancel'],
  'running-listening': ['Connecting', 'Add Mac, Forget Mac', 'text | spinner | Cancel'],
  'running-pairing': ['Pairing', '', 'spinner | Cancel'],
  'running-connected': ['Mac found', '', 'text | Cancel'],
  'running-confirm': ['Pairing', '', 'text | Cancel'],
  'failed': ['Not connected', 'Add Mac, Forget Mac', 'text | Try Again | Add Mac'],
  'failed-localNetworkDenied': ['Not connected', '', 'text | Settings'],
  'failed-cancelledOnMac': ['Not connected', '', 'text | Try Again'],
  'failed-pairingTimedOut': ['Not connected', '', 'text | Try Again'],
  'failed-pairingInterrupted': ['Not connected', '', 'text | Try Again'],
  'failed-pairingFailed': ['Not connected', '', 'text | Try Again'],
  'failed-tooManyAttempts': ['Not connected', '', 'text | Try Again'],
  'failed-setupFailed': ['Not connected', '', 'text'],
  'failed-other': ['Not connected', '', 'text | Try Again'],
  'failed-local-network': ['Not connected', '', 'text | Settings'],
  'update': ['Update needed', '', 'text | App Store | Try Again'],
  'update-mac': ['Update needed', 'Add Mac, Forget Mac', 'text | Try Again'],
  'denied': ['Not connected', '', 'text | Settings | Not Now'],
  'unsupported': ['Connecting', '', 'text'],
  'camera-failed': ['Connecting', '', 'text | Try Again'],
  'interrupted': ['Connecting', '', 'text | Cancel'],
  'save-failed': ['Connected', 'Disconnect, Add Mac, Forget Mac', 'Hold anywhere to read'],
  'forget-failed': ['Not connected', '', 'macs | Add Mac'],
  'ready': ['Connected', 'Disconnect, Add Mac, Forget Mac', 'Hold anywhere to read'],
  'notice': ['Connected', 'Disconnect, Add Mac, Forget Mac', 'Hold anywhere to read'],
  'untracked': ['Connected', 'Disconnect, Add Mac, Forget Mac', 'Face your iPhone'],
  'starting': ['Connected', '', 'Tap anywhere to stop'],
  'holding': ['Connected', '', 'Slide up to lock'],
  'locked': ['Connected', '', 'Tap anywhere to stop'],
  'locked-mac': ['Connected', '', 'Tap anywhere to stop'],
  'locked-untracked': ['Connected', '', 'Face your iPhone'],
  'long': ['Connected', '', 'Tap anywhere to stop'],
  'finishing': ['Connected', '', 'Transcribing…'],
  'finished': ['Connected', 'Disconnect, Add Mac, Forget Mac', 'Hold anywhere to read'],
  'legacy': ['Connected', 'Disconnect, Add Mac, Forget Mac', 'Hold anywhere to read'],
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

it('words failures briefly', () => {
  for (const code of Object.keys(failureMessages) as FailureCode[]) {
    const message = failureMessages[code];
    const shown = failureText({ code, message, retryAfterMs: code === 'tooManyAttempts' ? 300_000 : null });
    if (code === 'other') expect(shown).toBe(message);
    else expect(shown.length).toBeLessThan(message.length);
  }
  expect(failureText({ code: 'tooManyAttempts', message: '', retryAfterMs: 20_000 })).toBe('Too many tries. Wait 1 min.');
  expect(failureText({ code: 'future' as FailureCode, message: 'Something new', retryAfterMs: null })).toBe('Something new');
});

it('names the app in setup copy', () => {
  expect(controls(snap('discovering'), 'LipSync Lab')[0]).toEqual({ kind: 'text', text: 'Open LipSync Lab on your Mac' });
  expect(controls(snap('denied'), 'LipSync')[0]).toEqual({ kind: 'text', text: 'Camera is off' });
});

it('describes the header for accessibility', () => {
  expect(header(snap('ready'), 'idle')).toMatchObject({ kind: 'menu', accessibilityLabel: 'Connected to MacBook Pro', accessibilityHint: 'Shows Mac options', icon: true, emphasized: true });
  expect(header(snap('ready'), 'holding').kind).toBe('label');
  expect(header(snap('paused'), 'disabled').kind).toBe('label');
  expect(header(snap('waiting'), 'disabled').accessibilityHint).toBe('Shows Mac options');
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
    expect(chooseLayout(snap('many-paused'), 402, 778, false).room).toBeCloseTo(308, 0);
    expect(chooseLayout(snap('many-paused'), 750, 382, false).room).toBeCloseTo(298, 0);
    expect(chooseLayout(snap('many-paused'), 402, 778, true).room).toBeUndefined();
  });

  it('uses columns in landscape', () => {
    expect(chooseLayout(snap('ready'), 750, 382, false)).toMatchObject({ kind: 'landscape', centerY: undefined, headerTop: 4, privacyBottom: 4 });
  });

  it('scrolls at accessibility sizes until connected', () => {
    expect(chooseLayout(snap('failed'), 402, 778, true)).toMatchObject({ kind: 'scroll', artwork: true, artworkMinHeight: 210 });
    expect(chooseLayout(snap('failed'), 750, 382, true).kind).toBe('scroll');
    expect(chooseLayout(snap('running-confirm'), 402, 778, true).artwork).toBe(false);
    expect(chooseLayout(snap('ready'), 402, 778, true)).toMatchObject({ kind: 'portrait', centerY: expect.closeTo(155.6) });
  });
});

it('hides a status the body already explains', () => {
  for (const name of ['discovering', 'failed-pairingTimedOut', 'update', 'denied']) expect(header(snap(name), 'disabled').kind).toBe('none');
  expect(header(snap('failed'), 'disabled').kind).toBe('menu');
  expect(header(snap('idle'), 'disabled').kind).toBe('label');
});

it('offers the same choices on builds that keep one Mac', () => {
  const s = snap('earlier-paused');
  expect(controls(s, 'LipSync')[0]).toEqual({ kind: 'macs', rows: [{
    id: '', name: 'Mac', connect: { label: 'Mac', command: 'resume' },
    forget: { label: 'Forget Mac', command: 'forgetMac', destructive: true },
  }], add: { label: 'Pair Another Mac', command: 'discover' } });
});
