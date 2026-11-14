/**
 * Port of `BLDTrainer/Models/CubeSolver.swift` — two-phase (Kociemba-style) solver.
 *
 * Coordinates:
 *   twist = corner orientation (base-3 over co[0..6], 0..2186)
 *   flip  = edge orientation   (base-2 over eo[0..10], 0..2047)
 *   slice = which 4 of the 12 edge positions hold FR/FL/BL/BR (8..11), 0..494
 *
 * Phase 1 drives (twist, flip, slice) to 0 — the G1 subgroup reachable by <U,D,L2,R2,F2,B2> —
 * and phase 2 solves the remaining G1 state with G1 moves only. Both phases are classic IDA*.
 *
 * The COMBINED phase-2 pruning tables are the load-bearing part: an earlier variant pruning
 * phase 2 with three independent single-coordinate tables had a multi-second worst case, since
 * the max of weak heuristics barely dents the 40320x40320x24 space. Do not "simplify" them back.
 *
 * Difference from Swift: every table is a typed array. The Swift version used `[[Int]]`, which
 * on a 64-bit machine is fine; in JS a nested plain-array `cornerPermMove` is 400k boxed values
 * and both allocation and access cost far more than the flat `Int32Array` used here.
 */

import { CubeState, MOVES } from '../cube/CubeState';

export interface SolverMove {
  face: number;
  /** 0 = quarter, 1 = double, 2 = inverse. */
  power: number;
}

// MARK: - Combinatorics helpers

const BINOM: number[][] = (() => {
  const b: number[][] = Array.from({ length: 13 }, () => new Array<number>(13).fill(0));
  for (let n = 0; n <= 12; n++) {
    b[n]![0] = 1;
    for (let k = 1; k <= n; k++) {
      b[n]![k] = b[n - 1]![k - 1]! + (k <= n - 1 ? b[n - 1]![k]! : 0);
    }
  }
  return b;
})();

/** Rank of an ascending 4-subset of {0..11} (combination number system). */
function combIndex(positions: readonly number[]): number {
  let idx = 0;
  for (let i = 0; i < positions.length; i++) idx += BINOM[positions[i]!]![i + 1]!;
  return idx;
}

/** Inverse of `combIndex`: the 4 ascending positions for a rank in 0..494. */
function combDecode(index: number): number[] {
  const result = new Array<number>(4).fill(0);
  let rem = index;
  let p = 11;
  for (let i = 3; i >= 0; i--) {
    while (BINOM[p]![i + 1]! > rem) p--;
    result[i] = p;
    rem -= BINOM[p]![i + 1]!;
    p--;
  }
  return result;
}

/** Rank of an n-element permutation (factorial number system). */
function permIndex(perm: readonly number[]): number {
  let idx = 0;
  for (let i = 0; i < perm.length - 1; i++) {
    let smaller = 0;
    for (let j = i + 1; j < perm.length; j++) if (perm[j]! < perm[i]!) smaller++;
    idx = idx * (perm.length - i) + smaller;
  }
  return idx;
}

function factorial(n: number): number {
  let f = 1;
  for (let i = 2; i <= n; i++) f *= i;
  return f;
}

function permDecode(index: number, n = 8): number[] {
  const available: number[] = Array.from({ length: n }, (_, i) => i);
  const result: number[] = [];
  let rem = index;
  let radix = n - 1;
  for (let i = 0; i < n - 1; i++) {
    const f = factorial(radix);
    const pick = Math.floor(rem / f);
    rem %= f;
    result.push(available.splice(pick, 1)[0]!);
    radix--;
  }
  result.push(available[0]!);
  return result;
}

// MARK: - Coordinate encode

export function twistIndex(co: readonly number[]): number {
  let idx = 0;
  let p = 1;
  for (let i = 0; i < 7; i++) {
    idx += co[i]! * p;
    p *= 3;
  }
  return idx;
}

export function flipIndex(eo: readonly number[]): number {
  let idx = 0;
  for (let i = 0; i < 11; i++) idx += eo[i]! << i;
  return idx;
}

/**
 * 0 means the slice pieces sit at positions 8-11 (the solved/G1 arrangement) — this is the
 * COMPLEMENT rank, since `combIndex` of that lexicographically largest combination is 494.
 */
export function sliceIndex(ep: readonly number[]): number {
  const positions: number[] = [];
  for (let i = 0; i < 12; i++) if (ep[i]! >= 8) positions.push(i);
  return 494 - combIndex(positions);
}

export function cornerPermIndex(cp: readonly number[]): number { return permIndex(cp); }
export function udEdgePermIndex(ep: readonly number[]): number { return permIndex(ep.slice(0, 8)); }
/** Permutation of the 4 slice pieces among themselves, 0..23. */
export function sliceSortedIndex(ep: readonly number[]): number {
  return permIndex(ep.slice(8, 12).map((v) => v - 8));
}

// MARK: - Coordinate decode (table building only)

function decodeCo(idx: number): number[] {
  const co = new Array<number>(8).fill(0);
  let rem = idx;
  for (let i = 0; i < 7; i++) { co[i] = rem % 3; rem = Math.floor(rem / 3); }
  let sum = 0;
  for (let i = 0; i < 7; i++) sum += co[i]!;
  co[7] = (3 - (sum % 3)) % 3;
  return co;
}

function decodeEo(idx: number): number[] {
  const eo = new Array<number>(12).fill(0);
  let rem = idx;
  for (let i = 0; i < 11; i++) { eo[i] = rem & 1; rem >>= 1; }
  let sum = 0;
  for (let i = 0; i < 11; i++) sum += eo[i]!;
  eo[11] = sum % 2;
  return eo;
}

function decodeSliceEp(idx: number): number[] {
  const positions = new Set(combDecode(494 - idx));
  const ep = new Array<number>(12).fill(0);
  const slicePieces = [8, 9, 10, 11];
  const udPieces = [0, 1, 2, 3, 4, 5, 6, 7];
  for (let pos = 0; pos < 12; pos++) {
    ep[pos] = positions.has(pos) ? slicePieces.shift()! : udPieces.shift()!;
  }
  return ep;
}

// MARK: - Per-move coordinate steppers

function timesFor(power: number): number {
  return power === 1 ? 2 : power === 2 ? 3 : 1;
}

function stepCo(co: readonly number[], face: number, power: number): number[] {
  const m = MOVES[face]!;
  let cur = co.slice();
  for (let t = 0; t < timesFor(power); t++) {
    const next = new Array<number>(8);
    for (let to = 0; to < 8; to++) next[to] = (cur[m.cp[to]!]! + m.co[to]!) % 3;
    cur = next;
  }
  return cur;
}

function stepEo(eo: readonly number[], face: number, power: number): number[] {
  const m = MOVES[face]!;
  let cur = eo.slice();
  for (let t = 0; t < timesFor(power); t++) {
    const next = new Array<number>(12);
    for (let to = 0; to < 12; to++) next[to] = (cur[m.ep[to]!]! + m.eo[to]!) % 2;
    cur = next;
  }
  return cur;
}

function stepEpFull(ep: readonly number[], face: number, power: number): number[] {
  const m = MOVES[face]!;
  let cur = ep.slice();
  for (let t = 0; t < timesFor(power); t++) {
    const next = new Array<number>(12);
    for (let to = 0; to < 12; to++) next[to] = cur[m.ep[to]!]!;
    cur = next;
  }
  return cur;
}

function stepCp(cp: readonly number[], face: number, power: number): number[] {
  const m = MOVES[face]!;
  let cur = cp.slice();
  for (let t = 0; t < timesFor(power); t++) {
    const next = new Array<number>(8);
    for (let to = 0; to < 8; to++) next[to] = cur[m.cp[to]!]!;
    cur = next;
  }
  return cur;
}

// MARK: - Move sets

/** All 18 face moves (face 0..5, power 0=single 1=double 2=inverse), phase 1. */
const ALL_MOVES: readonly SolverMove[] = (() => {
  const out: SolverMove[] = [];
  for (let f = 0; f < 6; f++) for (let p = 0; p < 3; p++) out.push({ face: f, power: p });
  return out;
})();

/** G1 generators for phase 2: U,U2,U',D,D2,D',L2,R2,F2,B2. */
const PHASE2_MOVES: readonly SolverMove[] = [
  { face: 0, power: 0 }, { face: 0, power: 1 }, { face: 0, power: 2 },
  { face: 3, power: 0 }, { face: 3, power: 1 }, { face: 3, power: 2 },
  { face: 4, power: 1 }, { face: 1, power: 1 }, { face: 2, power: 1 }, { face: 5, power: 1 },
];

// MARK: - Tables

interface Tables {
  twistMove: Int32Array;      // [idx * 18 + m]
  flipMove: Int32Array;
  sliceMove: Int32Array;
  cornerPermMove: Int32Array; // [idx * 10 + m]
  udEdgePermMove: Int32Array;
  sliceSortedMove: Int32Array;
  sliceTwistDist: Uint8Array;
  sliceFlipDist: Uint8Array;
  cornerSliceDist: Uint8Array;
  udEdgeSliceDist: Uint8Array;
}

let tables: Tables | null = null;

/**
 * BFS over combined index = other * coordSize + coord, where the two transition tables share
 * move indices. The frontier is a plain array of ints: at ~1M states a Set or Map costs far
 * more than the flat distance array being written.
 */
function bfsCombined(
  size: number, coordSize: number,
  coordMove: Int32Array, otherMove: Int32Array, moveCount: number,
): Uint8Array {
  const dist = new Uint8Array(size).fill(255);
  dist[0] = 0;
  let frontier: number[] = [0];
  let depth = 0;
  while (frontier.length) {
    const next: number[] = [];
    for (const state of frontier) {
      const other = Math.floor(state / coordSize);
      const coord = state % coordSize;
      for (let m = 0; m < moveCount; m++) {
        const newState = otherMove[other * moveCount + m]! * coordSize + coordMove[coord * moveCount + m]!;
        if (dist[newState] === 255) {
          dist[newState] = depth + 1;
          next.push(newState);
        }
      }
    }
    frontier = next;
    depth++;
  }
  return dist;
}

function buildTables(): Tables {
  const twistMove = new Int32Array(2187 * 18);
  for (let idx = 0; idx < 2187; idx++) {
    const co = decodeCo(idx);
    for (let m = 0; m < 18; m++) {
      const mv = ALL_MOVES[m]!;
      twistMove[idx * 18 + m] = twistIndex(stepCo(co, mv.face, mv.power));
    }
  }
  const flipMove = new Int32Array(2048 * 18);
  for (let idx = 0; idx < 2048; idx++) {
    const eo = decodeEo(idx);
    for (let m = 0; m < 18; m++) {
      const mv = ALL_MOVES[m]!;
      flipMove[idx * 18 + m] = flipIndex(stepEo(eo, mv.face, mv.power));
    }
  }
  const sliceMove = new Int32Array(495 * 18);
  for (let idx = 0; idx < 495; idx++) {
    const ep = decodeSliceEp(idx);
    for (let m = 0; m < 18; m++) {
      const mv = ALL_MOVES[m]!;
      sliceMove[idx * 18 + m] = sliceIndex(stepEpFull(ep, mv.face, mv.power));
    }
  }

  const cornerPermMove = new Int32Array(40320 * 10);
  for (let idx = 0; idx < 40320; idx++) {
    const cp = permDecode(idx);
    for (let m = 0; m < 10; m++) {
      const mv = PHASE2_MOVES[m]!;
      cornerPermMove[idx * 10 + m] = permIndex(stepCp(cp, mv.face, mv.power));
    }
  }
  const udEdgePermMove = new Int32Array(40320 * 10);
  for (let idx = 0; idx < 40320; idx++) {
    const udPerm = permDecode(idx);
    const ep = new Array<number>(12);
    for (let i = 0; i < 8; i++) ep[i] = udPerm[i]!;
    for (let i = 8; i < 12; i++) ep[i] = i;
    for (let m = 0; m < 10; m++) {
      const mv = PHASE2_MOVES[m]!;
      udEdgePermMove[idx * 10 + m] = permIndex(stepEpFull(ep, mv.face, mv.power).slice(0, 8));
    }
  }
  const sliceSortedMove = new Int32Array(24 * 10);
  for (let idx = 0; idx < 24; idx++) {
    const perm = permDecode(idx, 4);
    const ep = new Array<number>(12);
    for (let i = 0; i < 8; i++) ep[i] = i;
    for (let i = 0; i < 4; i++) ep[8 + i] = 8 + perm[i]!;
    for (let m = 0; m < 10; m++) {
      const mv = PHASE2_MOVES[m]!;
      const newEp = stepEpFull(ep, mv.face, mv.power);
      sliceSortedMove[idx * 10 + m] = permIndex(newEp.slice(8, 12).map((v) => v - 8));
    }
  }

  return {
    twistMove, flipMove, sliceMove, cornerPermMove, udEdgePermMove, sliceSortedMove,
    sliceTwistDist: bfsCombined(2187 * 495, 495, sliceMove, twistMove, 18),
    sliceFlipDist: bfsCombined(2048 * 495, 495, sliceMove, flipMove, 18),
    cornerSliceDist: bfsCombined(40320 * 24, 24, sliceSortedMove, cornerPermMove, 10),
    udEdgeSliceDist: bfsCombined(40320 * 24, 24, sliceSortedMove, udEdgePermMove, 10),
  };
}

/**
 * Forces the (lazily built) tables to be built now. Call this off the UI thread — in a Worker
 * or at least before first use — so the one-time build never blocks a frame.
 */
export function warmUp(): void {
  tables ??= buildTables();
}

function requireTables(): Tables {
  return (tables ??= buildTables());
}

// MARK: - Search

/**
 * Faces are 0=U,1=R,2=F,3=D,4=L,5=B, so the opposite of `f` is `(f+3)%6`. Successive moves on
 * one face merge into a single turn, and opposite-face pairs commute — exploring both orders
 * just doubles the work, so only the low-face-first order is searched.
 */
function isRedundant(face: number, lastFace: number): boolean {
  return face === lastFace || face + 3 === lastFace;
}

function search1(
  t: Tables, twist: number, flip: number, slice: number,
  remaining: number, lastFace: number, path: number[],
): boolean {
  if (twist === 0 && flip === 0 && slice === 0) {
    // A solution whose last move is itself a G1 move was already in G1 one move earlier, so a
    // shorter iteration found it — reject the redundant form.
    const last = path[path.length - 1];
    if (last !== undefined) {
      const f = Math.floor(last / 3);
      if (f === 0 || f === 3 || last % 3 === 1) return false;
    }
    return remaining === 0;
  }
  if (remaining === 0) return false;
  const h = Math.max(t.sliceTwistDist[twist * 495 + slice]!, t.sliceFlipDist[flip * 495 + slice]!);
  if (h > remaining) return false;
  for (let m = 0; m < 18; m++) {
    const face = Math.floor(m / 3);
    if (isRedundant(face, lastFace)) continue;
    path.push(m);
    if (search1(t, t.twistMove[twist * 18 + m]!, t.flipMove[flip * 18 + m]!,
                t.sliceMove[slice * 18 + m]!, remaining - 1, face, path)) return true;
    path.pop();
  }
  return false;
}

function phase1Solve(t: Tables, start: CubeState): SolverMove[] {
  const twist0 = twistIndex(start.co);
  const flip0 = flipIndex(start.eo);
  const slice0 = sliceIndex(start.ep);
  if (twist0 === 0 && flip0 === 0 && slice0 === 0) return [];

  const h0 = Math.max(t.sliceTwistDist[twist0 * 495 + slice0]!, t.sliceFlipDist[flip0 * 495 + slice0]!);
  for (let depth = h0; depth <= 12; depth++) {
    const path: number[] = [];
    if (search1(t, twist0, flip0, slice0, depth, -1, path)) return path.map((m) => ALL_MOVES[m]!);
  }
  return []; // unreachable for valid cube states (phase-1 depth is <= 12)
}

function search2(
  t: Tables, corner: number, ud: number, slice: number,
  remaining: number, lastFace: number, path: number[],
): boolean {
  if (corner === 0 && ud === 0 && slice === 0) return remaining === 0;
  if (remaining === 0) return false;
  const h = Math.max(t.cornerSliceDist[corner * 24 + slice]!, t.udEdgeSliceDist[ud * 24 + slice]!);
  if (h > remaining) return false;
  for (let m = 0; m < 10; m++) {
    const face = PHASE2_MOVES[m]!.face;
    if (isRedundant(face, lastFace)) continue;
    path.push(m);
    if (search2(t, t.cornerPermMove[corner * 10 + m]!, t.udEdgePermMove[ud * 10 + m]!,
                t.sliceSortedMove[slice * 10 + m]!, remaining - 1, face, path)) return true;
    path.pop();
  }
  return false;
}

function phase2Solve(t: Tables, start: CubeState): SolverMove[] {
  const corner0 = cornerPermIndex(start.cp);
  const ud0 = udEdgePermIndex(start.ep);
  const slice0 = sliceSortedIndex(start.ep);
  if (corner0 === 0 && ud0 === 0 && slice0 === 0) return [];

  const h0 = Math.max(t.cornerSliceDist[corner0 * 24 + slice0]!, t.udEdgeSliceDist[ud0 * 24 + slice0]!);
  for (let depth = h0; depth <= 18; depth++) {
    const path: number[] = [];
    if (search2(t, corner0, ud0, slice0, depth, -1, path)) return path.map((m) => PHASE2_MOVES[m]!);
  }
  return []; // unreachable for valid G1 states (phase-2 depth is <= 18)
}

// MARK: - Public API

/**
 * Concatenates two move sequences, merging or cancelling same-face turns — including pairs
 * separated only by opposite-face moves (`U2 D2 U'` -> `U D2`, since U and D commute).
 *
 * The two phases are solved independently, so naively appending them leaves such pairs behind.
 */
export function concatenateMoves(first: readonly SolverMove[], second: readonly SolverMove[]): SolverMove[] {
  const result: SolverMove[] = [...first, ...second];

  let changed = true;
  while (changed) {
    changed = false;

    // First pass: directly adjacent same-face moves.
    for (let i = 0; i + 1 < result.length; i++) {
      if (result[i]!.face !== result[i + 1]!.face) continue;
      const combined = (result[i]!.power + 1 + result[i + 1]!.power + 1) % 4;
      result.splice(i + 1, 1);
      if (combined !== 0) result[i] = { face: result[i]!.face, power: combined - 1 };
      else result.splice(i, 1);
      changed = true;
      break;
    }
    if (changed) continue;

    // Second pass: same-face moves separated only by opposite-face moves.
    outer:
    for (let i = 0; i + 2 < result.length; i++) {
      for (let j = i + 2; j < result.length; j++) {
        if (result[i]!.face !== result[j]!.face) continue;
        const opposite = (result[i]!.face + 3) % 6;
        let canMerge = true;
        for (let k = i + 1; k < j; k++) {
          if (result[k]!.face !== opposite) { canMerge = false; break; }
        }
        if (!canMerge) continue;
        const combined = (result[i]!.power + 1 + result[j]!.power + 1) % 4;
        result.splice(j, 1);
        if (combined !== 0) result[i] = { face: result[i]!.face, power: combined - 1 };
        else result.splice(i, 1);
        changed = true;
        break outer;
      }
    }
  }

  return result;
}

/** The moves that solve `state` to identity when applied in order. */
export function solve(state: CubeState): SolverMove[] {
  if (state.isSolved) return [];
  const t = requireTables();
  const p1 = phase1Solve(t, state);
  const mid = state.clone();
  for (const mv of p1) mid.applyMove(mv.face, mv.power);
  const p2 = phase2Solve(t, mid);
  return concatenateMoves(p1, p2);
}

const FACE_LETTERS = ['U', 'R', 'F', 'D', 'L', 'B'];
const POWER_SUFFIX = ['', '2', "'"];

export function moveToString(m: SolverMove): string {
  return FACE_LETTERS[m.face]! + POWER_SUFFIX[m.power]!;
}

export function movesToString(moves: readonly SolverMove[]): string {
  return moves.map(moveToString).join(' ');
}
