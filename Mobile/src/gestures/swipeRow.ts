import { theme } from '../theme';

const m = theme.macs;

/** Whether a drag is sideways enough to take over from a tap or a scroll. */
export const startsSwipe = (dx: number, dy: number) => Math.abs(dx) > m.slop && Math.abs(dx) > Math.abs(dy) * 1.2;

/** How far the row is pulled open, resisting past its right edge. */
export function reveal(from: number, dx: number, width: number): number {
  const x = from - dx;
  return x < 0 ? -Math.min(12, Math.sqrt(-x)) : Math.min(width, x);
}

export const isFullSwipe = (x: number, width: number) => width > 0 && x > Math.max(m.action * 1.8, width * m.full);

/** Where a released row goes. `vx` is in points per millisecond. */
export function settle(x: number, vx: number, width: number): 'closed' | 'open' | 'forget' {
  if (isFullSwipe(x, width)) return 'forget';
  if (vx < -0.4) return x > m.slop ? 'open' : 'closed';
  if (vx > 0.4) return 'closed';
  return x > m.action / 2 ? 'open' : 'closed';
}
