/**
 * Port of `BLDTrainer/Models/SolveScrambleGenerator.swift` — random-state scrambles per solve
 * type.
 *
 * Every scramble originates from a random TARGET state rather than a random move sequence, so
 * corners-only and edges-only drills produce a cube that really has only those pieces scrambled.
 */

import { CubeState } from '../cube/CubeState';
import { solve, type SolverMove } from './cubeSolver';
import type { SolveType } from '../storage/solveTimesStorage';
import type { Rng } from '../bld/pairGenerator';

export const SOLVE_TYPE_LABELS: Readonly<Record<SolveType, string>> = {
  normal: 'Normal',
  cornersOnly: 'Corners only',
  edgesOnly: 'Edges only',
};

function randInt(rng: Rng, upperExclusive: number): number {
  return Math.floor(rng() * upperExclusive);
}

function shuffledRange(n: number, rng: Rng): number[] {
  const a = Array.from({ length: n }, (_, i) => i);
  for (let i = n - 1; i > 0; i--) {
    const j = randInt(rng, i + 1);
    [a[i], a[j]] = [a[j]!, a[i]!];
  }
  return a;
}

/**
 * Whether a scramble produces a state with parity (odd corner+edge permutation).
 *
 * Every quarter turn is an odd permutation and a half turn is even, so this is simply the count
 * of quarter-turn tokens mod 2 — scrambles are always applied to a solved cube, so no
 * permutation maths is needed.
 */
export function hasParity(scrambleMoves: readonly string[]): boolean {
  return scrambleMoves.filter((m) => !m.includes('2')).length % 2 === 1;
}

function permutationParity(perm: readonly number[]): number {
  const p = perm.slice();
  let swaps = 0;
  for (let i = 0; i < p.length; i++) {
    while (p[i] !== i) {
      const j = p[i]!;
      [p[i], p[j]] = [p[j]!, p[i]!];
      swaps++;
    }
  }
  return swaps % 2;
}

function randomCornerOrientation(rng: Rng): number[] {
  const co = Array.from({ length: 7 }, () => randInt(rng, 3));
  const sum = co.reduce((a, b) => a + b, 0);
  co.push((3 - (sum % 3)) % 3);
  return co;
}

function randomEdgeOrientation(rng: Rng): number[] {
  const eo = Array.from({ length: 11 }, () => randInt(rng, 2));
  eo.push(eo.reduce((a, b) => a + b, 0) % 2);
  return eo;
}

export function randomTargetState(type: SolveType, rng: Rng = Math.random): CubeState {
  const state = new CubeState();
  if (type === 'normal') {
    state.cp = shuffledRange(8, rng);
    state.co = randomCornerOrientation(rng);
    state.ep = shuffledRange(12, rng);
    state.eo = randomEdgeOrientation(rng);
    if (permutationParity(state.cp) !== permutationParity(state.ep)) {
      [state.ep[0], state.ep[1]] = [state.ep[1]!, state.ep[0]!]; // UR <-> UF
    }
  } else if (type === 'cornersOnly') {
    state.ep = Array.from({ length: 12 }, (_, i) => i);
    state.eo = new Array<number>(12).fill(0);
    state.cp = shuffledRange(8, rng);
    state.co = randomCornerOrientation(rng);
    if (permutationParity(state.cp) !== 0) {
      // UR <-> UF, the accepted convention for corners-only drilling.
      [state.ep[0], state.ep[1]] = [state.ep[1]!, state.ep[0]!];
    }
  } else {
    state.cp = Array.from({ length: 8 }, (_, i) => i);
    state.co = new Array<number>(8).fill(0);
    state.ep = shuffledRange(12, rng);
    state.eo = randomEdgeOrientation(rng);
    if (permutationParity(state.ep) !== 0) {
      // UFR <-> UBR, the accepted convention for edges-only drilling.
      [state.cp[0], state.cp[3]] = [state.cp[3]!, state.cp[0]!];
    }
  }
  return state;
}

const FACE_LETTERS = ['U', 'R', 'F', 'D', 'L', 'B'];
const POWER_SUFFIX = ['', '2', "'"];

function moveString(m: SolverMove): string {
  return FACE_LETTERS[m.face]! + POWER_SUFFIX[m.power]!;
}

function invert(m: SolverMove): SolverMove {
  return { face: m.face, power: m.power === 0 ? 2 : m.power === 2 ? 0 : 1 };
}

/**
 * The move sequence that takes a cube at `origin` to `target`.
 *
 * With `origin` solved this is a normal scramble; with `origin` set to the cube's current
 * (unsolved) state it is the DNF-adjusted "next scramble from here" sequence.
 */
export function scrambleMoves(target: CubeState, origin: CubeState = new CubeState()): string[] {
  const relative = origin.inverse.applying(target);
  const solveSequence = solve(relative);
  return solveSequence.slice().reverse().map((m) => moveString(invert(m)));
}

/**
 * Exercises exactly the path the app uses: generate a target, produce the displayed scramble
 * STRINGS, parse them back through the same move parser the app uses, and check the result
 * equals the target. Returns the number of failures.
 */
export function runScrambleSelfTest(trialsPerType = 20, rng: Rng = Math.random): number {
  let failures = 0;
  for (const type of ['normal', 'cornersOnly', 'edgesOnly'] as SolveType[]) {
    for (let trial = 0; trial < trialsPerType; trial++) {
      const target = randomTargetState(type, rng);

      const applied = new CubeState();
      for (const move of scrambleMoves(target)) applied.applyMoveString(move);
      if (!applied.equals(target)) failures++;

      // The DNF-adjusted path, from an arbitrary unsolved origin.
      const origin = randomTargetState('normal', rng);
      const applied2 = origin.clone();
      for (const move of scrambleMoves(target, origin)) applied2.applyMoveString(move);
      if (!applied2.equals(target)) failures++;
    }
  }
  return failures;
}
