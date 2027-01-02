import { theme } from '../theme';

const m = theme.macs;

/** Whether a drag is sideways enough to take over from a tap or a scroll. */
export const startsSwipe = (dx: number, dy: number) => Math.abs(dx) > m.slop && Math.abs(dx) > Math.abs(dy) * 1.2;

/** How far the row is pulled open. `action` is the distance that rests open. */
export function reveal(from: number, dx: number, width: number): number {
  return Math.max(0, Math.min(width, from - dx));
}

export const isFullSwipe = (x: number, width: number, action: number = m.action) =>
  width > 0 && x > Math.min(width * 0.9, Math.max(action * 1.6, width * m.full));

/** Where a released row goes. `vx` is in points per millisecond. */
export function settle(x: number, vx: number, width: number, action: number = m.action): 'closed' | 'open' | 'forget' {
  if (isFullSwipe(x, width, action)) return 'forget';
  if (vx < -0.4) return x > m.slop ? 'open' : 'closed';
  if (vx > 0.4) return 'closed';
  return x > action / 2 ? 'open' : 'closed';
}

/**
 * Height of the scrolling window for `count` rows in `room` points, or null
 * when every row fits. Part of the next row shows so the list reads as scrollable.
 */
export function listWindow(count: number, rowHeight: number, room: number): number | null {
  const pitch = rowHeight + m.spacing;
  const fits = Math.max(m.minVisible, Math.min(m.visible, Math.floor((room + m.spacing) / pitch)));
  if (count <= fits) return null;
  const peek = rowHeight * m.peek;
  const whole = Math.max(m.minVisible - 1, Math.min(m.visible - 1, Math.round((room - peek) / pitch)));
  return Math.round(whole * pitch + peek);
}
