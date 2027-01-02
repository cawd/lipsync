import type { Failure, SavedMac, Snapshot } from 'lipsync/contract';
import type { TouchMode } from '../gestures/readingGesture';
import { strings } from '../strings';

export type Command = 'discover' | 'retry' | 'resume' | 'disconnect' | 'forgetMac' | 'openSettings' | 'openAppStore'
  | 'connectMac' | 'forgetSavedMac';

export interface Action {
  label: string;
  command: Command;
  /** The saved Mac the command applies to. */
  mac?: string;
  destructive?: boolean;
  /** Menu items in different groups are set apart. */
  group?: number;
  checked?: boolean;
}

export interface MacRow { id: string; name: string; connect: Action; options: Action[] }

export type Control =
  | { kind: 'text'; text: string }
  | { kind: 'spinner' }
  | { kind: 'primary'; action: Action }
  | { kind: 'plain'; action: Action }
  | { kind: 'macs'; rows: MacRow[] }
  | { kind: 'paired'; name: string; code: string };

export interface Header {
  kind: 'label' | 'menu' | 'none';
  title: string;
  accessibilityLabel: string;
  accessibilityHint?: string;
  icon: boolean;
  emphasized: boolean;
  actions: Action[];
}

const { status, actions, messages } = strings;

const tracking = (s: Snapshot) => s.capture.state === 'running' || s.capture.state === 'interrupted';
const failed = (s: Snapshot) => s.link.state === 'failed';

export function showsControls(s: Snapshot): boolean {
  return !s.link.connected;
}

/** Saved Macs, the one in use first. Earlier builds keep one without a name. */
export function savedMacs(s: Snapshot): SavedMac[] {
  if (!s.pairing.remembersMac) return [];
  return s.pairing.macs?.length ? s.pairing.macs : [{ id: '', name: messages.savedMac }];
}

const named = (s: Snapshot) => !!s.pairing.macs?.length;

/** Every step between asking for a saved Mac and being connected to it. */
export function connecting(s: Snapshot): boolean {
  const { link, pairing } = s;
  if (link.connected || pairing.discovering || pairing.paused) return false;
  return pairing.waitingForSavedMac || link.reconnecting
    || (pairing.remembersMac && tracking(s) && s.capture.state === 'running' && (link.state === 'stopped' || link.state === 'listening'));
}

export function title(s: Snapshot): string {
  const { link, pairing } = s;
  if (link.connected) {
    const macs = savedMacs(s);
    return macs.length > 1 ? macs[0].name : status.connected;
  }
  if (pairing.discovering) {
    if (failed(s)) return status.unavailable;
    if (pairing.prompt) return pairing.prompt.approvedHere ? status.connecting : status.macFound;
    if (link.reconnecting && tracking(s)) return status.connecting;
    return status.lookingForMac;
  }
  if (link.state === 'updateRequired') return status.updateRequired;
  if (connecting(s)) return status.connecting;
  if (link.state === 'confirm' || link.state === 'pairing') return status.pairing;
  if (link.hasPeer) return status.macAvailable;
  if (failed(s)) return status.unavailable;
  if (pairing.searching) return status.lookingForMac;
  return pairing.remembersMac && !pairing.paused ? status.connecting : status.notConnected;
}

const connectTo = (mac: SavedMac, label = mac.name): Action =>
  mac.id ? { label, command: 'connectMac', mac: mac.id } : { label, command: 'resume' };
const forget = (mac: SavedMac): Action =>
  ({ label: actions.forgetMac, command: mac.id ? 'forgetSavedMac' : 'forgetMac', ...(mac.id ? { mac: mac.id } : {}), destructive: true });
const add = (s: Snapshot): Action => ({ label: named(s) ? actions.addMac : actions.pairAnother, command: 'discover' });

/** The other saved Macs, to switch to from the header. */
function switcher(s: Snapshot): Action[] {
  const macs = savedMacs(s);
  if (macs.length < 2) return [];
  return macs.map((mac, i) => ({ ...connectTo(mac), group: 1, checked: i === 0 }));
}

const waitingToRead = (s: Snapshot, mode: TouchMode) => s.reading.phase === 'ready' && (mode === 'idle' || mode === 'disabled');

export function header(s: Snapshot, mode: TouchMode): Header {
  const { link, pairing, capture } = s;
  const a11y = strings.accessibility;
  const text = title(s);
  const [current] = savedMacs(s);
  const base = {
    title: text,
    accessibilityLabel: !link.connected ? text : named(s) && current ? a11y.connectedTo(current.name) : a11y.connected,
    icon: link.connected || connecting(s),
    emphasized: link.hasPeer,
  };
  const menu = (items: Action[]): Header => ({ ...base, kind: 'menu', accessibilityHint: a11y.manageHint, actions: items });
  if (link.connected && waitingToRead(s, mode)) {
    const leave: Action = { label: actions.disconnect, command: 'disconnect' };
    return menu(current ? [...switcher(s), leave, add(s), forget(current)] : [leave]);
  }
  if (current && connecting(s)) return menu([...switcher(s), add(s), forget(current)]);
  if (current && capture.state === 'idle' && !pairing.searching && !pairing.canResumeSavedMac) {
    return menu([...switcher(s), add(s), forget(current)]);
  }
  // The body already says it.
  const explained = failed(s) || link.state === 'updateRequired' || capture.state === 'denied'
    || (pairing.discovering && !pairing.prompt && capture.state === 'idle' && !link.reconnecting);
  return { ...base, kind: explained ? 'none' : 'label', actions: [] };
}

export function failureText(failure: Failure | null): string {
  if (!failure) return '';
  const copy = strings.failures;
  if (failure.code === 'tooManyAttempts') {
    return failure.retryAfterMs === null ? failure.message : copy.tooManyAttempts(Math.max(1, Math.ceil(failure.retryAfterMs / 60_000)));
  }
  return copy[failure.code] ?? failure.message;
}

function updateText(s: Snapshot): string {
  const update = s.link.updateRequired;
  return update ? strings.updateRequired[update.device] ?? update.message : '';
}

const text = (value: string): Control => ({ kind: 'text', text: value });
const spinner: Control = { kind: 'spinner' };
const primary = (label: string, command: Command): Control => ({ kind: 'primary', action: { label, command } });
const plain = (label: string, command: Command): Control => ({ kind: 'plain', action: { label, command } });
// Native code covers the app with its own consent screen until the user decides.
function consent(s: Snapshot): Control[] {
  const prompt = s.pairing.prompt;
  if (!prompt?.approvedHere) return [spinner];
  return [{ kind: 'paired', name: prompt.macName, code: prompt.code }, spinner];
}

function idleControls(s: Snapshot, appName: string): Control[] {
  const { link, pairing } = s;
  if (pairing.prompt) return consent(s);
  if (link.reconnecting) return [spinner];
  if (link.state === 'updateRequired') {
    return link.updateRequired?.device === 'phone'
      ? [text(updateText(s)), primary(actions.openAppStore, 'openAppStore'), plain(actions.tryAgain, 'retry')]
      : [text(updateText(s)), primary(actions.tryAgain, 'retry')];
  }
  if (failed(s)) {
    const code = link.failure?.code;
    const out = [text(failureText(link.failure))];
    if (code === 'localNetworkDenied') out.push(primary(actions.openSettings, 'openSettings'));
    else if (code !== 'setupFailed') out.push(primary(actions.tryAgain, 'retry'));
    if (pairing.remembersMac && !pairing.discovering && code !== 'localNetworkDenied') out.push({ kind: 'plain', action: add(s) });
    return out;
  }
  if (pairing.discovering) {
    return [text(pairing.skippedMac ? messages.searchAnother : messages.search(appName)), spinner, plain(actions.cancel, 'disconnect')];
  }
  return [primary(actions.findMyMac, 'discover')];
}

function streamControls(s: Snapshot): Control[] {
  switch (s.link.state) {
    case 'stopped':
    case 'listening': return [primary(actions.cancel, 'disconnect')];
    case 'updateRequired': return [text(updateText(s))];
    case 'failed': return [text(failureText(s.link.failure)), primary(actions.tryAgain, 'retry')];
    case 'compare': return consent(s);
    case 'connected':
    case 'confirm': return [text(messages.notPaired)];
    case 'pairing':
    case 'reconnecting':
    case 'restoring': return [spinner];
    default: return [];
  }
}

export function controls(s: Snapshot, appName: string): Control[] {
  if (s.pairing.canResumeSavedMac) {
    const rows = savedMacs(s).map((mac) => ({ id: mac.id, name: mac.name, connect: connectTo(mac), options: [forget(mac)] }));
    return [{ kind: 'macs', rows }, { kind: 'plain', action: add(s) }];
  }
  if (connecting(s)) {
    const [current] = savedMacs(s);
    return [...(named(s) && current ? [text(current.name)] : []), spinner, plain(actions.cancel, 'disconnect')];
  }
  switch (s.capture.state) {
    case 'idle': return idleControls(s, appName);
    case 'requesting': return [spinner];
    case 'denied': return [text(messages.cameraDenied), primary(actions.openSettings, 'openSettings'), plain(actions.notNow, 'disconnect')];
    case 'unsupported': return [text(messages.cameraUnsupported)];
    case 'failed': return [text(messages.cameraFailed), primary(actions.tryAgain, 'retry')];
    case 'interrupted': return [text(messages.interrupted), primary(actions.cancel, 'disconnect')];
    case 'running': {
      const out = streamControls(s);
      const prompt = s.pairing.prompt;
      // An undecided prompt already carries its own Cancel.
      if (s.link.hasPeer && !s.link.connected && !(prompt && !prompt.approvedHere)) out.push(plain(actions.cancel, 'disconnect'));
      return out;
    }
    default: return [];
  }
}

export function guideTitle(s: Snapshot, mode: TouchMode): string {
  if (s.reading.phase === 'finishing') return strings.guide.finishing;
  if (!s.capture.tracked) return strings.guide.untracked;
  return strings.guide[mode];
}

export function guideNotice(s: Snapshot, mode: TouchMode): string | null {
  const notice = s.settings.notice?.trim();
  return notice && waitingToRead(s, mode) ? notice.slice(0, 200) : null;
}
