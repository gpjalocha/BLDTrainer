/**
 * Port of the `StickerMap` / `LetterStickers` / `BLDBuffers` tables in
 * `BLDTrainer/Models/BLDData.swift`.
 *
 * Sticker name (e.g. "UFR") <-> (pieceIndex, orientationIndex).
 */

export type PieceType =
  | 'corner' | 'edge' | 'ltct' | 'corner3Twist' | 'corner2Twist' | 'edgeTwist' | 'parity';

/** The fixed-buffer case-table types — everything except plain corners/edges. */
export function usesCaseTable(type: PieceType): boolean {
  return type !== 'corner' && type !== 'edge';
}

export interface StickerRef {
  piece: number;
  orientation: number;
}

export const EDGE_STICKERS: Readonly<Record<string, StickerRef>> = Object.freeze({
  UR: { piece: 0, orientation: 0 }, UF: { piece: 1, orientation: 0 },
  UL: { piece: 2, orientation: 0 }, UB: { piece: 3, orientation: 0 },
  DR: { piece: 4, orientation: 0 }, DF: { piece: 5, orientation: 0 },
  DL: { piece: 6, orientation: 0 }, DB: { piece: 7, orientation: 0 },
  FR: { piece: 8, orientation: 0 }, FL: { piece: 9, orientation: 0 },
  BL: { piece: 10, orientation: 0 }, BR: { piece: 11, orientation: 0 },
  RU: { piece: 0, orientation: 1 }, FU: { piece: 1, orientation: 1 },
  LU: { piece: 2, orientation: 1 }, BU: { piece: 3, orientation: 1 },
  RD: { piece: 4, orientation: 1 }, FD: { piece: 5, orientation: 1 },
  LD: { piece: 6, orientation: 1 }, BD: { piece: 7, orientation: 1 },
  RF: { piece: 8, orientation: 1 }, LF: { piece: 9, orientation: 1 },
  LB: { piece: 10, orientation: 1 }, RB: { piece: 11, orientation: 1 },
});

export const CORNER_STICKERS: Readonly<Record<string, StickerRef>> = Object.freeze({
  UFR: { piece: 0, orientation: 0 }, UFL: { piece: 1, orientation: 0 },
  UBL: { piece: 2, orientation: 0 }, UBR: { piece: 3, orientation: 0 },
  DFR: { piece: 4, orientation: 0 }, DFL: { piece: 5, orientation: 0 },
  DBL: { piece: 6, orientation: 0 }, DBR: { piece: 7, orientation: 0 },
  RFU: { piece: 0, orientation: 1 }, FLU: { piece: 1, orientation: 1 },
  LBU: { piece: 2, orientation: 1 }, BRU: { piece: 3, orientation: 1 },
  FDR: { piece: 4, orientation: 1 }, LDF: { piece: 5, orientation: 1 },
  BDL: { piece: 6, orientation: 1 }, RBD: { piece: 7, orientation: 1 },
  FRU: { piece: 0, orientation: 2 }, LFU: { piece: 1, orientation: 2 },
  BLU: { piece: 2, orientation: 2 }, RBU: { piece: 3, orientation: 2 },
  RDF: { piece: 4, orientation: 2 }, FDL: { piece: 5, orientation: 2 },
  LBD: { piece: 6, orientation: 2 }, BDR: { piece: 7, orientation: 2 },
});

function reverseMap(m: Readonly<Record<string, StickerRef>>): Record<number, Record<number, string>> {
  const out: Record<number, Record<number, string>> = {};
  for (const [name, ref] of Object.entries(m)) {
    (out[ref.orientation] ??= {})[ref.piece] = name;
  }
  return out;
}

/** [orientationIndex][pieceIndex] -> sticker name. */
export const EDGE_STICKERS_REV = reverseMap(EDGE_STICKERS);
export const CORNER_STICKERS_REV = reverseMap(CORNER_STICKERS);

export function stickerMapFor(type: PieceType): Readonly<Record<string, StickerRef>> {
  return type === 'edge' ? EDGE_STICKERS : CORNER_STICKERS;
}

export function stickerRevFor(type: PieceType): Record<number, Record<number, string>> {
  return type === 'edge' ? EDGE_STICKERS_REV : CORNER_STICKERS_REV;
}

/**
 * The same physical sticker rotated one orientation step: DF->FD->DF; UFR->RFU->FRU->UFR.
 * Backs the Settings buffer chips' rotate button.
 */
export function rotatedSticker(sticker: string, type: PieceType): string {
  const ref = stickerMapFor(type)[sticker];
  if (!ref) return sticker;
  const n = type === 'edge' ? 2 : 3;
  return stickerRevFor(type)[(ref.orientation + 1) % n]?.[ref.piece] ?? sticker;
}

// MARK: - Canonical lettering
//
// These are the CANONICAL letters — the permanent identity of every case. Storage keys,
// case generation and menu selection sets live in canonical letters forever, so a user
// scheme edit never touches recorded data. The user's own scheme is a pure display layer.

export const CANONICAL_CORNER_LETTERS: Readonly<Record<string, string>> = Object.freeze({
  A: 'UBL', B: 'UFL', C: 'UBR', D: 'LBU', E: 'DFR',
  F: 'DFL', G: 'DBL', H: 'DBR', I: 'BRU', J: 'FLU',
  K: 'FDL', L: 'FDR', M: 'BLU', P: 'BDL', O: 'BDR',
  R: 'LBD', S: 'RBU', T: 'RDF', U: 'RBD', W: 'LFU', Z: 'LDF',
  X: 'UFR', Y: 'RFU', Q: 'FRU', // UFR buffer piece's own stickers
});

export const CANONICAL_EDGE_LETTERS: Readonly<Record<string, string>> = Object.freeze({
  A: 'UB', B: 'UL', C: 'UR', D: 'LB', E: 'DF',
  F: 'DL', G: 'DB', H: 'DR', I: 'RU', J: 'FL',
  K: 'FD', L: 'FR', M: 'BU', N: 'BR', O: 'BD',
  P: 'BL', R: 'LD', S: 'RF', T: 'RD', U: 'RB',
  W: 'LU', Z: 'LF',
  X: 'UF', Q: 'FU', // UF buffer piece's own stickers
});

function invert(m: Readonly<Record<string, string>>): Record<string, string> {
  const out: Record<string, string> = {};
  for (const [k, v] of Object.entries(m)) out[v] = k;
  return out;
}

/** Sticker -> canonical letter. Also the seed for a fresh install's display scheme. */
export const CORNER_STICKER_TO_LETTER = invert(CANONICAL_CORNER_LETTERS);
export const EDGE_STICKER_TO_LETTER = invert(CANONICAL_EDGE_LETTERS);

export function canonicalLettersFor(type: PieceType): Readonly<Record<string, string>> {
  return type === 'edge' ? CANONICAL_EDGE_LETTERS : CANONICAL_CORNER_LETTERS;
}

export function stickerToLetterFor(type: PieceType): Record<string, string> {
  return type === 'edge' ? EDGE_STICKER_TO_LETTER : CORNER_STICKER_TO_LETTER;
}

// MARK: - Buffers

/** Fresh-install defaults (also the fallback when a persisted list decodes empty). */
export const DEFAULT_EDGE_BUFFERS = ['UF', 'UB', 'UR', 'UL', 'FR', 'FL', 'FD', 'BR', 'DB'];
export const DEFAULT_CORNER_BUFFERS = ['UFR', 'UBR'];

/**
 * Buffer helpers. Entries are ORIENTED sticker names — the user may store any orientation of
 * a buffer ("UF" vs "FU"), so every consumer must match by PIECE, never by string compare.
 */
export class BufferOrder {
  constructor(
    readonly edges: readonly string[] = DEFAULT_EDGE_BUFFERS,
    readonly corners: readonly string[] = DEFAULT_CORNER_BUFFERS,
  ) {}

  order(type: PieceType): readonly string[] {
    return type === 'edge' ? this.edges : this.corners;
  }

  /** Buffer-priority index of a physical piece (null = not a declared buffer). */
  rankOfPiece(piece: number, type: PieceType): number | null {
    const sm = stickerMapFor(type);
    const i = this.order(type).findIndex((s) => sm[s]?.piece === piece);
    return i < 0 ? null : i;
  }

  /** Buffer-priority index of a sticker's piece (null = not a declared buffer). */
  rankOf(sticker: string, type: PieceType): number | null {
    const piece = stickerMapFor(type)[sticker]?.piece;
    if (piece === undefined) return null;
    return this.rankOfPiece(piece, type);
  }

  /** Whether `sticker` is (any orientation of) the main buffer piece. */
  isMainBuffer(sticker: string, type: PieceType): boolean {
    return this.rankOf(sticker, type) === 0;
  }
}
