/**
 * Port of `BLDTrainer/Models/BLDPairGenerator.swift` — pairs and their expected `CubeState`
 * targets for every training type.
 *
 * One deliberate difference from the Swift original: where Swift iterated a `Dictionary` (an
 * unordered collection) to collect valid letters, this walks the canonical tables in their
 * declaration order. Generation is therefore deterministic here and was not in Swift. Nothing
 * depended on the arbitrary order — single-pair generation shuffles its output, and the
 * marathon pool is either fully enumerated or drawn from by an explicit ranking.
 */

import { CubeState } from '../cube/CubeState';
import { letterMapFor, reverseLetterMapFor, type SolveOrder } from './letters';
import {
  BufferOrder, CANONICAL_CORNER_LETTERS, CORNER_STICKERS, CORNER_STICKERS_REV,
  CORNER_STICKER_TO_LETTER, EDGE_STICKERS, EDGE_STICKERS_REV, EDGE_STICKER_TO_LETTER,
  type PieceType, type StickerRef, stickerMapFor,
} from './stickerMap';

export type Rng = () => number;

/** Fisher-Yates, matching `Array.shuffled()`. */
export function shuffled<T>(items: readonly T[], rng: Rng = Math.random): T[] {
  const out = items.slice();
  for (let i = out.length - 1; i > 0; i--) {
    const j = Math.floor(rng() * (i + 1));
    [out[i], out[j]] = [out[j]!, out[i]!];
  }
  return out;
}

// MARK: - Cycle application (mirrors JS cornerMultiply / edgesMultiply)

/** Apply a 3-cycle given as (piece, orientation) triples: orbit[0] -> orbit[1] -> orbit[2] -> orbit[0]. */
function applyCornerCycle(state: CubeState, orbit: readonly StickerRef[]): void {
  const from = orbit.map((o) => o.piece);
  const to = [from[1]!, from[2]!, from[0]!];
  const ori = orbit.map((o) => o.orientation);
  const orDelta = [
    (3 - ori[0]! + ori[1]!) % 3,
    (3 - ori[1]! + ori[2]!) % 3,
    (3 + ori[0]! - ori[2]!) % 3,
  ];
  const cp = state.cp.slice();
  const co = state.co.slice();
  for (let k = 0; k < 3; k++) {
    cp[to[k]!] = state.cp[from[k]!]!;
    co[to[k]!] = (state.co[from[k]!]! + orDelta[k]!) % 3;
  }
  state.cp = cp;
  state.co = co;
}

function applyEdgeCycle(state: CubeState, orbit: readonly StickerRef[]): void {
  const from = orbit.map((o) => o.piece);
  const to = [from[1]!, from[2]!, from[0]!];
  const ori = orbit.map((o) => o.orientation);
  const orDelta = [
    (2 - ori[0]! + ori[1]!) % 2,
    (2 - ori[1]! + ori[2]!) % 2,
    (2 + ori[0]! - ori[2]!) % 2,
  ];
  const ep = state.ep.slice();
  const eo = state.eo.slice();
  for (let k = 0; k < 3; k++) {
    ep[to[k]!] = state.ep[from[k]!]!;
    eo[to[k]!] = (state.eo[from[k]!]! + orDelta[k]!) % 2;
  }
  state.ep = ep;
  state.eo = eo;
}

/** Two-sticker swap: the piece under `a` lands where `b` points and vice versa. */
function applyCornerSwap(state: CubeState, a: StickerRef, b: StickerRef): void {
  state.cp[b.piece] = a.piece;
  state.co[b.piece] = (b.orientation - a.orientation + 3) % 3;
  state.cp[a.piece] = b.piece;
  state.co[a.piece] = (a.orientation - b.orientation + 3) % 3;
}

function applyEdgeSwap(state: CubeState, a: StickerRef, b: StickerRef): void {
  state.ep[b.piece] = a.piece;
  state.eo[b.piece] = (b.orientation - a.orientation + 2) % 2;
  state.ep[a.piece] = b.piece;
  state.eo[a.piece] = (a.orientation - b.orientation + 2) % 2;
}

// MARK: - 3-cycles

export function permuteCycleCorners(buffer: string, cycle: string, buffers: BufferOrder): CubeState {
  const bufSticker = CORNER_STICKERS[buffer];
  if (!bufSticker) return new CubeState();
  const map = letterMapFor(buffer, 'corner', buffers);
  const letters = [...cycle];
  if (letters.length !== 2) return new CubeState();
  const st1 = CORNER_STICKERS[map[letters[0]!] ?? ''];
  const st2 = CORNER_STICKERS[map[letters[1]!] ?? ''];
  if (!st1 || !st2) return new CubeState();
  const state = new CubeState();
  applyCornerCycle(state, [bufSticker, st1, st2]);
  return state;
}

export function permuteCycleEdges(buffer: string, cycle: string, buffers: BufferOrder): CubeState {
  const bufSticker = EDGE_STICKERS[buffer];
  if (!bufSticker) return new CubeState();
  const map = letterMapFor(buffer, 'edge', buffers);
  const letters = [...cycle];
  if (letters.length !== 2) return new CubeState();
  const st1 = EDGE_STICKERS[map[letters[0]!] ?? ''];
  const st2 = EDGE_STICKERS[map[letters[1]!] ?? ''];
  if (!st1 || !st2) return new CubeState();
  const state = new CubeState();
  applyEdgeCycle(state, [bufSticker, st1, st2]);
  return state;
}

/**
 * Piece indices a pair may not touch: the buffer's own piece, plus — for edges — every earlier
 * FLOAT buffer (the mains are handled by the caller's letter map).
 */
function ignoredPieces(buffer: string, type: PieceType, buffers: BufferOrder): Set<number> {
  const sm = stickerMapFor(type);
  const ignore = new Set<number>();
  const bufPiece = sm[buffer]?.piece;
  if (bufPiece !== undefined) ignore.add(bufPiece);
  if (type === 'edge' && bufPiece !== undefined) {
    const floatOrder = buffers.edges.slice(1);
    const bufIdx = floatOrder.findIndex((s) => sm[s]?.piece === bufPiece);
    if (bufIdx >= 0) {
      for (let i = 0; i < bufIdx; i++) {
        const p = sm[floatOrder[i]!]?.piece;
        if (p !== undefined) ignore.add(p);
      }
    }
  }
  return ignore;
}

function validLettersFor(buffer: string, type: PieceType, buffers: BufferOrder, ignore: Set<number>): string[] {
  const sm = stickerMapFor(type);
  const reverse = reverseLetterMapFor(buffer, type, buffers);
  const out: string[] = [];
  for (const [stickerName, ref] of Object.entries(sm)) {
    if (ignore.has(ref.piece)) continue;
    const letter = reverse[stickerName];
    if (letter && !out.includes(letter)) out.push(letter);
  }
  return out;
}

/** All valid pairs for a buffer + first target, shuffled — `["AJ", "JA", "AB", "BA", ...]`. */
export function generatePairs(
  type: PieceType, buffer: string, firstTarget: string, buffers: BufferOrder, rng: Rng = Math.random,
): string[] {
  const sm = stickerMapFor(type);
  const map = letterMapFor(buffer, type, buffers);
  const ignore = ignoredPieces(buffer, type, buffers);
  const ftPiece = sm[map[firstTarget] ?? '']?.piece;
  if (ftPiece !== undefined) ignore.add(ftPiece);

  const pairs: string[] = [];
  for (const letter of validLettersFor(buffer, type, buffers, ignore)) {
    pairs.push(firstTarget + letter, letter + firstTarget);
  }
  return shuffled(pairs, rng);
}

/** Every valid marathon pair for this buffer, in generation order (no shuffle, no limit). */
export function marathonPool(type: PieceType, buffer: string, buffers: BufferOrder): string[] {
  const sm = stickerMapFor(type);
  const map = letterMapFor(buffer, type, buffers);
  const ignore = ignoredPieces(buffer, type, buffers);
  const validLetters = validLettersFor(buffer, type, buffers, ignore);

  const pairs: string[] = [];
  for (const fe of validLetters) {
    for (const se of validLetters) {
      const fSticker = sm[map[fe] ?? ''];
      const sSticker = sm[map[se] ?? ''];
      if (!fSticker || !sSticker) continue;
      if (ignore.has(fSticker.piece) || ignore.has(sSticker.piece)) continue;
      if (fSticker.piece === sSticker.piece) continue;
      pairs.push(fe + se);
    }
  }
  return pairs;
}

export function generateAllPairs(
  type: PieceType, buffer: string, count: number, buffers: BufferOrder, rng: Rng = Math.random,
): string[] {
  return shuffled(marathonPool(type, buffer, buffers), rng).slice(0, count);
}

// MARK: - LTCT

export interface LTCTCase {
  pair: string;
  state: CubeState;
  /** "UU" / "UD" / "DU" / "DD" — where the target corner and the twist corner sit. */
  subset: string;
}

/**
 * The expected state for one LTCT case: buffer(0) <-> target corner swap, corner orientations,
 * and the UF(ep=1) <-> UR(ep=0) edge swap that always accompanies it.
 */
export function ltctState(
  targetIdx: number, twistIdx: number, twistDir: number, targetTwist: number,
): CubeState | null {
  if (targetIdx === twistIdx) return null;
  if (!CORNER_STICKERS_REV[targetTwist]?.[targetIdx]) return null;
  if (!CORNER_STICKERS_REV[(3 - twistDir) % 3]?.[twistIdx]) return null;

  const state = new CubeState();
  state.ep[0] = 1;
  state.ep[1] = 0;
  state.cp[0] = targetIdx;
  state.cp[targetIdx] = 0;
  state.co[0] = (6 - targetTwist - twistDir) % 3;
  state.co[targetIdx] = targetTwist;
  state.co[twistIdx] = twistDir;
  return state;
}

export function generateLTCTCases(subsets?: ReadonlySet<string>): LTCTCase[] {
  const seen = new Set<string>();
  const result: LTCTCase[] = [];
  for (let i = 1; i < 8; i++) {
    for (let j = 1; j < 8; j++) {
      if (j === i) continue;
      for (let twistDir = 1; twistDir <= 2; twistDir++) {
        for (let targetTwist = 0; targetTwist <= 2; targetTwist++) {
          const state = ltctState(i, j, twistDir, targetTwist);
          if (!state) continue;
          const subset = (i <= 3 ? 'U' : 'D') + (j <= 3 ? 'U' : 'D');
          if (subsets && !subsets.has(subset)) continue;
          const s0 = CORNER_STICKERS_REV[targetTwist]?.[i];
          const s1 = CORNER_STICKERS_REV[(3 - twistDir) % 3]?.[j];
          const l0 = s0 ? CORNER_STICKER_TO_LETTER[s0] : undefined;
          const l1 = s1 ? CORNER_STICKER_TO_LETTER[s1] : undefined;
          if (!l0 || !l1) continue;
          const pair = l0 + l1;
          if (seen.has(pair)) continue;
          seen.add(pair);
          result.push({ pair, state, subset });
        }
      }
    }
  }
  return result;
}

// MARK: - Corner 3-twist

export interface Corner3TwistCase {
  pair: string;
  state: CubeState;
  /** "UU" / "UD" / "DD" — layers of the two non-buffer corners. */
  subset: string;
}

export function corner3TwistState(i: number, j: number, twistDir: number): CubeState | null {
  if (i === j || i < 1 || i > 7 || j < 1 || j > 7) return null;
  const state = new CubeState();
  state.co[0] = twistDir; // buffer piece (UFR = index 0)
  state.co[i] = twistDir;
  state.co[j] = twistDir;
  return state;
}

export function generateCorner3TwistCases(subsets?: ReadonlySet<string>): Corner3TwistCase[] {
  const result: Corner3TwistCase[] = [];
  for (let i = 1; i < 8; i++) {
    for (let j = i + 1; j < 8; j++) {
      const subset = (i <= 3 ? 'U' : 'D') + (j <= 3 ? 'U' : 'D');
      if (subsets && !subsets.has(subset)) continue;
      for (let twistDir = 1; twistDir <= 2; twistDir++) {
        const state = corner3TwistState(i, j, twistDir);
        if (!state) continue;
        const ori = (3 - twistDir) % 3;
        const s0 = CORNER_STICKERS_REV[ori]?.[i];
        const s1 = CORNER_STICKERS_REV[ori]?.[j];
        const l0 = s0 ? CORNER_STICKER_TO_LETTER[s0] : undefined;
        const l1 = s1 ? CORNER_STICKER_TO_LETTER[s1] : undefined;
        if (!l0 || !l1) continue;
        result.push({ pair: l0 + l1, state, subset });
      }
    }
  }
  return result;
}

// MARK: - Corner 2-twist

export interface Corner2TwistCase {
  pair: string;
  state: CubeState;
  subset: string;
}

/**
 * Label letter for a corner twisted in place by `twistDir` (1 = CW, 2 = CCW): the SHOOTING
 * TARGET sticker `cornersRev[(3-twistDir)%3][index]`, not where the U/D sticker sits. The
 * buffer (UFR, index 0) is the exception — always its own UFR letter.
 */
export function corner2TwistLetter(cornerIndex: number, twistDir: number): string {
  const sticker = cornerIndex === 0 ? 'UFR' : CORNER_STICKERS_REV[3 - twistDir]?.[cornerIndex];
  return (sticker ? CORNER_STICKER_TO_LETTER[sticker] : undefined) ?? '_';
}

export function generateCorner2TwistCases(subsets?: ReadonlySet<string>): Corner2TwistCase[] {
  const result: Corner2TwistCase[] = [];
  for (let i = 0; i < 8; i++) {
    for (let j = i + 1; j < 8; j++) {
      const subset = (i <= 3 ? 'U' : 'D') + (j <= 3 ? 'U' : 'D');
      if (subsets && !subsets.has(subset)) continue;
      for (const [di, dj] of [[1, 2], [2, 1]] as const) {
        const state = new CubeState();
        state.co[i] = di;
        state.co[j] = dj;
        result.push({
          pair: corner2TwistLetter(i, di) + corner2TwistLetter(j, dj),
          state,
          subset,
        });
      }
    }
  }
  return result;
}

// MARK: - Edge twist

export interface EdgeTwistCase {
  pair: string;
  state: CubeState;
}

/**
 * Label letter for a flipped edge: its oriented-side sticker (U for U-layer, D for D-layer,
 * F/B for the E slice) — exactly the orientation-0 stickers.
 */
export function edgeTwistLetter(edgeIndex: number): string {
  const sticker = EDGE_STICKERS_REV[0]?.[edgeIndex];
  return (sticker ? EDGE_STICKER_TO_LETTER[sticker] : undefined) ?? '_';
}

export function generateEdgeTwistCases(): EdgeTwistCase[] {
  const bufferIndex = EDGE_STICKERS['UF']?.piece ?? 1;
  const result: EdgeTwistCase[] = [];
  for (let i = 0; i < 12; i++) {
    for (let j = i + 1; j < 12; j++) {
      const state = new CubeState();
      state.eo[i] = 1;
      state.eo[j] = 1;
      // The buffer leads the label when involved; otherwise piece-index order.
      const [a, b] = j === bufferIndex ? [j, i] : [i, j];
      result.push({ pair: edgeTwistLetter(a!) + edgeTwistLetter(b!), state });
    }
  }
  return result;
}

// MARK: - Parity

export function paritySwapOptions(order: SolveOrder): string[] {
  return order === 'ceec'
    ? ['UF-UR', 'UL-UB', 'UR-UL', 'UF-UB', 'UF-UL', 'UB-UR']
    : ['UFR-UBR', 'UFR-UBL', 'UFR-UFL', 'UFL-UBR', 'UBR-UBL', 'UFL-UBL'];
}

export function parityBufferOptions(order: SolveOrder, buffers: BufferOrder): readonly string[] {
  return order === 'ceec' ? buffers.corners : buffers.edges;
}

export interface ParityCase {
  /** A single letter — parity has exactly one last target. */
  letter: string;
  state: CubeState;
}

export function parityState(
  order: SolveOrder, buffer: string, swap: string, letter: string, buffers: BufferOrder,
): CubeState | null {
  const parts = swap.split('-');
  if (parts.length !== 2) return null;
  const state = new CubeState();
  if (order === 'ceec') {
    const buf = CORNER_STICKERS[buffer];
    const targetName = letterMapFor(buffer, 'corner', buffers)[letter];
    const target = targetName ? CORNER_STICKERS[targetName] : undefined;
    const e1 = EDGE_STICKERS[parts[0]!];
    const e2 = EDGE_STICKERS[parts[1]!];
    if (!buf || !target || !e1 || !e2) return null;
    applyCornerSwap(state, buf, target);
    applyEdgeSwap(state, e1, e2);
  } else {
    const buf = EDGE_STICKERS[buffer];
    const targetName = letterMapFor(buffer, 'edge', buffers)[letter];
    const target = targetName ? EDGE_STICKERS[targetName] : undefined;
    const c1 = CORNER_STICKERS[parts[0]!];
    const c2 = CORNER_STICKERS[parts[1]!];
    if (!buf || !target || !c1 || !c2) return null;
    applyEdgeSwap(state, buf, target);
    applyCornerSwap(state, c1, c2);
  }
  return state;
}

export function generateParityCases(
  order: SolveOrder, buffer: string, swap: string, buffers: BufferOrder,
): ParityCase[] {
  const type: PieceType = order === 'ceec' ? 'corner' : 'edge';
  const letters = Object.keys(letterMapFor(buffer, type, buffers)).sort();
  const out: ParityCase[] = [];
  for (const letter of letters) {
    const state = parityState(order, buffer, swap, letter, buffers);
    if (state) out.push({ letter, state });
  }
  return out;
}

// MARK: - Case label letters (display only)

/**
 * The canonical letter of the U/D sticker of the corner a letter names — the orientation-0
 * facelet of that letter's piece, i.e. where its U/D sticker belongs.
 */
export function cornerHomeLetter(letter: string): string | undefined {
  const sticker = CANONICAL_CORNER_LETTERS[letter];
  const piece = sticker ? CORNER_STICKERS[sticker]?.piece : undefined;
  if (piece === undefined) return undefined;
  const home = CORNER_STICKERS_REV[0]?.[piece];
  return home ? CORNER_STICKER_TO_LETTER[home] : undefined;
}

/** A buffer-involving 2-twist pair rewritten as the two targets on the non-buffer corner. */
function corner2TwistLabelPair(pair: string): string | null {
  const letters = [...pair];
  if (letters.length !== 2) return null;
  const bufferSticker = CANONICAL_CORNER_LETTERS[letters[0]!];
  if (!bufferSticker || CORNER_STICKERS[bufferSticker]?.piece !== 0) return null;
  const home = cornerHomeLetter(letters[1]!);
  if (!home) return null;
  return letters[1]! + home;
}

/**
 * The letters a case is LABELLED with, derived from its canonical stored pair. Display only —
 * the stored pair stays the case's identity, so nothing here needs a data migration.
 *
 * LTCT gains a third letter (the twisted corner's home sticker: "AJ" displays "AJ B"), and a
 * corner 2-twist involving the buffer is rewritten to the two targets on the one other corner
 * ("XJ" -> "JB").
 */
export function labelLetters(pair: string, type: PieceType): { pair: string; extra?: string } {
  switch (type) {
    case 'ltct': {
      if ([...pair].length !== 2) return { pair };
      const extra = cornerHomeLetter(pair[pair.length - 1]!);
      return extra ? { pair, extra } : { pair };
    }
    case 'corner2Twist':
      return { pair: corner2TwistLabelPair(pair) ?? pair };
    default:
      return { pair };
  }
}

// MARK: - Expected states

export function expectedState(
  type: PieceType, buffer: string, pair: string, buffers: BufferOrder,
): CubeState | null {
  if ([...pair].length !== 2) return null;
  if (type === 'corner') return permuteCycleCorners(buffer, pair, buffers);
  if (type === 'edge') return permuteCycleEdges(buffer, pair, buffers);
  return null; // the case-table types come from their dedicated generators
}

export function expectedStates(
  type: PieceType, buffer: string, pairs: readonly string[], buffers: BufferOrder,
): CubeState[] {
  const out: CubeState[] = [];
  for (const p of pairs) {
    const s = expectedState(type, buffer, p, buffers);
    if (s) out.push(s);
  }
  return out;
}

/**
 * The case state behind every one of `pairs`, keyed by the pair — the identity both the blddb
 * case->algs index and the user's alg store use. Built in ONE pass: the case-table generators
 * each produce their whole list, so asking them per pair would be quadratic.
 */
export function caseStates(
  category: string, buffer: string, pairs: readonly string[], buffers: BufferOrder,
): Record<string, CubeState> {
  const fromList = (list: readonly { pair: string; state: CubeState }[]): Record<string, CubeState> => {
    const out: Record<string, CubeState> = {};
    for (const c of list) out[c.pair] = c.state;
    return out;
  };
  switch (category) {
    case 'corners BLD':
    case 'edges BLD': {
      const type: PieceType = category === 'edges BLD' ? 'edge' : 'corner';
      const out: Record<string, CubeState> = {};
      for (const p of pairs) {
        const s = expectedState(type, buffer, p, buffers);
        if (s) out[p] = s;
      }
      return out;
    }
    case 'LTCT': return fromList(generateLTCTCases());
    case 'corners BLD 3-twists': return fromList(generateCorner3TwistCases());
    case 'corners BLD 2-twists': return fromList(generateCorner2TwistCases());
    case 'edges BLD twists': return fromList(generateEdgeTwistCases());
    case 'parity': {
      const sep = buffer.indexOf(' ');
      if (sep < 0) return {};
      const bufferName = buffer.slice(0, sep);
      const swap = buffer.slice(sep + 1);
      const order: SolveOrder = bufferName.length === 3 ? 'ceec' : 'ecce';
      const out: Record<string, CubeState> = {};
      for (const c of generateParityCases(order, bufferName, swap, buffers)) out[c.letter] = c.state;
      return out;
    }
    default: return {};
  }
}
