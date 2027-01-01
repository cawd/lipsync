import { strings } from '../strings';

const mask = (1n << 64n) - 1n;

function hash(bytes: number[], start: number, end: number): bigint {
  let value = 0xcbf29ce484222325n;
  for (let i = start; i < end; i++) value = ((value ^ BigInt(bytes[i])) * 0x100000001b3n) & mask;
  value ^= value >> 33n;
  value = (value * 0xff51afd7ed558ccdn) & mask;
  return value ^ (value >> 33n);
}

/**
 * Port of `LongText.tail`. Returns `text` whole up to `maximum` UTF-8 bytes.
 * Beyond that, returns an ellipsis and between `minimum` and `maximum`
 * trailing bytes. The cut follows the content, so it holds still while text
 * is appended.
 */
export function tail(text: string, minimum: number, maximum: number): string {
  if (text.length * 3 <= maximum) return text;

  // Encode only the trailing window, remembering where each character starts.
  const chunks: { at: number; bytes: number[] }[] = [];
  let total = 0;
  let at = text.length;
  while (at > 0 && total <= maximum) {
    let code = text.charCodeAt(at - 1);
    at -= 1;
    if (code >= 0xdc00 && code <= 0xdfff && at > 0) {
      const high = text.charCodeAt(at - 1);
      if (high >= 0xd800 && high <= 0xdbff) {
        code = 0x10000 + ((high - 0xd800) << 10) + (code - 0xdc00);
        at -= 1;
      }
    }
    const bytes = code < 0x80 ? [code]
      : code < 0x800 ? [0xc0 | (code >> 6), 0x80 | (code & 63)]
      : code < 0x10000 ? [0xe0 | (code >> 12), 0x80 | ((code >> 6) & 63), 0x80 | (code & 63)]
      : [0xf0 | (code >> 18), 0x80 | ((code >> 12) & 63), 0x80 | ((code >> 6) & 63), 0x80 | (code & 63)];
    chunks.push({ at, bytes });
    total += bytes.length;
  }
  if (total <= maximum) return text;

  const window: number[] = [];
  const starts = new Map<number, number>();
  let skip = total - maximum;
  for (let i = chunks.length - 1; i >= 0; i--) {
    const chunk = chunks[i];
    if (skip === 0) starts.set(window.length, chunk.at);
    for (const byte of chunk.bytes) {
      if (skip > 0) skip--;
      else window.push(byte);
    }
  }

  const span = maximum - minimum;
  const spacing = BigInt(Math.max(1, Math.floor(span / 10)));
  let cut: number | null = null;
  let fallback: { index: number; score: bigint } | null = null;
  for (let index = 1; index < Math.max(1, span); index++) {
    if (window[index - 1] !== 0x20 || window[index] === 0x20) continue;
    const score = hash(window, index, Math.min(window.length, index + 24));
    if (score % spacing === 0n) { cut = index; break; }
    if (!fallback || score < fallback.score) fallback = { index, score };
  }
  let start = cut ?? fallback?.index ?? 0;
  while (start < window.length && !starts.has(start)) start++;
  return strings.caption.ellipsis + text.slice(starts.get(start) ?? text.length);
}
