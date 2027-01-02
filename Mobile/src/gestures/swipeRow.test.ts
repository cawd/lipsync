import { reveal, settle, startsSwipe } from './swipeRow';

it('takes only sideways drags', () => {
  expect(startsSwipe(-20, 3)).toBe(true);
  expect(startsSwipe(-5, 0)).toBe(false);
  expect(startsSwipe(-20, 30)).toBe(false);
});

it('follows the finger within the row', () => {
  expect(reveal(0, -50, 300)).toBe(50);
  expect(reveal(88, 40, 300)).toBe(48);
  expect(reveal(0, -500, 300)).toBe(300);
  expect(reveal(0, 400, 300)).toBe(-12);
});

it('opens, closes or forgets on release', () => {
  expect(settle(20, 0, 300)).toBe('closed');
  expect(settle(60, 0, 300)).toBe('open');
  expect(settle(25, -1, 300)).toBe('open');
  expect(settle(80, 1, 300)).toBe('closed');
  expect(settle(220, 0, 300)).toBe('forget');
});
