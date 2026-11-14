/**
 * Port of the metric half of `BLDTrainer/Models/SolveGraphStats.swift`.
 *
 * Per-solve metrics derived from the raw move stream. The stream stays the source of truth;
 * these are recomputed from it and cached, with the cache stamped by `FORMULA_VERSION` so a
 * formula change retroactively applies to the whole history.
 */

import type { SolveEntry } from '../storage/solveTimesStorage';
import { decodedMoveTimes, decodedMoves } from '../storage/solveTimesStorage';

/**
 * Version of the derived-metric formulas (tps / exec-per-alg / fluency), INCLUDING the analyzer
 * behind exec-per-alg's alg count. Bump on any meaningful change to either — the cache drops
 * its whole contents on mismatch, forcing the full-history recompute.
 */
export const FORMULA_VERSION = 3;

export interface DerivedSolveMetrics {
  /** Moves per second over the exec span (first move -> stop). */
  tps: number | null;
  /** Exec time divided by the number of reconstructed algs. */
  execPerAlg: number | null;
  /** Pacing-evenness score in 0..1 (1 = perfectly even). */
  fluency: number | null;
}

/**
 * Whether an entry carries a usable raw move stream — the same predicate the stats table uses
 * to decide whether a metric can ever exist for it.
 */
export function hasRawData(entry: SolveEntry): boolean {
  const moves = decodedMoves(entry);
  const times = decodedMoveTimes(entry);
  return !!moves && !!times && moves.length > 0 && moves.length === times.length;
}

/**
 * Experimental "fluency": how evenly the execution was paced. `times` are seconds from timer
 * start. With m moves, each move n compares its completed fraction n/m against its
 * exec-elapsed fraction, and deviations cost quadratically:
 *
 *     fluency = sum_{n=1..m} (1 - 2*|n/m - execFraction(n)|)^2 / m
 *
 * Normalising by the EXEC span rather than total time is what makes a perfectly even solve
 * score exactly 1 regardless of memo length. Null for fewer than 2 moves (no exec span).
 */
export function fluency(times: readonly number[]): number | null {
  const m = times.length;
  if (m < 2) return null;
  const first = times[0]!;
  const last = times[m - 1]!;
  if (last <= first) return null;
  const execSpan = last - first;
  let sum = 0;
  for (let n = 1; n <= m; n++) {
    const moveFraction = n / m;
    const timeFraction = (times[n - 1]! - first) / execSpan;
    const term = 1 - 2 * Math.abs(moveFraction - timeFraction);
    sum += term * term;
  }
  return sum / m;
}

/**
 * The analyzer-free metrics only. TPS and fluency are pure arithmetic over the move timestamps;
 * `execPerAlg` needs the full reconstruction and is left for a later pass.
 */
export function computeCheapMetrics(entry: SolveEntry): DerivedSolveMetrics | null {
  if (!hasRawData(entry)) return null;
  const moves = decodedMoves(entry)!;
  const times = decodedMoveTimes(entry)!;
  return {
    tps: entry.solveTime > 0 ? moves.length / entry.solveTime : null,
    execPerAlg: null,
    fluency: fluency(times),
  };
}

/** Full metrics. `algCount` comes from the reconstruction; pass it to avoid re-analysing. */
export function computeMetrics(entry: SolveEntry, algCount: number | null): DerivedSolveMetrics | null {
  if (!hasRawData(entry)) return null;
  const moves = decodedMoves(entry)!;
  const times = decodedMoveTimes(entry)!;
  let tps: number | null = null;
  let execPerAlg: number | null = null;
  if (entry.solveTime > 0) {
    tps = moves.length / entry.solveTime;
    if (algCount !== null && algCount > 0) execPerAlg = entry.solveTime / algCount;
  }
  return { tps, execPerAlg, fluency: fluency(times) };
}
