/**
 * The execution staircase's geometry.
 *
 * The invariant worth pinning hardest is that the line is a STEP function over real move
 * times: the web app shipped a placeholder that drew one straight diagonal per alg, which
 * looks plausible and silently averages away every pause inside an alg.
 */

import { describe, expect, it } from 'vitest';
import type { AnalyzedAlg } from '../src/reconstruction/solveAnalyzer';
import {
  PAUSE_BAND_THRESHOLD, executionGraphModel, graphSegments, moveCountAt, shortAlgLabel,
  stageAt, stageBands,
} from '../src/reconstruction/executionGraph';

function alg(
  kind: 'edgeCycle' | 'cornerCycle' | 'mistake', start: number, end: number, moves: number,
): AnalyzedAlg {
  const type = kind === 'mistake'
    ? { kind: 'mistake' as const }
    : kind === 'edgeCycle'
      ? { kind: 'edgeCycle' as const, letters: 'AB', stickers: 'UR-UL', buffer: 'UF' }
      : { kind: 'cornerCycle' as const, letters: 'CD', stickers: 'UBL-DFR', buffer: 'UFR' };
  return {
    type,
    moves: Array.from({ length: moves }, () => 'R'),
    startTime: start,
    endTime: end,
    canceledMoves: null,
    rawIndices: Array.from({ length: moves }, (_, i) => i),
  };
}

describe('staircase segments', () => {
  it('steps once per move, not once per alg', () => {
    const algs = [alg('edgeCycle', 1, 2, 3)];
    const segs = graphSegments(algs, [1.2, 1.5, 1.9], 1, 2.5);
    // seed point at the memo time, then one vertex per move
    expect(segs[0]!.points).toEqual([
      { t: 1, count: 0 },
      { t: 1.2, count: 1 },
      { t: 1.5, count: 2 },
      { t: 1.9, count: 3 },
    ]);
  });

  it('is continuous — each segment starts where the previous one ended', () => {
    const algs = [alg('edgeCycle', 1, 2, 2), alg('cornerCycle', 3, 4, 2)];
    const segs = graphSegments(algs, [1.5, 1.9, 3.5, 3.9], 1, 4.5);
    for (let i = 1; i < segs.length; i += 1) {
      expect(segs[i]!.points[0]).toEqual(
        segs[i - 1]!.points[segs[i - 1]!.points.length - 1]);
    }
  });

  it('carries the flat pause run in the UPCOMING alg’s colour', () => {
    const algs = [alg('edgeCycle', 1, 2, 1), alg('cornerCycle', 3, 4, 1)];
    const segs = graphSegments(algs, [1.5, 3.5], 1, 4.5);
    // The second segment spans the 2->3.5 pause and is green (corner), not blue.
    expect(segs[1]!.color).toBe('green');
    expect(segs[1]!.points[0]).toEqual({ t: 1.5, count: 1 });
  });

  it('ends flat at the finish time with every move accounted for', () => {
    const algs = [alg('edgeCycle', 1, 2, 2)];
    const segs = graphSegments(algs, [1.5, 1.9], 1, 6);
    const tail = segs[segs.length - 1]!;
    expect(tail.points[tail.points.length - 1]).toEqual({ t: 6, count: 2 });
  });

  it('never drops a move that falls past the last alg', () => {
    const algs = [alg('edgeCycle', 1, 2, 2)];
    const segs = graphSegments(algs, [1.5, 1.9, 2.4], 1, 3);
    const counts = segs.flatMap((s) => s.points.map((p) => p.count));
    expect(Math.max(...counts)).toBe(3);
  });

  it('assigns each move to the alg whose span contains it', () => {
    const algs = [alg('edgeCycle', 1, 2, 2), alg('cornerCycle', 2, 3, 1)];
    const segs = graphSegments(algs, [1.5, 1.9, 2.5], 1, 3);
    expect(segs[0]!.points.map((p) => p.count)).toEqual([0, 1, 2]);
    expect(segs[1]!.points.map((p) => p.count)).toEqual([2, 3]);
  });
});

describe('stage bands', () => {
  it('alternates tint by alg index so adjacent same-type algs stay distinct', () => {
    const algs = [
      alg('edgeCycle', 1, 2, 1), alg('edgeCycle', 2, 3, 1), alg('edgeCycle', 3, 4, 1)];
    const tints = stageBands(algs, 1).filter((b) => b.algIndex !== null).map((b) => b.tint);
    expect(tints).toEqual(['plain', 'bright', 'plain']);
  });

  it('inserts a pause band only for a gap past the threshold', () => {
    const wide = stageBands([alg('edgeCycle', 2, 3, 1)], 1);
    expect(wide[0]).toMatchObject({ start: 1, end: 2, color: null, algIndex: null });

    const tight = stageBands([alg('edgeCycle', 1 + PAUSE_BAND_THRESHOLD / 2, 3, 1)], 1);
    expect(tight.every((b) => b.color !== null)).toBe(true);
  });

  it('never overlaps two bands', () => {
    // Analyzer spans can touch or overlap by a hair at a seam; overlapping translucent rects
    // would render as a bright false stage boundary.
    const algs = [alg('edgeCycle', 1, 2.5, 1), alg('cornerCycle', 2.4, 3, 1)];
    const bands = stageBands(algs, 1);
    for (let i = 1; i < bands.length; i += 1) {
      expect(bands[i]!.start).toBeGreaterThanOrEqual(bands[i - 1]!.end);
    }
  });

  it('covers from the memo time, not from the first move', () => {
    expect(stageBands([alg('edgeCycle', 4, 5, 1)], 1.5)[0]!.start).toBe(1.5);
  });
});

describe('readouts', () => {
  it('counts moves at an instant by binary search', () => {
    const times = [1, 2, 3, 4, 5];
    expect(moveCountAt(times, 0)).toBe(0);
    expect(moveCountAt(times, 3)).toBe(3);      // inclusive at the move itself
    expect(moveCountAt(times, 3.5)).toBe(3);
    expect(moveCountAt(times, 99)).toBe(5);
  });

  it('agrees with the naive scan over a random series', () => {
    const times = Array.from({ length: 200 }, (_, i) => i * 0.37);
    for (let k = 0; k < 200; k += 1) {
      const t = Math.random() * 80;
      expect(moveCountAt(times, t)).toBe(times.filter((x) => x <= t).length);
    }
  });

  it('names the stage under the cursor, with pause and done at the ends', () => {
    const algs = [alg('edgeCycle', 1, 2, 1), alg('cornerCycle', 3, 4, 1)];
    expect(stageAt(algs, 0.5)).toMatchObject({ label: 'pause', color: null });
    expect(stageAt(algs, 1.5)).toMatchObject({ label: 'Edge comm (AB)', color: 'blue' });
    expect(stageAt(algs, 2.5)).toMatchObject({ label: 'pause', color: null });
    expect(stageAt(algs, 3.5)).toMatchObject({ label: 'Corner comm (CD)', color: 'green' });
    expect(stageAt(algs, 9)).toMatchObject({ label: 'done', color: null });
  });

  it('labels a mistake block', () => {
    expect(shortAlgLabel({ kind: 'mistake' })).toBe('mistake somewhere here');
  });
});

describe('model', () => {
  it('keeps the domain forward even when a move lands after the recorded stop', () => {
    const m = executionGraphModel({
      algs: [alg('edgeCycle', 1, 2, 1)], moveTimes: [2.5], memoTime: 1, finishTime: 2.4,
    });
    expect(m.finishTime).toBeGreaterThanOrEqual(2.5);
    expect(m.finishTime).toBeGreaterThan(m.memoTime);
  });

  it('survives a solve with no moves at all', () => {
    const m = executionGraphModel({
      algs: [], moveTimes: [], memoTime: 1, finishTime: 1,
    });
    expect(m.totalMoves).toBe(0);
    expect(m.finishTime).toBeGreaterThan(m.memoTime);
    expect(m.segments[m.segments.length - 1]!.points).toEqual([
      { t: 1, count: 0 }, { t: m.finishTime, count: 0 }]);
  });

  it('the staircase reaches exactly the total move count', () => {
    const algs = [alg('edgeCycle', 1, 2, 4), alg('cornerCycle', 2, 3, 4)];
    const times = [1.2, 1.4, 1.6, 1.8, 2.2, 2.4, 2.6, 2.8];
    const m = executionGraphModel({ algs, moveTimes: times, memoTime: 1, finishTime: 3.2 });
    const last = m.segments[m.segments.length - 1]!.points.slice(-1)[0]!;
    expect(last.count).toBe(m.totalMoves);
    expect(m.totalMoves).toBe(8);
  });
});
