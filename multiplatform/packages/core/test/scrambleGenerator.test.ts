/**
 * Scramble generation, verified end to end through the same path the app uses: generate a
 * target, render the scramble to STRINGS, parse those strings back, and check the cube lands on
 * the target. This is the TypeScript equivalent of Swift's `runSelfTest`.
 */

import { beforeAll, describe, expect, it } from 'vitest';
import { CubeState } from '../src/cube/CubeState';
import { warmUp } from '../src/solve/cubeSolver';
import {
  hasParity, randomTargetState, runScrambleSelfTest, scrambleMoves,
} from '../src/solve/scrambleGenerator';
import type { SolveType } from '../src/storage/solveTimesStorage';

function makeRng(seed: number): () => number {
  let s = seed;
  return () => { s ^= s << 13; s ^= s >>> 17; s ^= s << 5; return (s >>> 0) / 0x100000000; };
}

beforeAll(() => { warmUp(); }, 120_000);

describe('random target states', () => {
  it('leaves edges solved for a corners-only scramble', () => {
    const rng = makeRng(4242);
    for (let i = 0; i < 50; i++) {
      const s = randomTargetState('cornersOnly', rng);
      expect(s.eo.every((v) => v === 0)).toBe(true);
      // Edge permutation is identity except the UR<->UF parity swap convention.
      const identity = s.ep.every((v, idx) => v === idx);
      const swapped = s.ep[0] === 1 && s.ep[1] === 0 && s.ep.slice(2).every((v, idx) => v === idx + 2);
      expect(identity || swapped, `ep was ${s.ep.join(',')}`).toBe(true);
    }
  });

  it('leaves corners solved for an edges-only scramble', () => {
    const rng = makeRng(1337);
    for (let i = 0; i < 50; i++) {
      const s = randomTargetState('edgesOnly', rng);
      expect(s.co.every((v) => v === 0)).toBe(true);
      const identity = s.cp.every((v, idx) => v === idx);
      const swapped = s.cp[0] === 3 && s.cp[3] === 0;
      expect(identity || swapped, `cp was ${s.cp.join(',')}`).toBe(true);
    }
  });

  it('always produces a physically solvable state', () => {
    const rng = makeRng(8888);
    for (const type of ['normal', 'cornersOnly', 'edgesOnly'] as SolveType[]) {
      for (let i = 0; i < 30; i++) {
        const s = randomTargetState(type, rng);
        expect(s.co.reduce((a, b) => a + b, 0) % 3).toBe(0);
        expect(s.eo.reduce((a, b) => a + b, 0) % 2).toBe(0);
        expect(new Set(s.cp).size).toBe(8);
        expect(new Set(s.ep).size).toBe(12);
      }
    }
  });
});

describe('hasParity', () => {
  it('counts quarter-turn tokens mod 2', () => {
    expect(hasParity(['R'])).toBe(true);
    expect(hasParity(['R2'])).toBe(false);
    expect(hasParity(['R', "U'"])).toBe(false);
    expect(hasParity(['R', 'U2', "F'"])).toBe(false);
    expect(hasParity(['R', 'U2', "F'", 'D'])).toBe(true);
  });
});

describe('scrambleMoves', () => {
  it('reaches the target from solved for every solve type', () => {
    const rng = makeRng(20260823);
    for (const type of ['normal', 'cornersOnly', 'edgesOnly'] as SolveType[]) {
      for (let i = 0; i < 15; i++) {
        const target = randomTargetState(type, rng);
        const applied = new CubeState();
        for (const m of scrambleMoves(target)) applied.applyMoveString(m);
        expect(applied.equals(target), `${type} trial ${i}`).toBe(true);
      }
    }
  }, 120_000);

  it('reaches the target from an arbitrary unsolved origin (the DNF-adjusted path)', () => {
    const rng = makeRng(555);
    for (let i = 0; i < 15; i++) {
      const origin = randomTargetState('normal', rng);
      const target = randomTargetState('normal', rng);
      const applied = origin.clone();
      for (const m of scrambleMoves(target, origin)) applied.applyMoveString(m);
      expect(applied.equals(target), `trial ${i}`).toBe(true);
    }
  }, 120_000);

  it('passes the full self-test with no failures', () => {
    expect(runScrambleSelfTest(8, makeRng(31337))).toBe(0);
  }, 180_000);
});
