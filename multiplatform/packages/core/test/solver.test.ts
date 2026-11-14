/**
 * The two-phase solver, verified the only way that matters: every solution is replayed on the
 * state it claims to solve.
 *
 * This is also the port's performance guard. The Swift original was benchmarked at ~3 ms mean /
 * ~44 ms worst per solve; if a change here pushes the tail into the seconds, scramble
 * generation stalls the Solve tab and this suite is where that shows up.
 */

import { beforeAll, describe, expect, it } from 'vitest';
import { CubeState } from '../src/cube/CubeState';
import {
  concatenateMoves, movesToString, solve, warmUp,
  cornerPermIndex, flipIndex, sliceIndex, sliceSortedIndex, twistIndex, udEdgePermIndex,
} from '../src/solve/cubeSolver';

/** Deterministic xorshift — a failing scramble must be reproducible. */
function makeRng(seed: number): () => number {
  let s = seed;
  return () => {
    s ^= s << 13; s ^= s >>> 17; s ^= s << 5;
    return (s >>> 0) / 0x100000000;
  };
}

function randomState(rng: () => number, moves = 30): CubeState {
  const st = new CubeState();
  for (let k = 0; k < moves; k++) st.applyMove(Math.floor(rng() * 6), Math.floor(rng() * 3));
  return st;
}

beforeAll(() => { warmUp(); }, 120_000);

describe('coordinates', () => {
  it('are all zero for a solved cube', () => {
    const s = new CubeState();
    expect(twistIndex(s.co)).toBe(0);
    expect(flipIndex(s.eo)).toBe(0);
    expect(sliceIndex(s.ep)).toBe(0);
    expect(cornerPermIndex(s.cp)).toBe(0);
    expect(udEdgePermIndex(s.ep)).toBe(0);
    expect(sliceSortedIndex(s.ep)).toBe(0);
  });

  it('stay in range over random states', () => {
    const rng = makeRng(99);
    for (let i = 0; i < 200; i++) {
      const s = randomState(rng, 20);
      expect(twistIndex(s.co)).toBeGreaterThanOrEqual(0);
      expect(twistIndex(s.co)).toBeLessThan(2187);
      expect(flipIndex(s.eo)).toBeLessThan(2048);
      expect(sliceIndex(s.ep)).toBeLessThan(495);
      expect(cornerPermIndex(s.cp)).toBeLessThan(40320);
      expect(udEdgePermIndex(s.ep)).toBeLessThan(40320);
      expect(sliceSortedIndex(s.ep)).toBeLessThan(24);
    }
  });
});

describe('solve', () => {
  it('returns nothing for an already-solved cube', () => {
    expect(solve(new CubeState())).toEqual([]);
  });

  it('solves a one-move state in one move', () => {
    const s = new CubeState();
    s.applyMove(1, 0); // R
    expect(movesToString(solve(s))).toBe("R'");
  });

  it('solves 150 random states, and every solution replays to solved', () => {
    const rng = makeRng(12345);
    let worst = 0;
    let total = 0;
    let longest = 0;
    const n = 150;
    for (let i = 0; i < n; i++) {
      const st = randomState(rng);
      const t0 = performance.now();
      const sol = solve(st);
      const dt = performance.now() - t0;
      total += dt;
      worst = Math.max(worst, dt);
      longest = Math.max(longest, sol.length);

      const check = st.clone();
      for (const m of sol) check.applyMove(m.face, m.power);
      expect(check.isSolved, `state ${i} not solved by ${movesToString(sol)}`).toBe(true);
    }
    // Not minimal — two-phase averages ~22 moves, which is fine for scrambles.
    expect(longest).toBeLessThanOrEqual(30);
    // Generous vs the Swift ~44 ms worst case: CI runners are slow and this must not flake.
    // It still catches a regression that puts the tail back into seconds.
    expect(worst, `worst solve took ${worst.toFixed(0)} ms`).toBeLessThan(2000);
    expect(total / n, `mean ${(total / n).toFixed(1)} ms`).toBeLessThan(200);
  }, 120_000);
});

describe('concatenateMoves', () => {
  it('merges adjacent same-face turns', () => {
    // R + R = R2
    expect(concatenateMoves([{ face: 1, power: 0 }], [{ face: 1, power: 0 }]))
      .toEqual([{ face: 1, power: 1 }]);
  });

  it('cancels a face against its inverse', () => {
    expect(concatenateMoves([{ face: 1, power: 0 }], [{ face: 1, power: 2 }])).toEqual([]);
  });

  it('merges across a commuting opposite-face move (U2 D2 U- -> U D2)', () => {
    const out = concatenateMoves(
      [{ face: 0, power: 1 }, { face: 3, power: 1 }],
      [{ face: 0, power: 2 }],
    );
    expect(movesToString(out)).toBe('U D2');
  });

  it('never changes the state the sequence produces', () => {
    const rng = makeRng(777);
    for (let i = 0; i < 300; i++) {
      const a = Array.from({ length: 6 }, () => ({
        face: Math.floor(rng() * 6), power: Math.floor(rng() * 3),
      }));
      const b = Array.from({ length: 6 }, () => ({
        face: Math.floor(rng() * 6), power: Math.floor(rng() * 3),
      }));
      const plain = new CubeState();
      for (const m of [...a, ...b]) plain.applyMove(m.face, m.power);
      const merged = new CubeState();
      for (const m of concatenateMoves(a, b)) merged.applyMove(m.face, m.power);
      expect(merged.equals(plain)).toBe(true);
    }
  });
});
