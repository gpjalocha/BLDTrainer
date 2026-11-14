/**
 * The execution staircase's geometry — the pure half of `SolveExecutionGraphView`
 * (`BLDTrainer/Views/SolveAnalysisView.swift`).
 *
 * Cumulative moves against wall-clock time, as a STEP function with one point per executed
 * move: flat while the solver is thinking, a vertical jump at each turn. That distinction is
 * the whole point of the chart — a line interpolated across an alg's span averages its pauses
 * away and shows a smooth slope for an execution that was actually four fast turns and a
 * hesitation. (The web app shipped exactly that placeholder for a while.)
 *
 * Kept in core rather than in the React component for the same reason as `solutionRows.ts`:
 * it is pure logic with invariants worth pinning, and in Swift it is trapped inside a view.
 */

import { BufferOrder } from '../bld/stickerMap';
import type { AlgType, AnalyzedAlg } from './solveAnalyzer';
import { caseLabel, type AlgColor } from './solutionRows';

/** Gaps longer than this between two algs are drawn as a pause band. Swift: `0.02`. */
export const PAUSE_BAND_THRESHOLD = 0.02;

/**
 * Which tint a stage band is drawn in. Bands alternate by the alg's index so two adjacent algs
 * are always visibly different — including two of the SAME type executed back to back with no
 * pause between them, which is the case the alternation exists for.
 *
 * `plain` is the flat type colour at low alpha; `bright` is a lighter, less saturated variant
 * at higher alpha. Swift varies saturation and brightness rather than alpha alone precisely so
 * the alternation survives on both light and dark backgrounds.
 */
export type BandTint = 'plain' | 'bright';

export interface StageBand {
  start: number;
  end: number;
  /** The alg's colour, or null for a pause band between two algs. */
  color: AlgColor | null;
  tint: BandTint;
  /** Index into the analysis, or null for a pause band. */
  algIndex: number | null;
}

/** One vertex of the staircase: `count` moves have been executed as of time `t`. */
export interface StepPoint {
  t: number;
  count: number;
}

export interface GraphSegment {
  /** Index into the analysis, or `algs.length` for the trailing run out to the finish. */
  algIndex: number;
  color: AlgColor;
  points: StepPoint[];
}

export interface ExecutionGraphModel {
  bands: StageBand[];
  segments: GraphSegment[];
  /** X domain. Starts at the memo time, NOT at the first move — the pause before the first
   *  turn is part of the execution and the chart should show it. */
  memoTime: number;
  finishTime: number;
  totalMoves: number;
}

export interface ExecutionGraphInput {
  algs: readonly AnalyzedAlg[];
  /** Absolute time of each executed move, in the same frame as `memoTime`/`finishTime`. */
  moveTimes: readonly number[];
  memoTime: number;
  finishTime: number;
  buffers?: BufferOrder;
}

function colorOf(type: AlgType, buffers: BufferOrder): AlgColor {
  return caseLabel(type, buffers).color;
}

/**
 * Background bands, one per stage of the solve, plus a pause band for every gap between algs.
 *
 * A band never starts before the previous one ended (`max(startTime, cursor)`): the analyzer's
 * spans can touch or overlap by a hair at a seam, and overlapping translucent rects would
 * render as a brighter seam line that reads like a stage of its own.
 */
export function stageBands(
  algs: readonly AnalyzedAlg[], memoTime: number, buffers = new BufferOrder(),
): StageBand[] {
  const bands: StageBand[] = [];
  let cursor = memoTime;
  algs.forEach((alg, i) => {
    const start = Math.max(alg.startTime, cursor);
    if (start - cursor > PAUSE_BAND_THRESHOLD) {
      bands.push({ start: cursor, end: start, color: null, tint: 'plain', algIndex: null });
    }
    const end = Math.max(alg.endTime, start);
    bands.push({
      start,
      end,
      color: colorOf(alg.type, buffers),
      tint: i % 2 === 0 ? 'plain' : 'bright',
      algIndex: i,
    });
    cursor = end;
  });
  return bands;
}

/**
 * The staircase itself, split into one segment per alg so each can carry its own colour.
 *
 * Each segment BEGINS at the previous segment's last point, so the line is continuous and the
 * flat run before an alg's first move carries that alg's colour — the pause belongs to the
 * case you were about to execute, not the one you just finished.
 */
export function graphSegments(
  algs: readonly AnalyzedAlg[], moveTimes: readonly number[],
  memoTime: number, finishTime: number, buffers = new BufferOrder(),
): GraphSegment[] {
  const eps = 1e-6;
  const result: GraphSegment[] = [];
  let moveIdx = 0;
  let lastPoint: StepPoint = { t: memoTime, count: 0 };

  algs.forEach((alg, i) => {
    const points: StepPoint[] = [lastPoint];
    while (moveIdx < moveTimes.length && moveTimes[moveIdx]! <= alg.endTime + eps) {
      moveIdx += 1;
      points.push({ t: moveTimes[moveIdx - 1]!, count: moveIdx });
    }
    if (points.length > 1) lastPoint = points[points.length - 1]!;
    result.push({ algIndex: i, color: colorOf(alg.type, buffers), points });
  });

  // Anything past the last alg's end — the analyzer partitions the stream, so this should be
  // empty, but a dropped move is not worth hiding — plus the flat run out to the stop.
  const tail: StepPoint[] = [lastPoint];
  while (moveIdx < moveTimes.length) {
    moveIdx += 1;
    tail.push({ t: moveTimes[moveIdx - 1]!, count: moveIdx });
  }
  tail.push({ t: finishTime, count: moveTimes.length });
  result.push({
    algIndex: algs.length,
    color: result[result.length - 1]?.color ?? 'red',
    points: tail,
  });
  return result;
}

export function executionGraphModel(input: ExecutionGraphInput): ExecutionGraphModel {
  const buffers = input.buffers ?? new BufferOrder();
  const { algs, moveTimes, memoTime } = input;
  // A solve whose last move landed after the recorded stop (rounding, or the timer stopped by
  // the final turn itself) would otherwise get a backwards domain.
  const finishTime = Math.max(
    input.finishTime, moveTimes[moveTimes.length - 1] ?? memoTime, memoTime + 1e-3);
  return {
    bands: stageBands(algs, memoTime, buffers),
    segments: graphSegments(algs, moveTimes, memoTime, finishTime, buffers),
    memoTime,
    finishTime,
    totalMoves: moveTimes.length,
  };
}

/**
 * How many moves had been executed at time `t`.
 *
 * Binary search rather than Swift's `filter { $0 <= t }.count`: this runs on every frame of a
 * scrub and on every frame of playback, where that scan is a per-frame O(n) over the whole
 * solve. `moveTimes` is ascending by construction.
 */
export function moveCountAt(moveTimes: readonly number[], t: number): number {
  let lo = 0;
  let hi = moveTimes.length;
  while (lo < hi) {
    const mid = (lo + hi) >> 1;
    if (moveTimes[mid]! <= t) lo = mid + 1;
    else hi = mid;
  }
  return lo;
}

/** Short stage name for the scrub readout — deliberately terser than the card's `caseLabel`. */
export function shortAlgLabel(type: AlgType): string {
  switch (type.kind) {
    case 'edgeCycle': return `Edge comm (${type.letters})`;
    case 'cornerCycle': return `Corner comm (${type.letters})`;
    case 'edgeCycleNoBuffer': return `Edge comm (${type.letters})`;
    case 'cornerCycleNoBuffer': return `Corner comm (${type.letters})`;
    case 'edgeTwist': return 'Edge flip';
    case 'cornerTwist': return 'Corner twist';
    case 'parity': return 'Parity';
    case 'corner3Twist': return '3-Twist';
    case 'ltct': return 'LTCT';
    default: return 'mistake somewhere here';
  }
}

export interface StageReadout {
  label: string;
  /** Null for the neutral stages — a pause between algs, or after the last one. */
  color: AlgColor | null;
  algIndex: number | null;
}

/**
 * Which stage of the solve time `t` falls in. Before an alg's start is a pause; past the last
 * alg's end the solve is done.
 */
export function stageAt(
  algs: readonly AnalyzedAlg[], t: number, buffers = new BufferOrder(),
): StageReadout {
  for (let i = 0; i < algs.length; i += 1) {
    const alg = algs[i]!;
    if (t < alg.startTime) return { label: 'pause', color: null, algIndex: null };
    if (t <= alg.endTime) {
      return { label: shortAlgLabel(alg.type), color: colorOf(alg.type, buffers), algIndex: i };
    }
  }
  return { label: 'done', color: null, algIndex: null };
}
