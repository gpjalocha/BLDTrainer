/**
 * Port of `BLDTrainer/Models/MemoWordsCSV.swift`.
 *
 * Reads a letter-pair -> memo-word dictionary out of a CSV, so a user can bring the word list
 * they already keep in a spreadsheet instead of typing several hundred rows.
 *
 * The documented format is `AB,abelard` per line. Everything beyond that is leniency, because
 * these files come out of Excel, Numbers and Google Sheets in whatever shape those chose: `;`
 * and tab separators are accepted, CRLF and classic-Mac CR endings are normalised, a UTF-8 BOM
 * is stripped, and quoted fields follow RFC 4180.
 *
 * Nothing is rejected wholesale: a line that does not parse — a header row, a stray note, a
 * "pair" that is not two characters — is SKIPPED and reported, so the caller can say what was
 * ignored rather than failing the whole import over row 1.
 */

/**
 * Text encodings a memo CSV is tried in, in tie-break order.
 *
 * UTF-8 is separate: it is *verifiable* (invalid byte sequences make a strict decode throw), so
 * it is either right or ruled out. Every legacy single-byte encoding below accepts ANY byte, so
 * none of them can be ruled out the same way — a wrong one produces valid-looking nonsense
 * rather than an error, which is why `decodeMemoWordsCSV` scores them and why the caller is
 * expected to SHOW which one it used.
 */
export const MEMO_CSV_LEGACY_ENCODINGS = ['windows-1252', 'windows-1250', 'iso-8859-2'] as const;
export const MEMO_CSV_ENCODINGS = ['utf-8', ...MEMO_CSV_LEGACY_ENCODINGS] as const;
export type MemoCSVEncoding = typeof MEMO_CSV_ENCODINGS[number];

export const MEMO_CSV_ENCODING_LABELS: Readonly<Record<MemoCSVEncoding, string>> = {
  'utf-8': 'Unicode (UTF-8)',
  'windows-1252': 'Windows-1252 (Western European)',
  'windows-1250': 'Windows-1250 (Central European)',
  'iso-8859-2': 'ISO-8859-2 (Latin-2)',
};

export interface MemoCSVDecodeResult {
  text: string;
  encoding: MemoCSVEncoding;
  /** True when this decode was inferred rather than named by the caller. */
  guessed: boolean;
  /**
   * True when the bytes are not valid UTF-8, so NO encoding can be proven for this file.
   *
   * Deliberately independent of `guessed`: it is a property of the file, not of this particular
   * decode, so it stays true after the user has picked an encoding. A UI that hides the picker
   * once a choice is made lets a first wrong choice become permanent.
   */
  ambiguous: boolean;
}

/** Whether the bytes decode as UTF-8 at all. Invalid sequences make a strict decode throw. */
function isValidUTF8(bytes: Uint8Array): boolean {
  try {
    new TextDecoder('utf-8', { fatal: true }).decode(bytes);
    return true;
  } catch {
    return false;
  }
}

/**
 * Characters that belong in a word list: letters (with their combining marks), decimal digits,
 * spaces and ordinary punctuation.
 *
 * Note `\p{Nd}` rather than `\p{N}`. That distinction is the whole heuristic: reading a
 * Central-European file as Windows-1252 turns `ł` into `³` and `ą` into `¹`, which are category
 * No — "number, other" — and `ż` into `¿`. Those three are what give the wrong encoding a
 * nonzero score, since the other Polish letters (`ć`→`æ`, `ę`→`ê`, `ń`→`ñ`) land on perfectly
 * ordinary letters that no character-class test can object to.
 */
const PLAUSIBLE_CHARACTER =
  /[\p{L}\p{M}\p{Nd}\p{Zs}\n\r\t.,;:!?'"`^~()[\]{}<>@#&*+=_/\\|%$€£-]/u;

/** How many characters of `text` have no business being in a word list. */
function implausibleCount(text: string): number {
  let n = 0;
  for (const ch of text) if (!PLAUSIBLE_CHARACTER.test(ch)) n++;
  return n;
}

/**
 * Turns the bytes of a picked file into text.
 *
 * `File.text()` — what this used to be — decodes as UTF-8 unconditionally and silently
 * substitutes U+FFFD for anything that is not valid UTF-8. A CSV saved by Excel on a Polish
 * Windows is Windows-1250, so every `ł`, `ą` and `ż` in it became a replacement character and
 * the import reported full success over a dictionary of mangled words.
 *
 * So: try UTF-8 strictly first (it either decodes or it does not), and if it does not, decode
 * with each legacy candidate and keep the one that produced the fewest implausible characters.
 * Ties fall to declaration order, which is why Windows-1252 leads — it is the most common
 * legacy encoding, and a genuinely Central-European file does not reach the tie-break because
 * the scoring has already ruled Windows-1252 out.
 *
 * Pass `forced` to skip all of that and honour the user's own choice.
 */
export function decodeMemoWordsCSV(
  bytes: Uint8Array, forced?: MemoCSVEncoding,
): MemoCSVDecodeResult {
  const ambiguous = !isValidUTF8(bytes);
  if (forced !== undefined) {
    const text = new TextDecoder(forced).decode(bytes);
    return { text, encoding: forced, guessed: false, ambiguous };
  }
  if (!ambiguous) {
    const text = new TextDecoder('utf-8').decode(bytes);
    return { text, encoding: 'utf-8', guessed: false, ambiguous };
  }
  // Every remaining candidate accepts any byte, so none can fail — pick the least implausible.
  let best: MemoCSVDecodeResult | null = null;
  let bestScore = Number.POSITIVE_INFINITY;
  for (const encoding of MEMO_CSV_LEGACY_ENCODINGS) {
    const text = new TextDecoder(encoding).decode(bytes);
    const score = implausibleCount(text);
    if (score < bestScore) {
      bestScore = score;
      best = { text, encoding, guessed: true, ambiguous };
    }
  }
  return best ?? { text: '', encoding: 'utf-8', guessed: false, ambiguous };
}

export interface MemoCSVParseResult {
  /** Pair (uppercased, exactly 2 characters) -> word, in the file's own wording. */
  words: Record<string, string>;
  /** 1-based numbers of the non-blank lines that were ignored. */
  skippedLines: number[];
  /** Pairs listed more than once; the last occurrence won. */
  duplicatePairs: string[];
}

/** Separators tried, in preference order when a file uses several. */
const SEPARATORS = [',', ';', '\t'] as const;

/** RFC 4180 field split: quotes protect the separator, `""` inside a quoted field is one quote. */
function splitFields(line: string, separator: string): string[] {
  const fields: string[] = [];
  let current = '';
  let inQuotes = false;
  for (let i = 0; i < line.length; i++) {
    const ch = line[i]!;
    if (ch === '"') {
      if (inQuotes && line[i + 1] === '"') {
        current += '"';
        i++;
      } else {
        inQuotes = !inQuotes;
      }
    } else if (ch === separator && !inQuotes) {
      fields.push(current);
      current = '';
    } else {
      current += ch;
    }
  }
  fields.push(current);
  return fields;
}

/**
 * The separator that makes the most lines parse as "pair, word".
 *
 * Deliberately NOT "the character that occurs most": a semicolon-separated list whose words
 * contain commas (`AB;abelard, the monk`) has just as many commas as semicolons, and picking the
 * comma would treat `AB;abelard` as the pair — importing nothing.
 */
function dominantSeparator(text: string): string {
  const lines = text.split('\n');
  let best: string = SEPARATORS[0];
  let bestScore = -1;
  for (const candidate of SEPARATORS) {
    let score = 0;
    for (const line of lines) {
      const fields = splitFields(line, candidate);
      if (fields.length < 2) continue;
      if (fields[0]!.trim().length !== 2) continue;
      if (fields[1]!.trim() === '') continue;
      score++;
    }
    if (score > bestScore) {
      best = candidate;
      bestScore = score;
    }
  }
  return best;
}

export function parseMemoWordsCSV(text: string): MemoCSVParseResult {
  const result: MemoCSVParseResult = { words: {}, skippedLines: [], duplicatePairs: [] };
  const normalized = text
    .replace(/\r\n/g, '\n')
    .replace(/\r/g, '\n')
    .replace(/﻿/g, '');
  const separator = dominantSeparator(normalized);

  const seen = new Set<string>();
  const duplicates = new Set<string>();
  normalized.split('\n').forEach((line, i) => {
    const lineNumber = i + 1;
    // Blank lines are structure, not errors — never reported.
    if (line.trim() === '') return;

    const fields = splitFields(line, separator);
    if (fields.length < 2) { result.skippedLines.push(lineNumber); return; }
    const pair = fields[0]!.trim().toUpperCase();
    const word = fields[1]!.trim();
    // Exactly two characters: pair strings are parsed as fixed-width everywhere else in the app,
    // so a longer "pair" would never be looked up.
    if ([...pair].length !== 2 || word === '') { result.skippedLines.push(lineNumber); return; }
    if (seen.has(pair)) duplicates.add(pair); else seen.add(pair);
    result.words[pair] = word;
  });
  result.duplicatePairs = [...duplicates].sort();
  return result;
}

function quoteIfNeeded(field: string): string {
  const needsQuote = field.includes('"') || field.includes('\n')
    || SEPARATORS.some((s) => field.includes(s));
  return needsQuote ? `"${field.replace(/"/g, '""')}"` : field;
}

/**
 * Writes the dictionary back out in the documented format, pair-sorted, so an export can be
 * edited in a spreadsheet and imported again.
 */
export function encodeMemoWordsCSV(words: Readonly<Record<string, string>>): string {
  return Object.keys(words).sort()
    .map((pair) => `${pair},${quoteIfNeeded(words[pair] ?? '')}\n`)
    .join('');
}
