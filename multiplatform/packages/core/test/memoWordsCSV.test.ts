/**
 * The memo-word CSV codec, and above all its ENCODING detection.
 *
 * The reported bug these pin: a dictionary exported from Excel on a Polish Windows is
 * Windows-1250, and the web import read every file as UTF-8 unconditionally. Invalid UTF-8 does
 * not throw in `File.text()` — it is replaced with U+FFFD — so the import reported 447 words
 * imported and stored `ka�ach` for `kałach`. Nothing failed; the data was just wrong.
 *
 * The counterpart of `BLDTrainerTests/MemoWordsCSVTests.swift`, which the port had not carried
 * over. The Swift app had the same bug — its chain was UTF-8 -> CP1252 -> Latin-1, neither of the
 * last two being a Central European encoding — and now carries the same fix, so the two
 * implementations agree on encoding detection as well as on parsing.
 */

import { describe, expect, it } from 'vitest';
import {
  MEMO_CSV_ENCODINGS, decodeMemoWordsCSV, encodeMemoWordsCSV, parseMemoWordsCSV,
} from '../src/bld/memoWordsCSV';

/** `AK,kałach` etc. encoded in a given legacy codepage, byte for byte. */
const POLISH_CP1250 = new Uint8Array([
  0x41, 0x4b, 0x2c, 0x6b, 0x61, 0xb3, 0x61, 0x63, 0x68, 0x0a, // AK,kałach   (ł = B3)
  0x42, 0x47, 0x2c, 0x62, 0xf3, 0x67, 0x0a, //                    BG,bóg      (ó = F3)
  0x43, 0x57, 0x2c, 0xe6, 0x77, 0x69, 0x63, 0x7a, 0x79, 0xe6, 0x0a, // CW,ćwiczyć (ć = E6)
  0x44, 0x55, 0x2c, 0x64, 0x75, 0xbf, 0x79, 0x0a, //                 DU,duży   (ż = BF)
  0x41, 0x42, 0x2c, 0x62, 0xb9, 0x64, 0x7a, 0x0a, //                 AB,bądz   (ą = B9)
]);

const POLISH_WORDS = { AK: 'kałach', BG: 'bóg', CW: 'ćwiczyć', DU: 'duży', AB: 'bądz' };

function utf8(text: string): Uint8Array {
  return new TextEncoder().encode(text);
}

describe('decodeMemoWordsCSV', () => {
  it('decodes UTF-8 and says so, without guessing', () => {
    const result = decodeMemoWordsCSV(utf8('AK,kałach\nBG,bóg\n'));
    expect(result.encoding).toBe('utf-8');
    expect(result.guessed).toBe(false);
    expect(result.text).toBe('AK,kałach\nBG,bóg\n');
  });

  it('reads a Windows-1250 file as Windows-1250', () => {
    const result = decodeMemoWordsCSV(POLISH_CP1250);
    expect(result.encoding).toBe('windows-1250');
    expect(result.guessed).toBe(true);
    expect(parseMemoWordsCSV(result.text).words).toEqual(POLISH_WORDS);
  });

  it('never emits a replacement character where the old UTF-8-only read did', () => {
    // The bug, stated directly: this is what `File.text()` produced.
    const naive = new TextDecoder('utf-8').decode(POLISH_CP1250);
    expect(naive).toContain('�');
    expect(decodeMemoWordsCSV(POLISH_CP1250).text).not.toContain('�');
  });

  it('mangles Polish under Windows-1252 — which is why the scoring exists', () => {
    // Kept as a test rather than a comment: this is exactly what both apps used to do to a
    // Central European file, and what the scoring has to keep rejecting.
    const cp1252 = decodeMemoWordsCSV(POLISH_CP1250, 'windows-1252');
    expect(cp1252.text).toContain('ka³ach');
    expect(cp1252.guessed).toBe(false); // forced, not inferred
  });

  it('leaves a Western European file on Windows-1252', () => {
    // `café`, `Grüße`, `naïve` in CP1252. Windows-1250 would read these as ú/ß-adjacent
    // letters too, so nothing scores badly — the tie must fall to the commoner encoding.
    const bytes = new Uint8Array([
      0x41, 0x42, 0x2c, 0x63, 0x61, 0x66, 0xe9, 0x0a, //       AB,café
      0x43, 0x44, 0x2c, 0x6e, 0x61, 0xef, 0x76, 0x65, 0x0a, // CD,naïve
    ]);
    const result = decodeMemoWordsCSV(bytes);
    expect(result.encoding).toBe('windows-1252');
    expect(parseMemoWordsCSV(result.text).words).toEqual({ AB: 'café', CD: 'naïve' });
  });

  it('honours a forced encoding over its own guess', () => {
    for (const encoding of MEMO_CSV_ENCODINGS) {
      const result = decodeMemoWordsCSV(POLISH_CP1250, encoding);
      expect(result.encoding).toBe(encoding);
      expect(result.guessed).toBe(false);
    }
  });

  it('keeps reporting a non-UTF-8 file as ambiguous after an encoding is chosen', () => {
    // The UI shows its encoding picker on this flag. Tying it to `guessed` instead hid the
    // picker the moment the user used it, so one wrong correction could not be corrected.
    expect(decodeMemoWordsCSV(POLISH_CP1250).ambiguous).toBe(true);
    for (const encoding of MEMO_CSV_ENCODINGS) {
      expect(decodeMemoWordsCSV(POLISH_CP1250, encoding).ambiguous).toBe(true);
    }
  });

  it('never calls a valid UTF-8 file ambiguous, even when another encoding is forced', () => {
    const bytes = utf8('AK,kałach\n');
    expect(decodeMemoWordsCSV(bytes).ambiguous).toBe(false);
    expect(decodeMemoWordsCSV(bytes, 'windows-1250').ambiguous).toBe(false);
  });

  it('strips a UTF-8 BOM through the parser, so an exported file re-imports', () => {
    const exported = `﻿${encodeMemoWordsCSV(POLISH_WORDS)}`;
    const decoded = decodeMemoWordsCSV(utf8(exported));
    expect(decoded.encoding).toBe('utf-8');
    expect(parseMemoWordsCSV(decoded.text).words).toEqual(POLISH_WORDS);
  });
});

describe('parseMemoWordsCSV', () => {
  it('accepts the documented format', () => {
    expect(parseMemoWordsCSV('AB,abelard\nCD,cadmium\n').words)
      .toEqual({ AB: 'abelard', CD: 'cadmium' });
  });

  it('picks the separator that makes the most lines parse, not the commonest character', () => {
    // Equal counts of ';' and ',' — choosing the comma would treat `AB;abelard` as the pair.
    const parsed = parseMemoWordsCSV('AB;abelard, the monk\nCD;cadmium, the metal\n');
    expect(parsed.words).toEqual({ AB: 'abelard, the monk', CD: 'cadmium, the metal' });
  });

  it('skips unparseable lines rather than failing the import', () => {
    const parsed = parseMemoWordsCSV('pair,word\nAB,abelard\nnonsense\n');
    expect(parsed.words).toEqual({ AB: 'abelard' });
    expect(parsed.skippedLines).toEqual([1, 3]);
  });

  it('counts a two-CODE-POINT accented pair as a valid pair', () => {
    // Guards the `[...pair].length` spread: a UTF-16 length test would still pass here, but
    // the spread is what keeps it right, and a lettering scheme is free to use any letter.
    expect(parseMemoWordsCSV('ĄB,bąk\n').words).toEqual({ ĄB: 'bąk' });
  });

  it('reports duplicates, last one winning', () => {
    const parsed = parseMemoWordsCSV('AB,first\nAB,second\n');
    expect(parsed.words).toEqual({ AB: 'second' });
    expect(parsed.duplicatePairs).toEqual(['AB']);
  });

  it('round-trips Polish words through encode', () => {
    expect(parseMemoWordsCSV(encodeMemoWordsCSV(POLISH_WORDS)).words).toEqual(POLISH_WORDS);
  });

  it('round-trips words containing separators and quotes', () => {
    const words = { AB: 'a, b', CD: 'say "hi"', EF: 'x;y\tz' };
    expect(parseMemoWordsCSV(encodeMemoWordsCSV(words)).words).toEqual(words);
  });
});
