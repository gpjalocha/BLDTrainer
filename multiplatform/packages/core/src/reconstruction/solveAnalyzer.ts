/**
 * Port of `BLDTrainer/Models/SolveAnalyzer.swift` — splits a recorded solve's move stream into
 * the BLD algs the user executed.
 *
 * The shape of the search, in order:
 *   1. the whole block is one recognised alg (but never a "last resort" type, below);
 *   2. a CLEAN boundary at depth 0, validated by trial-analyzing the remainder;
 *   3. validated cancelled-move splits at depths 1, 2 and 3 — shallowest first, so a seam is
 *      never described with more cancelled moves than it needs;
 *   4. the parity / LTCT / outside-buffer fallbacks;
 *   5. the unvalidated cancel searches (legacy behaviour);
 *   6. failing everything, one `mistake` block.
 *
 * LTCT and the no-buffer cycles are LAST RESORT (`isLastResortType`): an LTCT-signature state
 * is very often two simpler algs back to back (parity + corner 3-twist, corner 3-cycle +
 * parity), and a closed cycle outside every declared buffer is usually two buffer comms whose
 * buffer motion cancels out. Registering either eagerly mislabels a solve. Parity is deferred
 * the same way — an edge comm followed by a parity alg composes to a 2e2c parity signature —
 * with one guard: a parity-signature block is never split as a corner comm with 2+ cancelled
 * moves, because some genuine single parity algs falsely decompose exactly that way.
 *
 * Difference from Swift: buffers and the display lettering arrive as explicit options rather
 * than through global singletons, so an analysis can be run against a given configuration
 * (which is what makes the golden-vector tests possible) instead of whatever the app happens
 * to be set to.
 */

import { CubeState } from '../cube/CubeState';
import {
  BufferOrder, CORNER_STICKERS_REV, EDGE_STICKERS_REV, type PieceType,
} from '../bld/stickerMap';
import {
  IDENTITY_LETTER_TABLES, displayLetterForSticker, type LetterTables,
} from '../bld/letters';

// MARK: - Result types

/**
 * `letters` are in the user's DISPLAY scheme — analysis output is pure presentation, never
 * stored, so it labels with whatever scheme the user reads today. `buffer` is the home sticker
 * of the buffer the cycle runs from; compare against the buffer order's head to tell a main
 * buffer from a floating one.
 */
export type AlgType =
  | { kind: 'edgeCycle'; letters: string; stickers: string; buffer: string }
  | { kind: 'cornerCycle'; letters: string; stickers: string; buffer: string }
  /**
   * No declared buffer in the cycle. `letters` is closed-cycle notation — the pieces in order
   * plus the first repeated, e.g. "BGEB"; `stickers` is the three cycle stickers.
   */
  | { kind: 'edgeCycleNoBuffer'; letters: string; stickers: string }
  | { kind: 'cornerCycleNoBuffer'; letters: string; stickers: string }
  | { kind: 'edgeTwist'; stickers: string }
  | { kind: 'cornerTwist'; stickers: string }
  | { kind: 'parity'; edgeStickers: string; cornerStickers: string }
  | { kind: 'corner3Twist' }
  | { kind: 'ltct' }
  | { kind: 'mistake' };

export interface AnalyzedAlg {
  readonly type: AlgType;
  readonly moves: readonly string[];
  readonly startTime: number;
  readonly endTime: number;
  readonly canceledMoves: string | null;
  /**
   * For each entry of `moves`, its index in the raw solve stream `analyze` was called with, or
   * null for a synthetic seam move inserted by a cancelled-move split.
   *
   * Parallel to `moves`, and sliced everywhere `times` is, so the two can never drift apart.
   * This is what lets a view map a raw-stream annotation — the DNF localizer's blamed move
   * indices — onto a row's rendering.
   */
  readonly rawIndices: readonly (number | null)[];
}

export interface AnalyzeOptions {
  buffers?: BufferOrder;
  letters?: LetterTables;
  depthOneSize?: number;
  /** Wall-clock cap in milliseconds. See `Deadline`. */
  timeLimitMs?: number;
}

interface Context {
  buffers: BufferOrder;
  letters: LetterTables;
  depthOneSize: number;
  expiresAt: number;
}

function expired(ctx: Context): boolean {
  return Date.now() > ctx.expiresAt;
}

// MARK: - Helpers

export function invAlg(moves: readonly string[]): string[] {
  return moves.slice().reverse().map((m) => {
    if (m.endsWith("'")) return m.slice(0, -1);
    if (m.endsWith('2')) return m;
    return `${m}'`;
  });
}

function applyMoves(moves: readonly string[], to: CubeState): CubeState {
  const s = to.clone();
  for (const m of moves) s.applyMoveString(m);
  return s;
}

function solved(): CubeState {
  return new CubeState();
}

/**
 * Element-wise diff count between two states: [#ep, #eo, #cp, #co]. Mirrors the JS original's
 * `stateCheck`/`checkDiff`.
 */
function jsDiff(a: CubeState, b: CubeState): [number, number, number, number] {
  let ep = 0;
  let eo = 0;
  let cp = 0;
  let co = 0;
  for (let i = 0; i < 12; i++) {
    if (a.ep[i] !== b.ep[i]) ep++;
    if (a.eo[i] !== b.eo[i]) eo++;
  }
  for (let i = 0; i < 8; i++) {
    if (a.cp[i] !== b.cp[i]) cp++;
    if (a.co[i] !== b.co[i]) co++;
  }
  return [ep, eo, cp, co];
}

/** Does a diff vector match any recognised single algorithm? */
function isKnownAlgDiff(d: readonly number[]): boolean {
  const [ep, eo, cp, co] = [d[0]!, d[1]!, d[2]!, d[3]!];
  if (ep === 0 && eo === 0 && cp === 0 && co === 0) return true; // solved
  if (ep === 3 && cp === 0 && co === 0) return true; // edge 3-cycle
  if (ep === 0 && cp === 3 && eo === 0) return true; // corner 3-cycle
  if (ep === 0 && eo === 2 && cp === 0 && co === 0) return true; // edge twist
  if (ep === 0 && eo === 0 && cp === 0 && co === 2) return true; // corner twist
  if (ep === 0 && eo === 0 && cp === 0 && co === 3) return true; // corner 3-twist
  if (ep === 2 && cp === 2) return true; // parity
  return false;
}

/** Heuristic LTCT signature: 2-edge cycle + 2-corner cycle + at least one corner twisted. */
function isLTCTDiff(d: readonly number[]): boolean {
  return d[0] === 2 && d[2] === 2 && d[3]! >= 1;
}

/**
 * Net states that are more often the COMPOSITION of two simpler buffer-anchored algs — with or
 * without cancelled moves at the seam — than something the user executed as one alg. Never
 * register one while a split, clean or cancelled, is still possible.
 */
function isLastResortType(t: AlgType): boolean {
  return t.kind === 'ltct' || t.kind === 'edgeCycleNoBuffer' || t.kind === 'cornerCycleNoBuffer';
}

/** For each displaced piece, in piece-index order, its current POSITION. */
function jsCycle(perm: readonly number[], n: number): number[] {
  const out: number[] = [];
  for (let piece = 0; piece < n; piece++) {
    const pos = perm.indexOf(piece);
    if (pos >= 0 && pos !== piece) out.push(pos);
  }
  return out;
}

// MARK: - Buffer ordering

/**
 * Priority of a piece's home position as a declared buffer — lower is a "mainer" buffer.
 *
 * Matches by PIECE, not by sticker string: the user's buffer list stores oriented names
 * ("FD", "RFU"), so an exact compare against the home sticker would miss them. Non-buffer
 * pieces rank after every buffer, keeping a stable index order among themselves, which is what
 * makes floating cases (neither piece a declared buffer) deterministic.
 */
function bufferRank(pieceIndex: number, type: PieceType, buffers: BufferOrder): number {
  const rank = buffers.rankOfPiece(pieceIndex, type);
  return rank ?? buffers.order(type).length + pieceIndex;
}

// MARK: - Case detection from state

export function detectAlgType(state: CubeState, ctx: Context): AlgType | null {
  const ec = state.edgeCycleIndices.length;
  const et = state.edgeTwistIndices.length;
  const cc = state.cornerCycleIndices.length;
  const ct = state.cornerTwistIndices.length;

  if (ec === 3 && et === 0 && cc === 0 && ct === 0) return detectEdgeCycle(state, ctx);
  if (ec === 0 && et === 0 && cc === 3 && ct === 0) return detectCornerCycle(state, ctx);
  if (ec === 0 && et === 2 && cc === 0 && ct === 0) {
    const s = state.edgeTwistIndices.map((i) => EDGE_STICKERS_REV[0]?.[i] ?? '?').join('-');
    return { kind: 'edgeTwist', stickers: s };
  }
  if (ec === 0 && et === 0 && cc === 0 && ct === 2) {
    const s = state.cornerTwistIndices.map((i) => CORNER_STICKERS_REV[0]?.[i] ?? '?').join('-');
    return { kind: 'cornerTwist', stickers: s };
  }
  if (ec === 2 && et === 0 && cc === 2 && ct === 0) return detectParity(state, ctx);
  if (ec === 0 && et === 0 && cc === 0 && ct === 3) return { kind: 'corner3Twist' };
  if (ec === 2 && cc === 2 && ct >= 1) return { kind: 'ltct' };
  return null;
}

function detectEdgeCycle(state: CubeState, ctx: Context): AlgType {
  let cycle = jsCycle(state.ep, 12);
  if (cycle.length !== 3) return { kind: 'edgeCycleNoBuffer', letters: '?', stickers: '?' };

  // The highest-priority declared buffer present in the cycle, so a cycle running from a
  // secondary (float) buffer is still lettered against that buffer's scheme.
  let bufPiece = cycle[0]!;
  for (const p of cycle) {
    if (bufferRank(p, 'edge', ctx.buffers) < bufferRank(bufPiece, 'edge', ctx.buffers)) bufPiece = p;
  }
  const bufInd = cycle.indexOf(bufPiece);

  if (bufferRank(bufPiece, 'edge', ctx.buffers) < ctx.buffers.edges.length && bufInd >= 0) {
    // Reorder so the buffer leads, then resolve the cycle direction.
    const next = cycle[(bufInd + 1) % 3]!;
    cycle = state.ep[cycle[bufInd]!] === next
      ? [cycle[bufInd]!, cycle[(bufInd + 2) % 3]!, cycle[(bufInd + 1) % 3]!]
      : [cycle[bufInd]!, cycle[(bufInd + 1) % 3]!, cycle[(bufInd + 2) % 3]!];
    const t0 = cycle[1]!;
    const t1 = cycle[2]!;
    const tw0 = state.eo[t0]!;
    const tw1 = (2 + state.eo[t1]! - tw0) % 2;
    const s0 = EDGE_STICKERS_REV[tw0]?.[t0] ?? '?';
    const s1 = EDGE_STICKERS_REV[tw1]?.[t1] ?? '?';
    const l0 = displayLetterForSticker(s0, 'edge', ctx.letters) ?? '?';
    const l1 = displayLetterForSticker(s1, 'edge', ctx.letters) ?? '?';
    const bufSticker = EDGE_STICKERS_REV[0]?.[bufPiece] ?? '?';
    return { kind: 'edgeCycle', letters: l0 + l1, stickers: `${s0}-${s1}`, buffer: bufSticker };
  }

  // Outside every declared buffer — closed-cycle notation, since there is no buffer to anchor
  // the pairs to.
  if (state.ep[cycle[0]!] !== cycle[1]) cycle = [cycle[0]!, cycle[2]!, cycle[1]!];
  const twists = [0, state.eo[cycle[0]!]!, (2 + state.eo[cycle[1]!]! - state.eo[cycle[0]!]!) % 2];
  const s = cycle.map((p, i) => EDGE_STICKERS_REV[twists[i]!]?.[p] ?? '?');
  const l = s.map((x) => displayLetterForSticker(x, 'edge', ctx.letters) ?? '?');
  return { kind: 'edgeCycleNoBuffer', letters: l.join('') + l[0]!, stickers: s.join('-') };
}

function detectCornerCycle(state: CubeState, ctx: Context): AlgType {
  let cycle = jsCycle(state.cp, 8);
  if (cycle.length !== 3) return { kind: 'cornerCycleNoBuffer', letters: '?', stickers: '?' };

  let bufPiece = cycle[0]!;
  for (const p of cycle) {
    if (bufferRank(p, 'corner', ctx.buffers) < bufferRank(bufPiece, 'corner', ctx.buffers)) {
      bufPiece = p;
    }
  }
  const bufInd = cycle.indexOf(bufPiece);

  if (bufferRank(bufPiece, 'corner', ctx.buffers) < ctx.buffers.corners.length && bufInd >= 0) {
    const next = cycle[(bufInd + 1) % 3]!;
    cycle = state.cp[cycle[bufInd]!] === next
      ? [cycle[bufInd]!, cycle[(bufInd + 2) % 3]!, cycle[(bufInd + 1) % 3]!]
      : [cycle[bufInd]!, cycle[(bufInd + 1) % 3]!, cycle[(bufInd + 2) % 3]!];
    const t0 = cycle[1]!;
    const t1 = cycle[2]!;
    const tw0 = state.co[t0]!;
    const tw1 = (3 + state.co[t1]! + tw0) % 3;
    const s0 = CORNER_STICKERS_REV[tw0]?.[t0] ?? '?';
    const s1 = CORNER_STICKERS_REV[tw1]?.[t1] ?? '?';
    const l0 = displayLetterForSticker(s0, 'corner', ctx.letters) ?? '?';
    const l1 = displayLetterForSticker(s1, 'corner', ctx.letters) ?? '?';
    const bufSticker = CORNER_STICKERS_REV[0]?.[bufPiece] ?? '?';
    return { kind: 'cornerCycle', letters: l0 + l1, stickers: `${s0}-${s1}`, buffer: bufSticker };
  }

  if (state.cp[cycle[0]!] !== cycle[1]) cycle = [cycle[0]!, cycle[2]!, cycle[1]!];
  const twists = [0, state.co[cycle[0]!]!, (3 + state.co[cycle[1]!]! - state.co[cycle[0]!]!) % 3];
  const s = cycle.map((p, i) => CORNER_STICKERS_REV[twists[i]!]?.[p] ?? '?');
  const l = s.map((x) => displayLetterForSticker(x, 'corner', ctx.letters) ?? '?');
  return { kind: 'cornerCycleNoBuffer', letters: l.join('') + l[0]!, stickers: s.join('-') };
}

/**
 * Each swapped pair is ordered buffer-first, then labelled exactly like a 3-cycle's
 * "buffer -> target": the leading piece by its HOME sticker, the other by the sticker the
 * buffer shoots to.
 *
 * The buffer's own sticker is what DEFINES the swap ("shoot UFR to <target>"), so it is always
 * the home one. Printing whatever orientation the state happened to leave it in named a
 * sticker nobody memorises — a UFR-FDL parity read as "RFU-FDL". The target then carries the
 * whole twist, which is exactly `co` at its home position: a swap built from stickers
 * (buf, oa) and (tgt, ob) leaves `co[tgt] = ob - oa`, so with the buffer at home the target
 * sticker is `cornersRev[co[tgt]]`. Edges follow the same rule through `eo`, which matters for
 * ECCE solves where the edge pair IS the buffer-to-target one.
 */
function detectParity(state: CubeState, ctx: Context): AlgType {
  const edC = state.edgeCycleIndices.slice()
    .sort((a, b) => bufferRank(a, 'edge', ctx.buffers) - bufferRank(b, 'edge', ctx.buffers));
  const corC = state.cornerCycleIndices.slice()
    .sort((a, b) => bufferRank(a, 'corner', ctx.buffers) - bufferRank(b, 'corner', ctx.buffers));
  const es = edC
    .map((p, i) => EDGE_STICKERS_REV[i === 0 ? 0 : state.eo[p]!]?.[p] ?? '?')
    .join('-');
  const cs = corC
    .map((p, i) => CORNER_STICKERS_REV[i === 0 ? 0 : state.co[p]!]?.[p] ?? '?')
    .join('-');
  return { kind: 'parity', edgeStickers: es, cornerStickers: cs };
}

// MARK: - Main entry point

/**
 * The default wall-clock cap for one `analyze` call.
 *
 * The split search is exponential on streams with an unparseable stretch (mistakes, DNFs):
 * every depth-0 boundary trial and every cancel probe re-analyzes the whole remainder
 * recursively, and on such streams they reject EVERYTHING while the final answer comes from
 * the cheap unvalidated fallbacks anyway. Measured in a release build: 3 comms + 12 random
 * moves = 7 s, 4 comms + 15 random = 22 s, longer = effectively forever. That was the Stats
 * tab's endless "Analyzing solve…".
 *
 * Past the deadline the analysis stays correct but degrades in two steps: first validated
 * probes stop (splits commit on the cheap checks alone), then the cancel-seam scans stop too
 * and a remaining garbage tail registers as one mistake block. Clean solves finish in about a
 * millisecond and never come near it.
 */
export const ANALYZER_TIME_LIMIT_MS = 1500;

const SINGLE_MOVES = [
  'R', "R'", 'R2', 'U', "U'", 'U2', 'F', "F'", 'F2',
  'D', "D'", 'D2', 'L', "L'", 'L2', 'B', "B'", 'B2',
];

function makeContext(options: AnalyzeOptions): Context {
  return {
    buffers: options.buffers ?? new BufferOrder(),
    letters: options.letters ?? IDENTITY_LETTER_TABLES,
    depthOneSize: options.depthOneSize ?? 8,
    expiresAt: Date.now() + (options.timeLimitMs ?? ANALYZER_TIME_LIMIT_MS),
  };
}

export function analyze(
  moves: readonly string[],
  times: readonly number[],
  options: AnalyzeOptions = {},
): AnalyzedAlg[] {
  const ctx = makeContext(options);
  const result: AnalyzedAlg[] = [];
  analyzeHelper(moves, times, moves.map((_, i) => i as number | null), result, null, ctx);
  return mergeEdgeCyclePairsIntoTwists(result, ctx);
}

// MARK: - DNF re-analysis without localized extra moves

/**
 * ONE alternative reading of a single slip, expressed as an edit to the recorded move stream.
 *
 * Produced by the mistake localizer; consumed here. The corrections in a localization are
 * alternatives, not a set to apply together — their union would never verify.
 */
export interface StreamCorrection {
  /** Executed events to drop: the extra moves, or a slice's compensation window. */
  readonly removedIndices: ReadonlySet<number>;
  /**
   * For a slice/wide slip: recorded face -> hands face, applied to every move after the
   * window, undoing the drift so the tail parses as the algs the hands actually executed.
   */
  readonly tailRelabel: Readonly<Record<string, string>> | null;
  /** Executed index -> the intended token(s). Treated as remove + insert. */
  readonly replacements: ReadonlyMap<number, string>;
  /** Position -> intended token(s) the user never executed. */
  readonly insertions: ReadonlyMap<number, string>;
}

/** The successful reconstruction hiding inside a one-slip DNF, plus the blamed raw moves. */
export interface CorrectedAnalysis {
  readonly algs: AnalyzedAlg[];
  readonly extraIndices: Set<number>;
}

/**
 * Analysis of a DNF the localizer explained as a single slip.
 *
 * Each correction is tried in order and the first whose corrected stream replays (scramble +
 * corrected moves) to solved is analyzed — the stream then parses exactly like the successful
 * solve it would have been. For display, every dropped executed move is re-inserted into the
 * row that spans it (still blamable via its raw-stream index), while substituted or inserted
 * INTENDED tokens stay in the rows as synthetic null-rawIndex moves, so the alg key lookup
 * sees the intended alg. `rawIndices` keep pointing into the ORIGINAL stream throughout.
 *
 * Null when no correction verifies — callers fall back to the plain `analyze`.
 */
export function analyzeExcludingExtras(
  moves: readonly string[],
  times: readonly number[],
  localization: { corrections: readonly StreamCorrection[] },
  scramble: string,
  options: AnalyzeOptions = {},
): CorrectedAnalysis | null {
  if (moves.length !== times.length || !moves.length || !scramble) return null;
  const scrambled = new CubeState();
  scrambled.applyAlgorithm(scramble);

  for (const correction of localization.corrections) {
    // A wrong reading = drop the executed move + insert the intended one in its place.
    const removed = new Set<number>(correction.removedIndices);
    for (const i of correction.replacements.keys()) removed.add(i);
    const insertions = new Map<number, string>(correction.insertions);
    for (const [i, intended] of correction.replacements) insertions.set(i, intended);
    if (!removed.size && !insertions.size) continue;
    if ([...removed].some((i) => i < 0 || i >= moves.length)) continue;
    if ([...insertions.keys()].some((i) => i < 0 || i > moves.length)) continue;

    const tailStart = removed.size ? Math.max(...removed) + 1 : Number.MAX_SAFE_INTEGER;

    const corrMoves: string[] = [];
    const corrTimes: number[] = [];
    const corrIndices: (number | null)[] = [];
    for (let i = 0; i <= moves.length; i++) {
      const intended = insertions.get(i);
      if (intended !== undefined) {
        // Intended tokens the user never executed — synthetic, so no raw index.
        const t = i < moves.length ? times[i]! : (times[times.length - 1] ?? 0);
        for (const tok of intended.split(' ').filter(Boolean)) {
          corrMoves.push(tok);
          corrTimes.push(t);
          corrIndices.push(null);
        }
      }
      if (i >= moves.length || removed.has(i)) continue;
      let move = moves[i]!;
      if (i >= tailStart && correction.tailRelabel) {
        const hands = correction.tailRelabel[move[0]!];
        if (hands !== undefined) move = hands + move.slice(1);
      }
      corrMoves.push(move);
      corrTimes.push(times[i]!);
      corrIndices.push(i);
    }
    if (!corrMoves.length) continue;

    const check = scrambled.clone();
    for (const m of corrMoves) check.applyMoveString(m);
    if (!check.isSolved) continue;

    const ctx = makeContext(options);
    const result: AnalyzedAlg[] = [];
    analyzeHelper(corrMoves, corrTimes, corrIndices, result, null, ctx);
    const algs = mergeEdgeCyclePairsIntoTwists(result, ctx);
    if (!algs.length) continue;

    for (const e of [...removed].sort((a, b) => a - b)) reinsertExtra(e, moves, times, algs);
    return { algs, extraIndices: removed };
  }
  return null;
}

/**
 * Puts one removed extra move back into the output rows: into the row whose kept moves bracket
 * it, or — when it fell in the gap between two rows — the time-closer neighbour. The row's
 * time span stretches to cover the move's timestamp, so the execution graph's stage bands
 * still cover every executed move.
 */
function reinsertExtra(
  e: number, moves: readonly string[], times: readonly number[], algs: AnalyzedAlg[],
): void {
  // The first row holding a kept move later than e; -1 means e comes after every kept move.
  const after = algs.findIndex((a) => a.rawIndices.some((r) => (r ?? -1) > e));
  let ai = after >= 0 ? after : algs.length - 1;
  if (after > 0) {
    const kept = algs[after]!.rawIndices.filter((r): r is number => r !== null);
    const minKept = kept.length ? Math.min(...kept) : -1;
    // Between two rows: the time-closer neighbour wins. The `<=` is what makes a window
    // inserted move-by-move chain into ONE row — each insertion extends that row's span,
    // pulling the next the same way — instead of splitting across the seam.
    if (minKept > e && times[e]! - algs[after - 1]!.endTime <= algs[after]!.startTime - times[e]!) {
      ai = after - 1;
    }
  }
  if (ai < 0) return;
  const alg = algs[ai]!;
  const at = alg.rawIndices.findIndex((r) => (r ?? -1) > e);
  const pos = at >= 0 ? at : alg.moves.length;
  const m = alg.moves.slice();
  const r = alg.rawIndices.slice();
  m.splice(pos, 0, moves[e]!);
  r.splice(pos, 0, e);
  algs[ai] = {
    type: alg.type,
    moves: m,
    startTime: Math.min(alg.startTime, times[e]!),
    endTime: Math.max(alg.endTime, times[e]!),
    canceledMoves: alg.canceledMoves,
    rawIndices: r,
  };
}

/**
 * Two consecutive edge 3-cycles whose composition is exactly two edges flipped in place are
 * ONE edge-twist solution — the standard two-comms-through-the-buffer way of solving two
 * flipped edges — not two independent cycles.
 */
function mergeEdgeCyclePairsIntoTwists(algs: AnalyzedAlg[], ctx: Context): AnalyzedAlg[] {
  const isEdgeCycle = (t: AlgType) => t.kind === 'edgeCycle' || t.kind === 'edgeCycleNoBuffer';
  const out: AnalyzedAlg[] = [];
  let i = 0;
  while (i < algs.length) {
    const a = algs[i]!;
    const b = algs[i + 1];
    if (b && isEdgeCycle(a.type) && isEdgeCycle(b.type)) {
      let m1 = a.moves.slice();
      let m2 = b.moves.slice();
      let i1 = a.rawIndices.slice();
      let i2 = b.rawIndices.slice();
      // A cancelled seam between the two comms means both segments carry synthetic
      // cancel/inverse-cancel moves — strip them so the merged alg holds only what the user
      // actually executed.
      if (a.canceledMoves) {
        const k = a.canceledMoves.split(' ').filter(Boolean).length;
        if (m1.length > k && m2.length > k) {
          m1 = m1.slice(0, m1.length - k);
          m2 = m2.slice(k);
          i1 = i1.slice(0, i1.length - k);
          i2 = i2.slice(k);
        }
      }
      const state = applyMoves([...m1, ...m2], solved());
      const t = detectAlgType(state, ctx);
      if (t && t.kind === 'edgeTwist') {
        out.push({
          type: t,
          moves: [...m1, ...m2],
          startTime: a.startTime,
          endTime: b.endTime,
          canceledMoves: b.canceledMoves,
          rawIndices: [...i1, ...i2],
        });
        i += 2;
        continue;
      }
    }
    out.push(a);
    i++;
  }
  return out;
}

// MARK: - The recursive splitter

function analyzeHelper(
  moves: readonly string[],
  times: readonly number[],
  indices: readonly (number | null)[],
  result: AnalyzedAlg[],
  canceledMoves: string | null,
  ctx: Context,
): void {
  if (!moves.length) return;

  const invMoves = invAlg(moves);
  const invState = applyMoves(invMoves, solved());
  const stateCheck = jsDiff(invState, solved());

  if (stateCheck[0] === 0 && stateCheck[1] === 0 && stateCheck[2] === 0 && stateCheck[3] === 0) {
    return; // trivially solved
  }

  // The whole block as one recognised alg. `detectAlgType` on the FORWARD state is the
  // authoritative classifier — two consecutive same-buffer 3-cycles can compose to a state
  // that passes `isKnownAlgDiff` yet is in no lookup table. Crucially it also distinguishes a
  // parity (orientation on the two swapped corners, ct == 0) from an LTCT (an extra corner
  // twisted in place, ct >= 1), which the count-based vectors cannot see: both are ep=2, cp=2.
  let wholeIsParity = false;
  if (isKnownAlgDiff(stateCheck)) {
    const forwardState = applyMoves(moves, solved());
    const t = detectAlgType(forwardState, ctx);
    if (t && !isLastResortType(t)) {
      if (t.kind === 'parity') {
        wholeIsParity = true;
      } else {
        registerSegment(moves, times, indices, canceledMoves, result, ctx);
        return;
      }
    }
  }

  // Per-move cumulative max diff, for ranking candidate split points.
  const cubeDiffMax: number[] = [];
  const trackState = solved();
  for (const m of moves) {
    trackState.applyMoveString(m);
    cubeDiffMax.push(Math.max(...jsDiff(trackState, solved())));
  }

  // Candidate split points: low diff, skipping the first and last 5, capped at index 20.
  const searchIndexes = cubeDiffMax
    .map((_, i) => i)
    .sort((a, b) => cubeDiffMax[a]! - cubeDiffMax[b]!)
    .filter((i) => i > 5 && i < cubeDiffMax.length - 5 && i < 20)
    .slice(0, ctx.depthOneSize);

  // Prefix states, so each candidate boundary is O(1) to evaluate.
  const invPrefixStates: CubeState[] = [];
  {
    const s = solved();
    for (const m of invMoves) {
      s.applyMoveString(m);
      invPrefixStates.push(s.clone());
    }
  }
  const fwdPrefixStates: CubeState[] = [];
  {
    const s = solved();
    for (const m of moves) {
      s.applyMoveString(m);
      fwdPrefixStates.push(s.clone());
    }
  }

  const n = moves.length;

  // Depth 0: scan ALL valid split points for a clean boundary, with no cancel move.
  for (let idx = 5; idx < Math.max(5, n - 5); idx++) {
    const prefixLen = n - idx - 1;
    if (prefixLen < 1 || prefixLen > invPrefixStates.length) continue;
    const baseState = invPrefixStates[prefixLen - 1]!;
    const dFirst = jsDiff(invState, baseState);
    if (!(isKnownAlgDiff(dFirst) || isLTCTDiff(dFirst))) continue;
    // The forward state of the prefix must be a recognised BLD case; this prevents false
    // positives when two same-buffer cycles compose to accidentally have cp = 3.
    if (detectAlgType(fwdPrefixStates[idx]!, ctx) === null) continue;

    const seg = moves.slice(0, idx + 1);
    const segTimes = times.slice(0, idx + 1);
    const segIndices = indices.slice(0, idx + 1);
    const rest = moves.slice(idx + 1);
    const restTimes = times.slice(idx + 1);
    const restIndices = indices.slice(idx + 1);

    if (!expired(ctx)) {
      // Only accept this boundary if the REMAINDER also decomposes cleanly. Otherwise it is a
      // false split — e.g. a genuine single LTCT whose prefix happens to look like a 3-cycle
      // but leaves an unrecognisable tail. Trial-analyze, then commit.
      const trial: AnalyzedAlg[] = [];
      analyzeHelper(rest, restTimes, restIndices, trial, null, ctx);
      if (trial.some((a) => a.type.kind === 'mistake')) continue;
      registerSegment(seg, segTimes, segIndices, null, result, ctx);
      result.push(...trial);
    } else {
      // Past the deadline: accept on the cheap checks alone (the pre-validation behaviour)
      // rather than trial-analyzing the remainder yet again.
      registerSegment(seg, segTimes, segIndices, null, result, ctx);
      analyzeHelper(rest, restTimes, restIndices, result, null, ctx);
    }
    return;
  }

  /**
   * Validated cancel-split acceptance: the first part (prefix + cancel moves) must classify as
   * a non-last-resort alg AND the remainder (inverse cancels + rest) must decompose without
   * mistakes.
   *
   * This lets LTCT-signature and outside-buffer-cycle states — usually two buffer-anchored
   * algs with cancelled moves at the seam — be split, while a genuine single LTCT (whose
   * candidate remainders are all garbage) is rejected everywhere and falls through to the
   * fallbacks instead of being force-split into cornerCycle + mistake.
   */
  const validCancelSplit = (idx: number, cancelParts: readonly string[]): boolean => {
    const segState = fwdPrefixStates[idx]!.clone();
    for (const m of cancelParts) segState.applyMoveString(m);
    const t = detectAlgType(segState, ctx);
    if (!t || isLastResortType(t)) return false;
    // A parity-signature block must not be split as a corner comm with 2+ cancelled moves:
    // some single parity algs falsely decompose exactly that way. Clean boundaries and
    // 1-cancel splits stay allowed — the real edge-comm-then-parity compositions split there.
    if (wholeIsParity && cancelParts.length >= 2 && t.kind === 'cornerCycle') return false;
    // Past the deadline, report "no validated split" so the caller falls through to the cheap
    // unvalidated searches rather than burning another recursive re-analysis.
    if (expired(ctx)) return false;

    const restMoves = [...invAlg(cancelParts), ...moves.slice(idx + 1)];
    const restTimes = [...new Array<number>(cancelParts.length).fill(0), ...times.slice(idx + 1)];
    const restIndices = [
      ...new Array<number | null>(cancelParts.length).fill(null), ...indices.slice(idx + 1),
    ];
    const trial: AnalyzedAlg[] = [];
    analyzeHelper(restMoves, restTimes, restIndices, trial, null, ctx);
    // Degenerate: a remainder that solves would make its moves vanish.
    if (!trial.length) return false;
    return !trial.some((a) => a.type.kind === 'mistake');
  };

  const accept = { validated: validCancelSplit, any: () => true };

  // Depths 1/2/3, validated, shallowest first — a seam expressible with fewer cancelled moves
  // is never described with more. Skipped once the deadline has passed: `validCancelSplit`
  // rejects everything then, so the scans would be pure waste.
  for (const depth of [1, 2, 3] as const) {
    if (expired(ctx)) break;
    const hit = searchDepth(depth, moves, invMoves, invState, searchIndexes, accept.validated, ctx);
    if (hit) {
      applySplit(moves, times, indices, hit.idx, hit.cancelParts, depth, result, ctx);
      return;
    }
  }

  // Parity fallback — reached when a parity-signature block survived the split searches, so
  // this really is one parity alg executed whole. Also the landing spot once the deadline has
  // expired, which restores the cheap pre-validation behaviour for parity.
  if (wholeIsParity) {
    registerSegment(moves, times, indices, canceledMoves, result, ctx);
    return;
  }

  // LTCT fallback — only when neither a clean boundary nor a validated cancel split exists.
  if (isLTCTDiff(stateCheck)) {
    result.push({
      type: { kind: 'ltct' },
      moves: moves.slice(),
      startTime: times[0] ?? 0,
      endTime: times[times.length - 1] ?? 0,
      canceledMoves,
      rawIndices: indices.slice(),
    });
    return;
  }

  // Outside-buffer closed-cycle fallback — same policy as LTCT.
  if (isKnownAlgDiff(stateCheck)) {
    const forwardState = applyMoves(moves, solved());
    const t = detectAlgType(forwardState, ctx);
    if (t && isLastResortType(t)) {
      registerSegment(moves, times, indices, canceledMoves, result, ctx);
      return;
    }
  }

  // Unvalidated cancel searches (legacy behaviour) — e.g. an alg whose prefix is itself
  // last-resort (an LTCT executed with a cancellation into the next alg), which the validated
  // pass deliberately skips. Depths 1-2 are cheap (no recursive trials) and run even past the
  // deadline; depth 3 stays gated, since past the deadline the stream is a garbage tail no
  // split will rescue.
  for (const depth of [1, 2, 3] as const) {
    if (depth === 3 && expired(ctx)) break;
    const hit = searchDepth(depth, moves, invMoves, invState, searchIndexes, accept.any, ctx);
    if (hit) {
      applySplit(moves, times, indices, hit.idx, hit.cancelParts, depth, result, ctx);
      return;
    }
  }

  result.push({
    type: { kind: 'mistake' },
    moves: moves.slice(),
    startTime: times[0] ?? 0,
    endTime: times[times.length - 1] ?? 0,
    canceledMoves: null,
    rawIndices: indices.slice(),
  });
}

// MARK: - Cancel searches

/**
 * One search for `depth` cancelled moves at a seam.
 *
 * Depth 3 costs 18^3 state applies per candidate index against depth 2's 18^2, so it is
 * deadline-checked per index and only ever reached after both shallower searches failed. Two
 * consecutive cancel moves on the same face are skipped at depth 3: they always reduce to a
 * single move (or none), which the shallower passes already tried, and letting them through
 * would put an unreduced `R R2` into the seam for the display layer to render.
 */
function searchDepth(
  depth: 1 | 2 | 3,
  moves: readonly string[],
  invMoves: readonly string[],
  invState: CubeState,
  searchIndexes: readonly number[],
  accept: (idx: number, cancelParts: string[]) => boolean,
  ctx: Context,
): { idx: number; cancelParts: string[] } | null {
  for (const idx of searchIndexes) {
    if (depth === 3 && expired(ctx)) return null;
    const prefixLen = moves.length - idx - 1;
    if (prefixLen <= 0) continue;
    const baseState = applyMoves(invMoves.slice(0, prefixLen), solved());

    for (const m1 of SINGLE_MOVES) {
      const s1 = baseState.clone();
      s1.applyMoveString(m1);
      if (depth === 1) {
        if (matches(invState, s1) && accept(idx, [m1])) return { idx, cancelParts: [m1] };
        continue;
      }
      for (const m2 of SINGLE_MOVES) {
        if (depth === 3 && m2[0] === m1[0]) continue;
        const s2 = s1.clone();
        s2.applyMoveString(m2);
        if (depth === 2) {
          if (matches(invState, s2) && accept(idx, [m1, m2])) return { idx, cancelParts: [m1, m2] };
          continue;
        }
        for (const m3 of SINGLE_MOVES) {
          if (m3[0] === m2[0]) continue;
          const s3 = s2.clone();
          s3.applyMoveString(m3);
          if (matches(invState, s3) && accept(idx, [m1, m2, m3])) {
            return { idx, cancelParts: [m1, m2, m3] };
          }
        }
      }
    }
  }
  return null;
}

function matches(invState: CubeState, testState: CubeState): boolean {
  const d = jsDiff(invState, testState);
  return isKnownAlgDiff(d) || isLTCTDiff(d);
}

// MARK: - Apply split and recurse

function applySplit(
  moves: readonly string[],
  times: readonly number[],
  indices: readonly (number | null)[],
  splitIdx: number,
  cancelParts: readonly string[],
  depth: number,
  result: AnalyzedAlg[],
  ctx: Context,
): void {
  const invCancel = invAlg(cancelParts);
  const insertionMoves = [...cancelParts, ...invCancel];
  // The appended cancel moves belong to the END of the previous alg, so they take its last
  // real move's timestamp. The prepended inverse cancels begin the NEXT alg and take its first
  // real move's timestamp, so the pause between algs isn't collapsed to 0.00 s at a seam.
  const prevEndTime = splitIdx < times.length ? times[splitIdx]! : (times[times.length - 1] ?? 0);
  const nextStartTime = splitIdx + 1 < times.length ? times[splitIdx + 1]! : prevEndTime;
  const insertionTimes = [
    ...new Array<number>(cancelParts.length).fill(prevEndTime),
    ...new Array<number>(invCancel.length).fill(nextStartTime),
  ];

  const newMoves = moves.slice();
  const newTimes = times.slice();
  const newIndices = indices.slice();
  newMoves.splice(splitIdx + 1, 0, ...insertionMoves);
  newTimes.splice(splitIdx + 1, 0, ...insertionTimes);
  newIndices.splice(splitIdx + 1, 0, ...new Array<number | null>(insertionMoves.length).fill(null));

  const segEnd = splitIdx + 1 + depth;
  registerSegment(
    newMoves.slice(0, segEnd), newTimes.slice(0, segEnd), newIndices.slice(0, segEnd),
    cancelParts.join(' '), result, ctx,
  );
  analyzeHelper(
    newMoves.slice(segEnd), newTimes.slice(segEnd), newIndices.slice(segEnd), result, null, ctx,
  );
}

function registerSegment(
  moves: readonly string[],
  times: readonly number[],
  indices: readonly (number | null)[],
  canceledMoves: string | null,
  result: AnalyzedAlg[],
  ctx: Context,
): void {
  const forwardState = applyMoves(moves, solved());
  result.push({
    type: detectAlgType(forwardState, ctx) ?? { kind: 'mistake' },
    moves: moves.slice(),
    startTime: times[0] ?? 0,
    endTime: times[times.length - 1] ?? 0,
    canceledMoves,
    rawIndices: indices.slice(),
  });
}

/** `detectAlgType` against an explicit configuration, for callers outside the analyzer. */
export function detectAlgTypeWith(state: CubeState, options: AnalyzeOptions = {}): AlgType | null {
  return detectAlgType(state, makeContext(options));
}
