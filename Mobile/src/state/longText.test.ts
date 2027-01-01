import { tail } from './longText';

const bytes = (s: string) => Buffer.byteLength(s, 'utf8');
const words = ['we', 'should', 'meet', 'on', 'thursday', 'afternoon', 'to', 'review', 'the', 'plan', 'again'];
let seed = 42;
const prose = Array.from({ length: 4000 }, () => {
  seed = (seed * 1103515245 + 12345) % 2147483648;
  return words[(seed >>> 8) % words.length];
}).join(' ');

it('leaves short text unchanged', () => {
  const text = 'a'.repeat(2000);
  expect(tail(text, 1200, 2000)).toBe(text);
  expect(tail('', 1200, 2000)).toBe('');
});

it('stays bounded and holds still while text is appended', () => {
  let previous = '';
  let moves = 0;
  for (let length = 2100; length < 20_000; length += 30) {
    const text = prose.slice(0, length);
    const cut = tail(text, 1200, 2000);
    const body = cut.slice(1);
    expect(cut[0]).toBe('…');
    expect(bytes(body)).toBeGreaterThanOrEqual(1200);
    expect(bytes(body)).toBeLessThanOrEqual(2000);
    expect(text.endsWith(body)).toBe(true);
    expect(text[text.length - body.length - 1]).toBe(' ');
    if (body.slice(0, 40) !== previous.slice(0, 40)) moves++;
    previous = body;
    if (length > 5000) expect(tail(`…${text.slice(-4093)}`, 1200, 2000)).toBe(cut);
  }
  expect(moves).toBeLessThan(80);
});

it.each(['世', '😀'])('keeps whole characters of %s without spaces', (ch) => {
  const cut = tail(ch.repeat(3000), 1200, 2000);
  expect(new Set(Array.from(cut.slice(1)))).toEqual(new Set([ch]));
  expect(bytes(cut)).toBeLessThanOrEqual(2003);
});
