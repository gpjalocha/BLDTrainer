/**
 * Port of the `LetterStickers` buffer-derived maps, `DisplayLetters` and `MemoMap` in
 * `BLDTrainer/Models/BLDData.swift`.
 *
 * Canonical letters are the permanent identity of every case (storage keys, case generation,
 * menu selections). The user's own scheme is a pure DISPLAY layer applied at render time, so a
 * lettering edit never migrates a single byte of recorded data.
 */

import {
  BufferOrder, CANONICAL_CORNER_LETTERS, CANONICAL_EDGE_LETTERS,
  CORNER_STICKER_TO_LETTER, EDGE_STICKER_TO_LETTER,
  type PieceType, canonicalLettersFor, stickerMapFor, stickerToLetterFor,
} from './stickerMap';

export type SolveOrder = 'ceec' | 'ecce';

/**
 * Piece indices that cannot be targets for `buffer`: the buffer's own piece plus the pieces of
 * every earlier buffer in float order (already solved by the time you reach this buffer).
 */
export function excludedPieces(buffer: string, type: PieceType, buffers: BufferOrder): Set<number> {
  const sm = stickerMapFor(type);
  const piece = sm[buffer]?.piece;
  if (piece === undefined) return new Set();
  const idx = buffers.rankOfPiece(piece, type);
  // An undeclared buffer excludes only its own piece.
  if (idx === null) return new Set([piece]);
  const out = new Set<number>();
  for (const name of buffers.order(type).slice(0, idx + 1)) {
    const p = sm[name]?.piece;
    if (p !== undefined) out.add(p);
  }
  return out;
}

/** Valid canonical letter -> sticker map for `buffer`: the master minus the excluded pieces. */
export function letterMapFor(
  buffer: string, type: PieceType, buffers: BufferOrder,
): Record<string, string> {
  const excluded = excludedPieces(buffer, type, buffers);
  const sm = stickerMapFor(type);
  const out: Record<string, string> = {};
  for (const [letter, sticker] of Object.entries(canonicalLettersFor(type))) {
    const piece = sm[sticker]?.piece;
    if (piece === undefined || !excluded.has(piece)) out[letter] = sticker;
  }
  return out;
}

/** Valid sticker -> canonical letter map for `buffer` (generation only; labelling uses the masters). */
export function reverseLetterMapFor(
  buffer: string, type: PieceType, buffers: BufferOrder,
): Record<string, string> {
  const out: Record<string, string> = {};
  for (const [letter, sticker] of Object.entries(letterMapFor(buffer, type, buffers))) {
    out[sticker] = letter;
  }
  return out;
}

/**
 * Cached canonical-letter -> display-letter maps. Rebuilt on scheme edits, never per lookup —
 * the analyzer and the alg tables hit these in loops.
 */
export interface LetterTables {
  cornerDisplay: Record<string, string>;
  edgeDisplay: Record<string, string>;
}

export function makeLetterTables(
  cornerLetters: Record<string, string>,
  edgeLetters: Record<string, string>,
): LetterTables {
  const build = (
    canonical: Readonly<Record<string, string>>,
    scheme: Record<string, string>,
  ): Record<string, string> => {
    const out: Record<string, string> = {};
    // A sticker missing from the user's scheme falls back to its canonical letter.
    for (const [letter, sticker] of Object.entries(canonical)) out[letter] = scheme[sticker] ?? letter;
    return out;
  };
  return {
    cornerDisplay: build(CANONICAL_CORNER_LETTERS, cornerLetters),
    edgeDisplay: build(CANONICAL_EDGE_LETTERS, edgeLetters),
  };
}

export const IDENTITY_LETTER_TABLES = makeLetterTables(
  CORNER_STICKER_TO_LETTER, EDGE_STICKER_TO_LETTER,
);

function remapWith(letters: string, map: Record<string, string>): string {
  let out = '';
  for (const ch of letters) out += map[ch] ?? ch;
  return out;
}

/**
 * A sticker's DISPLAY letter — sticker -> canonical letter -> the user's letter.
 *
 * The reconstruction analyzer labels with these: its output is pure presentation, never
 * stored, so it reads in whatever scheme the user has today. Returns null for a sticker the
 * canonical scheme does not letter.
 */
export function displayLetterForSticker(
  sticker: string, type: PieceType, tables: LetterTables,
): string | null {
  const canonical = stickerToLetterFor(type)[sticker];
  if (canonical === undefined) return null;
  const map = type === 'edge' ? tables.edgeDisplay : tables.cornerDisplay;
  return map[canonical] ?? canonical;
}

export function displayCorners(letters: string, tables: LetterTables): string {
  return remapWith(letters, tables.cornerDisplay);
}

export function displayEdges(letters: string, tables: LetterTables): string {
  return remapWith(letters, tables.edgeDisplay);
}

/**
 * Piece-kind dispatch. Parity letters follow the solve order's buffer kind
 * (CEEC = corner letters, ECCE = edge letters).
 */
export function displayRemap(
  letters: string, type: PieceType, parityOrder: SolveOrder, tables: LetterTables,
): string {
  switch (type) {
    case 'edge':
    case 'edgeTwist':
      return displayEdges(letters, tables);
    case 'parity':
      return parityOrder === 'ceec' ? displayCorners(letters, tables) : displayEdges(letters, tables);
    default:
      return displayCorners(letters, tables);
  }
}

/**
 * Display remap for a stored-times pair, dispatched by TimesStorage category. Parity's letter
 * kind is recovered from the buffer key's leading buffer name: 3 characters = a corner buffer.
 */
export function displayForCategory(
  category: string, buffer: string, letters: string, tables: LetterTables,
): string {
  switch (category) {
    case 'edges BLD':
    case 'edges BLD twists':
      return displayEdges(letters, tables);
    case 'parity': {
      const bufferName = buffer.split(' ')[0] ?? '';
      return bufferName.length === 3
        ? displayCorners(letters, tables)
        : displayEdges(letters, tables);
    }
    default:
      return displayCorners(letters, tables);
  }
}

/**
 * What a training case is labelled with on screen, plus the plain pair its memo word is keyed
 * by. The two differ only for the case types whose label carries an extra letter (LTCT) or is
 * rewritten (buffer 2-twists) — a memo lookup on the rendered text would miss, which is why
 * these are two fields and not one string.
 */
export interface CaseLabel {
  text: string;
  memoPair: string;
}

/** Looks up a memo word in the user's DISPLAY letters, falling back to the bare pair. */
export function memoWord(pair: string, memoWords: Record<string, string>): string {
  return memoWords[pair] ?? pair;
}
