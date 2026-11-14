/**
 * One resolved row per analyzed alg — the single source of the native tokens BOTH the solution
 * card and the 3D player use, so they can never disagree.
 *
 * Ported from the private helpers of `BLDTrainer/Views/SolveAnalysisView.swift`. Deliberately
 * placed in core rather than in the React view: it is pure logic with several load-bearing
 * invariants, and in Swift it sits in a 1200-line view file where none of it can be tested.
 *
 * Covers both native branches:
 *   1. a CLEAN match — the published alg with seam cancellations applied through real layer
 *      algebra, so a cancel into a slice/wide edge token reads as what the hands turned
 *      (`M` + cancelled `R` -> `r'`, not `M R'`);
 *   2. a match found after a CORRECTED MISTAKE, with the cancelled moves re-inserted at the
 *      point they were executed.
 *
 * `pieces` is null for rows the card shows raw — a mistake block, a DNF-blamed row, or an
 * unrecognised alg — and `reason` records WHY, because a row silently falling back is exactly
 * how a slice ends up replaying as its wire components.
 */

import { insertCorrections, type AlgPiece } from '../algs/algCorrectionInsert';
import { canonicalRawMoveKey } from '../algs/rawMoveKey';
import type { AlgDBMatch, AlgDatabase } from '../algs/algDatabase';
import { BufferOrder } from '../bld/stickerMap';
import { applySeams, combineSeamResidue } from './moveTokenAlgebra';
import type { AlgType, AnalyzedAlg } from './solveAnalyzer';
import type { NativeRow } from './reconstructionSchedule';

export interface ResolvedRow {
  /**
   * The row's rendered tokens, each flagged as a re-inserted corrected-mistake move or not.
   * Null for a row the card shows raw.
   */
  pieces: AlgPiece[] | null;
  /**
   * What the PLAYER replays: the same tokens, except that the cross-seam residue combination
   * is NOT applied.
   *
   * That combination moves a token from one row to its neighbour (`… r'` + `x …` -> one `L'`),
   * which is right for a card describing the seam as a whole but leaves BOTH rows no longer
   * reproducing their own raw transition — and `buildNative` accepts a row's native tokens only
   * when they do, so the combined form silently dropped both rows back to raw outer moves and
   * their slices replayed as `L' R` / `F' B`. Split, each row reproduces exactly and the
   * leftover rotation animates as the regrip keyframe it is.
   */
  playerTokens: string[] | null;
  /** The database match backing this row, when there was one. */
  match: AlgDBMatch | null;
  /** Fallback correction offsets when there was NO match — the card renders these inline. */
  corrections: Set<number>;
  /** Offsets into `alg.moves` the DNF localizer blames. */
  highlights: Set<number>;
  clean: boolean;
  corrected: boolean;
  leadApplied: boolean;
  trailApplied: boolean;
  reason: string;
}

export function rowTokens(row: ResolvedRow): string[] | null {
  return row.pieces?.map((p) => p.token) ?? null;
}

function seamEligible(row: ResolvedRow): boolean {
  return row.clean || row.corrected;
}

export interface ResolveRowsOptions {
  analysis: readonly AnalyzedAlg[];
  db: AlgDatabase;
  /** Raw-stream indices the DNF localizer blames, if any. */
  extraMoveIndices?: ReadonlySet<number>;
  /** Row index -> the alg the user says they executed, for an ambiguous key. */
  algPicks?: Readonly<Record<number, string>>;
}

/**
 * How many synthetic seam moves actually sit at the given edge of the row.
 *
 * The expected count when all those slots are synthetic (null raw index), else 0 — the seam
 * layout is an analyzer invariant, but if it ever does not hold (a DNF correction re-inserted
 * an executed move past the seam), displaying the full alg beats merging wrong algebra.
 */
function seamCount(cancel: readonly string[], alg: AnalyzedAlg, leading: boolean): number {
  const k = cancel.length;
  if (k <= 0 || alg.moves.length <= k || alg.rawIndices.length !== alg.moves.length) return 0;
  const slots = leading ? alg.rawIndices.slice(0, k) : alg.rawIndices.slice(alg.rawIndices.length - k);
  return slots.every((r) => r === null) ? k : 0;
}

/**
 * Database match plus fallback correction offsets for one row.
 *
 * The DNF localizer's blamed moves are re-inserted for display only — they were never part of
 * the executed alg — so the lookup key and the correction scan both run on the row's moves
 * WITHOUT them (an extra move would otherwise break the key, or read as a phantom cancellation
 * against a neighbour it happens to invert), and the resulting offsets are mapped back onto the
 * full row.
 */
export function rowMatch(
  alg: AnalyzedAlg, db: AlgDatabase, highlights: ReadonlySet<number>, preferred?: string,
): { match: AlgDBMatch | null; corrections: Set<number> } {
  if (alg.type.kind === 'mistake') return { match: null, corrections: new Set() };
  const kept = alg.moves.map((_, i) => i).filter((i) => !highlights.has(i));
  const remap = (offsets: ReadonlySet<number>): Set<number> =>
    highlights.size === 0 ? new Set(offsets) : new Set([...offsets].map((o) => kept[o]!));
  const matchMoves = highlights.size === 0 ? alg.moves : kept.map((i) => alg.moves[i]!);

  const m = db.match(matchMoves, tableForType(alg.type), preferred);
  if (m) return { match: { ...m, correctionIndices: remap(m.correctionIndices) }, corrections: new Set() };
  return { match: null, corrections: remap(canonicalRawMoveKey(matchMoves).correctionIndices) };
}

/** The alg table to try first for an analyzed type; the rest serve as fallback. */
function tableForType(type: AlgType): 'corner' | 'edge' | 'flips' | 'ltct' | 'parity' | 'twists' | null {
  switch (type.kind) {
    case 'edgeCycle': case 'edgeCycleNoBuffer': return 'edge';
    case 'cornerCycle': case 'cornerCycleNoBuffer': return 'corner';
    case 'edgeTwist': return 'flips';
    case 'cornerTwist': case 'corner3Twist': return 'twists';
    case 'parity': return 'parity';
    case 'ltct': return 'ltct';
    default: return null;
  }
}

/**
 * A recognised alg (seam cancellations applied) with the cancelled moves re-inserted at the
 * point they were executed, so the player replays what the hands actually did.
 */
function correctedPieces(
  match: AlgDBMatch, alg: AnalyzedAlg,
  leadingCancel: readonly string[], trailingCancel: readonly string[],
  leadK: number, trailK: number,
): AlgPiece[] | null {
  const hi = Math.max(leadK, alg.moves.length - trailK);
  const corr = new Set<number>();
  for (const i of match.correctionIndices) {
    if (i >= leadK && i < hi) corr.add(i - leadK);
  }
  if (corr.size !== match.correctionIndices.size) return null;
  const tokens = applySeams({
    displayAlg: match.displayAlg,
    leadingCancel, applyLeading: leadK > 0,
    trailingCancel, applyTrailing: trailK > 0,
  });
  return insertCorrections(tokens, alg.moves.slice(leadK, hi), corr);
}

/**
 * Write `combineSeamResidue`'s token result back onto a row's pieces: the merge either dropped
 * the boundary token or replaced it. Its correction flag is preserved — the boundary token is
 * an alg token, never a re-inserted move.
 */
function applyResidue(tokens: readonly string[], pieces: readonly AlgPiece[], index: number): AlgPiece[] {
  const out = pieces.slice();
  if (tokens.length === pieces.length) {
    out[index] = { token: tokens[index]!, isCorrection: pieces[index]!.isCorrection };
  } else {
    out.splice(index, 1);
  }
  return out;
}

export function resolveRows(options: ResolveRowsOptions): ResolvedRow[] {
  const { analysis, db, extraMoveIndices = new Set<number>(), algPicks = {} } = options;
  const rows: ResolvedRow[] = [];
  let prevCancel: string[] = [];

  for (const [rowIndex, alg] of analysis.entries()) {
    const trailing = alg.canceledMoves ? alg.canceledMoves.split(' ').filter(Boolean) : [];
    const highlights = new Set<number>();
    if (extraMoveIndices.size) {
      alg.rawIndices.forEach((r, i) => {
        if (r !== null && extraMoveIndices.has(r)) highlights.add(i);
      });
    }

    const row: ResolvedRow = {
      pieces: null, playerTokens: null, match: null, corrections: new Set(),
      highlights, clean: false, corrected: false,
      leadApplied: false, trailApplied: false, reason: 'native',
    };

    if (alg.type.kind === 'mistake') {
      row.reason = 'mistake block';
      rows.push(row);
      prevCancel = trailing;
      continue;
    }

    const matched = rowMatch(alg, db, highlights, algPicks[rowIndex]);
    row.match = matched.match;
    row.corrections = matched.corrections;

    if (!matched.match || highlights.size > 0) {
      row.reason = matched.match === null ? 'no db match' : 'DNF-blamed moves in row';
      rows.push(row);
      prevCancel = trailing;
      continue;
    }

    const leadK = seamCount(prevCancel, alg, true);
    const trailK = seamCount(trailing, alg, false);
    row.leadApplied = leadK > 0;
    row.trailApplied = trailK > 0;

    if (matched.match.correctionIndices.size === 0) {
      // Branch 1: clean match — the db alg with seam cancellations applied.
      row.pieces = applySeams({
        displayAlg: matched.match.displayAlg,
        leadingCancel: prevCancel, applyLeading: leadK > 0,
        trailingCancel: trailing, applyTrailing: trailK > 0,
      }).map((token) => ({ token, isCorrection: false }));
      row.clean = true;
    } else {
      // Branch 2: matched after a corrected mistake.
      const pieces = correctedPieces(matched.match, alg, prevCancel, trailing, leadK, trailK);
      if (pieces) {
        row.pieces = pieces;
        row.corrected = true;
      } else {
        row.reason = "corrected mistake couldn't be re-inserted";
      }
    }
    row.playerTokens = rowTokens(row);
    rows.push(row);
    prevCancel = trailing;
  }

  // The player gets whatever each row resolved to, BEFORE the cross-seam combination below.
  for (const row of rows) if (row.playerTokens === null) row.playerTokens = rowTokens(row);

  // Cross-seam pass: only across a seam both sides actually merged. A corrected row's
  // re-inserted moves at the boundary are looked past — a taken-back mistake is a net-identity
  // detour, so it cannot stop the seam's bookkeeping rotations from resolving.
  for (let i = 0; i + 1 < rows.length; i++) {
    const a = rows[i]!;
    const b = rows[i + 1]!;
    if (!seamEligible(a) || !seamEligible(b) || !a.trailApplied || !b.leadApplied) continue;
    if (!a.pieces || !b.pieces) continue;

    let tailSkip = 0;
    for (let k = a.pieces.length - 1; k >= 0 && a.pieces[k]!.isCorrection; k--) tailSkip++;
    let headSkip = 0;
    while (headSkip < b.pieces.length && b.pieces[headSkip]!.isCorrection) headSkip++;

    const combined = combineSeamResidue(
      a.pieces.map((p) => p.token), b.pieces.map((p) => p.token), tailSkip, headSkip);
    if (!combined) continue;

    a.pieces = applyResidue(combined.tail, a.pieces, a.pieces.length - 1 - tailSkip);
    b.pieces = applyResidue(combined.head, b.pieces, headSkip);
    // `playerTokens` deliberately keep the split form — see the field's doc.
    a.reason = 'native (cross-seam residue combined; player keeps the split form)';
    b.reason = a.reason;
  }

  return rows;
}

/**
 * The rows the 3D player replays: raw outer moves and timings from the analysis, native tokens
 * from the resolved rows (split form).
 */
export function nativeRows(
  analysis: readonly AnalyzedAlg[],
  resolved: readonly ResolvedRow[],
  moveTimes: readonly number[],
): NativeRow[] {
  return analysis.map((alg, i) => {
    const rawMoves: string[] = [];
    const rawTimes: number[] = [];
    const rawIndices: number[] = [];
    alg.rawIndices.forEach((r, j) => {
      if (r === null) return;
      rawMoves.push(alg.moves[j]!);
      rawTimes.push(moveTimes[r] ?? 0);
      rawIndices.push(r);
    });
    return {
      rawMoves,
      rawTimes,
      rawIndices,
      algIndex: i,
      nativeTokens: resolved[i]?.playerTokens ?? null,
    };
  });
}

// MARK: - Labels

export type AlgColor = 'blue' | 'green' | 'purple' | 'orange' | 'red';

/** Comment label and colour per alg type. Colours match the execution graph's staircase. */
export function caseLabel(
  type: AlgType, buffers: BufferOrder = new BufferOrder(),
): { text: string; color: AlgColor } {
  switch (type.kind) {
    case 'edgeCycle': {
      const floating = buffers.isMainBuffer(type.buffer, 'edge') ? '' : ' floating';
      return { text: `${type.buffer}-${type.stickers} (${type.letters})${floating}`, color: 'blue' };
    }
    case 'cornerCycle': {
      const floating = buffers.isMainBuffer(type.buffer, 'corner') ? '' : ' floating';
      return { text: `${type.buffer}-${type.stickers} (${type.letters})${floating}`, color: 'green' };
    }
    case 'edgeCycleNoBuffer':
      return { text: `${type.stickers} (${type.letters}) no buffer`, color: 'blue' };
    case 'cornerCycleNoBuffer':
      return { text: `${type.stickers} (${type.letters}) no buffer`, color: 'green' };
    case 'edgeTwist':
      return { text: `twist ${type.stickers}`, color: 'blue' };
    case 'cornerTwist':
      return { text: `twist ${type.stickers}`, color: 'green' };
    case 'parity':
      return { text: `parity ${type.edgeStickers}, ${type.cornerStickers}`, color: 'purple' };
    case 'corner3Twist':
      return { text: '3-twist', color: 'orange' };
    case 'ltct':
      return { text: 'LTCT', color: 'purple' };
    default:
      return { text: 'mistake somewhere here', color: 'red' };
  }
}
