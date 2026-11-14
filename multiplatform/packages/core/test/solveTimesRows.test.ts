/**
 * The times table's rows — one solve per row with the rolling averages that ended on it.
 *
 * The point of testing these rather than eyeballing the table: an average that is one solve
 * out of step, or that mishandles a DNF, still renders as a plausible column of numbers.
 */

import { describe, expect, it } from 'vitest';
import { solveTimesRows, type WindowResult } from '../src/solve/solveStats';
import type { SolveEntry } from '../src/storage/solveTimesStorage';

/** A solve with `total` seconds; memo/exec are split 40/60 so the columns stay distinguishable. */
function solve(total: number, opts: { dnf?: boolean; plusTwo?: boolean } = {}): SolveEntry {
  return {
    id: `s${total}-${opts.dnf ? 'x' : ''}${Math.random()}`,
    scramble: '',
    memoTime: total * 0.4,
    solveTime: total * 0.6,
    totalTime: total,
    dnf: opts.dnf ?? false,
    plusTwo: opts.plusTwo ?? false,
    date: 0,
  };
}

const value = (r: WindowResult): number | null => (r.kind === 'value' ? r.value : null);

describe('solveTimesRows', () => {
  it('numbers rows chronologically and carries each solve\'s own splits', () => {
    const rows = solveTimesRows([solve(10), solve(20), solve(30)]);
    expect(rows.map((r) => r.attempt)).toEqual([1, 2, 3]);
    expect(rows[2]!.total).toBe(30);
    expect(rows[2]!.memo).toBeCloseTo(12, 10);
    expect(rows[2]!.exec).toBeCloseTo(18, 10);
  });

  it('leaves a window unavailable until enough solves exist', () => {
    const rows = solveTimesRows([solve(10), solve(20)]);
    expect(rows[0]!.mo3.kind).toBe('unavailable');
    expect(rows[1]!.mo3.kind).toBe('unavailable');
    expect(rows[1]!.ao5.kind).toBe('unavailable');

    const three = solveTimesRows([solve(10), solve(20), solve(30)]);
    expect(value(three[2]!.mo3)).toBeCloseTo(20, 10);
    expect(three[2]!.ao5.kind).toBe('unavailable');
  });

  it('averages the TRAILING window, so each row differs from the next', () => {
    const rows = solveTimesRows([solve(10), solve(20), solve(30), solve(40)]);
    expect(value(rows[2]!.mo3)).toBeCloseTo(20, 10); // 10,20,30
    expect(value(rows[3]!.mo3)).toBeCloseTo(30, 10); // 20,30,40
  });

  it('trims best and worst for ao5, and only for ao5/ao12', () => {
    // 1,2,3,4,100 -> drop 1 and 100, mean(2,3,4) = 3. The untrimmed mo3 over the last three
    // is (3+4+100)/3, which is what makes the trimming visible at all.
    const rows = solveTimesRows([solve(1), solve(2), solve(3), solve(4), solve(100)]);
    expect(value(rows[4]!.ao5)).toBeCloseTo(3, 10);
    expect(value(rows[4]!.mo3)).toBeCloseTo((3 + 4 + 100) / 3, 10);
  });

  it('voids mo3 on any DNF but lets ao5 absorb exactly one', () => {
    // The DNF is the dropped worst, so ao5 = mean of the middle three of the four real times.
    const rows = solveTimesRows(
      [solve(1), solve(2), solve(3), solve(4), solve(9, { dnf: true })]);
    expect(rows[4]!.mo3.kind).toBe('dnf');
    expect(value(rows[4]!.ao5)).toBeCloseTo((2 + 3 + 4) / 3, 10);
  });

  it('voids ao5 once a window holds two DNFs', () => {
    const rows = solveTimesRows(
      [solve(1), solve(2), solve(3, { dnf: true }), solve(4), solve(5, { dnf: true })]);
    expect(rows[4]!.ao5.kind).toBe('dnf');
  });

  it('keeps a DNF\'s own recorded total on its row, flagged rather than hidden', () => {
    const rows = solveTimesRows([solve(12.5, { dnf: true })]);
    expect(rows[0]!.dnf).toBe(true);
    expect(rows[0]!.total).toBe(12.5);
  });

  it('limits the rows built without changing what the averages saw', () => {
    // 20 solves, last 5 kept. The oldest kept row is attempt 16, and its ao12 must still be
    // the average of attempts 5-16 — a limit that also truncated the samples would either
    // report `unavailable` here or average a shorter window.
    const all = Array.from({ length: 20 }, (_, i) => solve(i + 1));
    const limited = solveTimesRows(all, 5);
    expect(limited.map((r) => r.attempt)).toEqual([16, 17, 18, 19, 20]);
    const full = solveTimesRows(all);
    expect(limited.map((r) => r.ao12)).toEqual(full.slice(-5).map((r) => r.ao12));
    expect(value(limited[0]!.ao12)).toBeCloseTo(10.5, 10); // attempts 5..16, best+worst dropped

    // A limit past the end is simply everything.
    expect(solveTimesRows(all, 500)).toHaveLength(20);
  });

  it('computes ao12 over twelve solves', () => {
    // 1..12: drop 1 and 12, mean(2..11) = 6.5.
    const rows = solveTimesRows(Array.from({ length: 12 }, (_, i) => solve(i + 1)));
    expect(value(rows[11]!.ao12)).toBeCloseTo(6.5, 10);
    expect(rows[10]!.ao12.kind).toBe('unavailable');
  });
});
