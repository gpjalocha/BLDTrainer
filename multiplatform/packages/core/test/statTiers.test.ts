/**
 * The tier half of a stat cell — the percentile a value sits at, and which of the three
 * highlight bands that puts it in.
 *
 * Ported from `SolveSessionViewModel.statDisplay`. It had no test on either side; the port
 * gets one because the direction flip (TPS and fluency rank inverted) is invisible by
 * inspection — a table with the colors backwards still looks like a working table.
 */

import { describe, expect, it } from 'vitest';
import {
  clampTierThresholds, statCell, statWindows, updatedTierThresholds,
  type SolveStatField, type StatSample, type TierThresholds,
} from '../src/solve/solveStats';

const values = (...vs: number[]): StatSample[] => vs.map((value) => ({ kind: 'value', value }));

/** The "last" kind has a window of 1, so each sample is its own window value. */
const LAST = 'time' as const;

const DEFAULTS: TierThresholds = { middle: 0.5, top: 0.8 };

/**
 * A move-derived metric that has not been computed yet is NOT a DNF, and the difference is the
 * whole point of `StatSample.missing` existing next to `dnf`. Anyone whose history predates the
 * metrics (an imported backup, say) sees these cells on the Solve tab's stat table, and a red
 * "DNF" there claims a failed solve that never happened.
 */
describe('a not-yet-computed metric', () => {
  const withMissing: StatSample[] = [
    ...values(2.1, 2.4, 2.2, 2.6, 2.3),
    { kind: 'missing' },
  ];

  it('reads as an empty cell, never as a DNF', () => {
    const cell = statCell(withMissing, LAST, 'tps', { thresholds: DEFAULTS });
    expect(cell.currentIsDNF).toBe(false);
    expect(cell.current).toBeNull();
    expect(cell.tier).toBe('none');
    expect(cell.percentile).toBeNull();
  });

  it('still reports the best of the windows that DO have values', () => {
    // TPS is higher-is-better, so "best" is the maximum of the five real samples.
    const cell = statCell(withMissing, LAST, 'tps', { thresholds: DEFAULTS });
    expect(cell.best).toBeCloseTo(2.6, 10);
    expect(statWindows(withMissing, LAST, 'tps')).toHaveLength(5);
  });

  it('is still distinguishable from a real DNF, which does mark the cell', () => {
    const cell = statCell([...values(2.1, 2.4, 2.2, 2.6, 2.3), { kind: 'dnf', value: null }],
                          LAST, 'tps', { thresholds: DEFAULTS });
    expect(cell.currentIsDNF).toBe(true);
    expect(cell.tier).toBe('dnf');
  });
});

describe('tier bands', () => {
  // 10 values; for a lower-is-better field the current one beats however many are larger.
  const history = values(10, 9, 8, 7, 6, 5, 4, 3, 2, 1);

  it('ranks the current value by the fraction of history it beats', () => {
    // Current = 1, the fastest of ten: it beats the other nine.
    const cell = statCell(history, LAST, 'total', { thresholds: DEFAULTS });
    expect(cell.percentile).toBeCloseTo(0.9, 10);
    expect(cell.tier).toBe('top');
  });

  it('puts a mid-ranked value in the middle band', () => {
    // Current = 4, with six strictly slower values behind it: 60%, between the two thresholds.
    const cell = statCell(values(10, 9, 8, 7, 6, 5, 4, 3, 2, 4), LAST, 'total',
                          { thresholds: DEFAULTS });
    expect(cell.percentile).toBeCloseTo(0.6, 10);
    expect(cell.tier).toBe('middle');
  });

  it('puts a slow value in the bottom band', () => {
    const cell = statCell(values(1, 2, 3, 4, 5, 6, 7, 8, 9, 10), LAST, 'total',
                          { thresholds: DEFAULTS });
    expect(cell.percentile).toBeCloseTo(0, 10);
    expect(cell.tier).toBe('bottom');
  });

  it('inverts for TPS and fluency — a HIGH value is the good one', () => {
    // Identical population, opposite verdict: 10 is the worst total and the best TPS.
    const slowest = values(1, 2, 3, 4, 5, 6, 7, 8, 9, 10);
    expect(statCell(slowest, LAST, 'total', { thresholds: DEFAULTS }).tier).toBe('bottom');
    for (const field of ['tps', 'fluency'] as SolveStatField[]) {
      const cell = statCell(slowest, LAST, field, { thresholds: DEFAULTS });
      expect(cell.percentile, field).toBeCloseTo(0.9, 10);
      expect(cell.tier, field).toBe('top');
    }
  });

  it('follows the thresholds it is given', () => {
    const history2 = values(10, 9, 8, 7, 6, 5, 4, 3, 2, 1);
    // The same 90th-percentile value drops out of "top" once the bar is raised past it.
    expect(statCell(history2, LAST, 'total', { thresholds: { middle: 0.5, top: 0.95 } }).tier)
      .toBe('middle');
    expect(statCell(history2, LAST, 'total', { thresholds: { middle: 0.95, top: 0.98 } }).tier)
      .toBe('bottom');
  });

  it('defaults to 50/80 when no thresholds are passed', () => {
    const history2 = values(10, 9, 8, 7, 6, 5, 4, 3, 2, 1);
    expect(statCell(history2, LAST, 'total')).toEqual(
      statCell(history2, LAST, 'total', { thresholds: DEFAULTS }));
  });
});

describe('tier bands — no value to rank', () => {
  it('reports "none" when the history is shorter than the window', () => {
    const cell = statCell(values(5, 6), 'ao5', 'total');
    expect(cell.tier).toBe('none');
    expect(cell.percentile).toBeNull();
    expect(cell.current).toBeNull();
    expect(cell.best).toBeNull();
  });

  it('reports "dnf" for a DNF current window, and still knows the best', () => {
    const samples: StatSample[] = [...values(5, 6, 7), { kind: 'dnf', value: 9 }];
    const cell = statCell(samples, LAST, 'total');
    expect(cell.tier).toBe('dnf');
    expect(cell.current).toBeNull();
    expect(cell.currentIsDNF).toBe(true);
    // A DNF must not erase the history behind it.
    expect(cell.best).toBe(5);
    expect(cell.percentile).toBeNull();
  });
});

describe('statWindows', () => {
  it('is the population statCell ranks against', () => {
    const samples = values(10, 9, 8, 7, 6, 5, 4, 3, 2, 1);
    const windows = statWindows(samples, 'ao5', 'total');
    // Passing the population explicitly must not change the verdict — the cache path and the
    // recompute path are the same answer, which is the entire premise of memoizing it.
    expect(statCell(samples, 'ao5', 'total', { windows }))
      .toEqual(statCell(samples, 'ao5', 'total'));
    expect(windows).toHaveLength(6);   // 10 samples, window of 5
  });

  it('skips windows that have no value', () => {
    const samples: StatSample[] = [
      ...values(5, 6, 7), { kind: 'dnf', value: null }, { kind: 'dnf', value: null },
      ...values(8, 9),
    ];
    // Any ao5 window holding two DNFs is itself a DNF and contributes nothing.
    expect(statWindows(samples, 'ao5', 'total').length).toBeLessThan(3);
  });
});

describe('threshold clamping', () => {
  it('keeps a 5-point gap and stays off the extremes', () => {
    expect(clampTierThresholds(0.5, 0.8)).toEqual({ middle: 0.5, top: 0.8 });
    expect(clampTierThresholds(0, 0)).toEqual({ middle: 0.05, top: 0.1 });
    expect(clampTierThresholds(2, 2)).toEqual({ middle: 0.93, top: 0.98 });
    // Inverted input is repaired rather than kept: top always ends up above middle.
    const repaired = clampTierThresholds(0.9, 0.2);
    expect(repaired.top).toBeGreaterThanOrEqual(repaired.middle + 0.05);
  });

  it('rejects garbage stored values by clamping, not by throwing', () => {
    const c = clampTierThresholds(-1, 5);
    expect(c.middle).toBe(0.05);
    expect(c.top).toBe(0.98);
  });

  it('moves one threshold without letting it cross the other', () => {
    const start: TierThresholds = { middle: 0.5, top: 0.8 };
    // Dragging the middle divider up past the top one stops 5 points short of it.
    expect(updatedTierThresholds(start, 'middle', 0.95).middle).toBeCloseTo(0.75, 10);
    // ...and the top one down past the middle, likewise.
    expect(updatedTierThresholds(start, 'top', 0.1).top).toBeCloseTo(0.55, 10);
    // A drag inside the legal range is taken verbatim.
    expect(updatedTierThresholds(start, 'middle', 0.3).middle).toBeCloseTo(0.3, 10);
    expect(updatedTierThresholds(start, 'top', 0.9).top).toBeCloseTo(0.9, 10);
  });

  it('never moves the threshold that was not dragged', () => {
    const start: TierThresholds = { middle: 0.5, top: 0.8 };
    expect(updatedTierThresholds(start, 'middle', 0.95).top).toBe(0.8);
    expect(updatedTierThresholds(start, 'top', 0.1).middle).toBe(0.5);
  });
});
