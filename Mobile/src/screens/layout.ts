import type { Snapshot } from 'lipsync/contract';
import { showsControls } from '../state/model';
import { capped, theme } from '../theme';

const l = theme.layout;
const a = theme.artwork;

export type LayoutKind = 'portrait' | 'landscape' | 'scroll';

export interface Layout {
  kind: LayoutKind;
  connected: boolean;
  controls: boolean;
  artwork: boolean;
  /** Swarm center inside the artwork box. Undefined centers it. */
  centerY?: number;
  captionTop: number;
  headerTop: number;
  bottom: number;
  privacyBottom: number;
  artworkMinHeight: number;
  /** Landscape only: the consent view takes the full height of the safe area. */
  fullHeightControls: boolean;
}

/** Chooses the arrangement for a safe area of `width` by `height`. */
export function chooseLayout(s: Snapshot, width: number, height: number, largeType: boolean): Layout {
  const connected = s.link.connected;
  const controls = showsControls(s);
  const wide = width > height;
  const kind: LayoutKind = largeType && !connected ? 'scroll' : wide ? 'landscape' : 'portrait';
  const centerY = kind === 'portrait' ? height * (largeType ? a.centerLarge : a.center) : undefined;
  const prompt = s.pairing.prompt;
  const consent = controls && !!prompt && !prompt.approvedHere
    && (s.capture.state === 'idle' || (s.capture.state === 'running' && s.link.state === 'compare'));
  return {
    kind,
    connected,
    controls,
    artwork: kind !== 'scroll' || s.link.state !== 'confirm',
    centerY,
    captionTop: (centerY ?? 0) + capped(a.captionGap, width),
    headerTop: wide ? l.headerTopWide : l.headerTop,
    bottom: wide ? 0 : capped(connected ? l.guideBottom : l.controlsBottom, height),
    privacyBottom: wide ? l.privacyBottomWide : l.privacyBottom,
    artworkMinHeight: capped(l.scrollArtwork, height),
    fullHeightControls: kind === 'landscape' && consent,
  };
}
