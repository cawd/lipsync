import { getLocales } from 'expo-localization';
import { en, type Strings } from './en';

export type { Strings };

/** Add a language here, keyed by its ISO 639 code. Missing languages use English. */
const catalog: Record<string, Strings> = { en };

function pick(): Strings {
  try {
    for (const locale of getLocales()) {
      const match = locale.languageCode ? catalog[locale.languageCode] : undefined;
      if (match) return match;
    }
  } catch {
    // Fall through to English.
  }
  return en;
}

export const strings: Strings = pick();
