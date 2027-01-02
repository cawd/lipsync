import type { Snapshot } from 'lipsync/contract';
import { showsControls } from '../state/model';
import { capped, theme } from '../theme';

const l = theme.layout;
const a = theme.artwork;
/** One line of the privacy note. */
const privacyLine = 16;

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
  /** Height the controls may take before they crowd the wave. Undefined when the whole screen scrolls. */
  room?: number;
}

/** Chooses the arrangement for a safe area of `width` by `height`. */
export function chooseLayout(s: Snapshot, width: number, height: number, largeType: boolean): Layout {
  const connected = s.link.connected;
  const controls = showsControls(s);
  const wide = width > height;
  const kind: LayoutKind = largeType && !connected ? 'scroll' : wide ? 'landscape' : 'portrait';
  const centerY = kind === 'portrait' ? height * (largeType ? a.centerLarge : a.center) : undefined;
  const headerTop = wide ? l.headerTopWide : l.headerTop;
  const bottom = wide ? 0 : capped(connected ? l.guideBottom : l.controlsBottom, height);
  const privacyBottom = wide ? l.privacyBottomWide : l.privacyBottom;
  const chrome = headerTop + theme.status.minHeight + privacyBottom + privacyLine + bottom;
  const side = Math.min(width * a.widthRatio, a.maxSide);
  const room = kind === 'scroll' ? undefined
    : wide ? height - chrome - 2 * l.wideControlsPadding
    : height - chrome - (centerY ?? 0) - side * theme.macs.waveClearance;
  return {
    kind,
    connected,
    controls,
    artwork: kind !== 'scroll' || s.link.state !== 'confirm',
    centerY,
    captionTop: (centerY ?? 0) + capped(a.captionGap, width),
    headerTop,
    bottom,
    privacyBottom,
    room,
    artworkMinHeight: capped(l.scrollArtwork, height),
  };
}
