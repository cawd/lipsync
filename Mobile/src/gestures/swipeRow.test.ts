import { theme } from '../theme';
import { listWindow, reveal, settle, startsSwipe } from './swipeRow';

it('takes only sideways drags', () => {
  expect(startsSwipe(-20, 3)).toBe(true);
  expect(startsSwipe(-5, 0)).toBe(false);
  expect(startsSwipe(-20, 30)).toBe(false);
});

it('follows the finger within the row', () => {
  expect(reveal(0, -50, 300)).toBe(50);
  expect(reveal(100, 40, 300)).toBe(60);
  expect(reveal(0, -500, 300)).toBe(300);
  expect(reveal(0, 400, 300)).toBe(0);
});

it('opens, closes or forgets on release', () => {
  expect(settle(20, 0, 320, 110)).toBe('closed');
  expect(settle(70, 0, 320, 110)).toBe('open');
  expect(settle(25, -1, 320, 110)).toBe('open');
  expect(settle(100, 1, 320, 110)).toBe('closed');
  expect(settle(220, 0, 320, 110)).toBe('forget');
  // A wide action at large text sizes still leaves room for a full swipe.
  expect(settle(180, 0, 320, 180)).toBe('open');
  expect(settle(300, 0, 320, 180)).toBe('forget');
});

describe('list window', () => {
  const { spacing, visible, minVisible, peek } = theme.macs;
  const window = (rows: number) => Math.round(rows * (50 + spacing) + 50 * peek);

  it('shows every row when they fit', () => {
    expect(listWindow(1, 50, 300)).toBeNull();
    expect(listWindow(visible, 50, 1000)).toBeNull();
  });

  it('caps a long list and leaves part of the next row showing', () => {
    expect(listWindow(12, 50, 1000)).toBe(window(visible - 1));
    expect(listWindow(12, 50, 262)).toBe(window(4));
    expect(listWindow(12, 50, 204)).toBe(window(3));
  });

  it('keeps a few rows on a short screen', () => {
    expect(listWindow(12, 50, 0)).toBe(window(minVisible - 1));
    expect(listWindow(minVisible, 50, 0)).toBeNull();
  });
});
