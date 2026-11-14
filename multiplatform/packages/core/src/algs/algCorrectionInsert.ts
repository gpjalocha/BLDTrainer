/**
 * Port of `AlgCorrectionInsert` from `BLDTrainer/Services/AlgDatabase.swift`.
 *
 * Renders a matched alg's display tokens with the CANCELLED (taken-back) moves of the executed
 * stream re-inserted at the point they were executed, relabeled through the drift orientation
 * in force there — so a row that carried a corrected mistake still shows the recognised alg,
 * with the mistake drawn where the hands made it, instead of falling back to raw outer moves.
 *
 * The subtle part is WHICH executed moves to blame. `correctionIndices` from the key
 * canonicalisation is only a HINT: it over-reports whenever a taken-back move sits next to an
 * identical alg move, because the adjacent-inverse scan flags overlapping pairs (`R' | R' R R'`
 * — an `R2` turned as two `R'` with a wobble in it — comes back as three flagged indices where
 * only two moves are extra). Re-inserting all of them made the line, and the 3D player's replay
 * of it, one move richer than the hands were. So the COUNT comes from the alg itself
 * (executed − expansion) and candidate blame sets are tried in turn until one reproduces the
 * executed stream exactly.
 */

import {
  applyRenderSequence, renderStatesEqual, solvedRenderState,
} from '../reconstruction/cubeRenderModel';

/** A rendered token of the corrected line, and whether it is one of the re-inserted moves. */
export interface AlgPiece {
  readonly token: string;
  readonly isCorrection: boolean;
}

type Orient = Record<string, string>;

/** base -> (outer components as (face, direction multiplier), optional whole-cube rotation). */
const EXPANSION: Readonly<Record<string, {
  faces: readonly (readonly [string, number])[];
  rot: readonly [string, number] | null;
}>> = {
  U: { faces: [['U', 1]], rot: null }, D: { faces: [['D', 1]], rot: null },
  L: { faces: [['L', 1]], rot: null }, R: { faces: [['R', 1]], rot: null },
  F: { faces: [['F', 1]], rot: null }, B: { faces: [['B', 1]], rot: null },
  M: { faces: [['L', -1], ['R', 1]], rot: ['x', -1] },
  E: { faces: [['U', 1], ['D', -1]], rot: ['y', -1] },
  S: { faces: [['F', -1], ['B', 1]], rot: ['z', 1] },
  r: { faces: [['L', 1]], rot: ['x', 1] }, l: { faces: [['R', 1]], rot: ['x', -1] },
  u: { faces: [['D', 1]], rot: ['y', 1] }, d: { faces: [['U', 1]], rot: ['y', -1] },
  f: { faces: [['B', 1]], rot: ['z', 1] }, b: { faces: [['F', 1]], rot: ['z', -1] },
  x: { faces: [], rot: ['x', 1] }, y: { faces: [], rot: ['y', 1] }, z: { faces: [], rot: ['z', 1] },
};

/** One clockwise quarter of each rotation, as source face -> destination face. */
const ROT_PERM: Readonly<Record<string, Readonly<Record<string, string>>>> = {
  x: { F: 'U', U: 'B', B: 'D', D: 'F', R: 'R', L: 'L' },
  y: { F: 'L', L: 'B', B: 'R', R: 'F', U: 'U', D: 'D' },
  z: { U: 'R', R: 'D', D: 'L', L: 'U', F: 'F', B: 'B' },
};

const IDENTITY_ORIENT: Orient = { U: 'U', D: 'D', L: 'L', R: 'R', F: 'F', B: 'B' };

/** Update the written-face -> actual-face map after `quarters` of a whole-cube rotation. */
function rotated(orient: Orient, axis: string, quarters: number): Orient {
  const perm = ROT_PERM[axis];
  if (!perm) return orient;
  const inv: Record<string, string> = {};
  for (const [src, dst] of Object.entries(perm)) inv[dst] = src;
  let out = { ...orient };
  const n = ((quarters % 4) + 4) % 4;
  for (let i = 0; i < n; i++) {
    const next: Orient = { ...out };
    for (const w of Object.keys(out)) next[w] = out[inv[w]!]!;
    out = next;
  }
  return out;
}

function amountOf(move: string): number {
  return move.endsWith("'") ? 3 : move.endsWith('2') ? 2 : 1;
}

interface Expanded {
  moves: string[];
  /** `cumulative[i]` = quarters emitted through token i. */
  cumulative: number[];
  /** `orientAfter[i]` = the written -> actual orientation in force after token i. */
  orientAfter: Orient[];
}

/**
 * A token list expanded into the outer QUARTER turns the hardware reports.
 *
 * Half turns count as the TWO events they are on the wire (`R2` -> `R R`); the old
 * one-per-face count put every run after a half turn one token too early.
 */
function expand(tokens: readonly string[]): Expanded | null {
  let orient = IDENTITY_ORIENT;
  const moves: string[] = [];
  const cumulative: number[] = [];
  const orientAfter: Orient[] = [];
  for (const tok of tokens) {
    const base = tok[0];
    const exp = base === undefined ? undefined : EXPANSION[base];
    if (!exp) return null;
    const amt = amountOf(tok);
    for (const [face, mult] of exp.faces) {
      const q = (((mult * amt) % 4) + 4) % 4;
      if (q === 0) continue;
      const actual = orient[face] ?? face;
      if (q === 3) moves.push(`${actual}'`);
      else for (let i = 0; i < q; i++) moves.push(actual);
    }
    if (exp.rot) orient = rotated(orient, exp.rot[0], exp.rot[1] * amt);
    cumulative.push(moves.length);
    orientAfter.push(orient);
  }
  return { moves, cumulative, orientAfter };
}

/**
 * The executed moves the alg's own expansion does not account for, by walking both streams
 * left to right: anything the expansion does not claim in order is an extra. Null when the
 * expansion is not contained in the executed stream at all — not a corrected execution of this
 * alg, so the caller falls back to raw.
 */
function extrasByAlignment(alg: readonly string[], executed: readonly string[]): number[] | null {
  const extras: number[] = [];
  let j = 0;
  for (const [i, move] of executed.entries()) {
    if (j < alg.length && alg[j] === move) j++;
    else extras.push(i);
  }
  return j === alg.length ? extras : null;
}

/**
 * Blame sets to try, best reading first: the reported indices when their count already matches,
 * then — since the over-report only ever pads a run at its ends — every contiguous sub-window of
 * the reported runs summing to `count`, and finally a plain left-to-right alignment.
 *
 * Sub-windows are needed rather than one clever rule because the executed stream is not a
 * literal expansion of the alg: a half turn can be turned either way and a slice's two outer
 * components arrive in either order, so which same-face move is "the alg's" is genuinely
 * ambiguous. Every valid reading reaches the same state, so the first that verifies is as good
 * as any.
 */
function extraCandidates(
  reported: ReadonlySet<number>, count: number,
  alg: readonly string[], executed: readonly string[],
): number[][] {
  const sorted = [...reported].filter((i) => i >= 0 && i < executed.length).sort((a, b) => a - b);
  const out: number[][] = [];
  if (sorted.length === count) out.push(sorted);

  // Maximal contiguous runs; the true extras are a contiguous window inside each, since a
  // mistake and its undo are consecutive events.
  const runs: number[][] = [];
  for (const i of sorted) {
    const last = runs[runs.length - 1];
    if (last && last[last.length - 1]! + 1 === i) last.push(i);
    else runs.push([i]);
  }
  if (sorted.length > count && runs.length <= 4) {
    let windows: number[][] = [[]];
    for (const run of runs) {
      const next: number[][] = [];
      for (const prefix of windows) {
        for (let len = 0; len <= run.length && prefix.length + len <= count; len++) {
          // Latest window first: the reading where the alg's own move comes BEFORE the
          // taken-back pair rather than after it.
          for (let start = run.length - len; start >= 0; start--) {
            if (len === 0 && start !== 0) continue;
            next.push([...prefix, ...run.slice(start, start + len)]);
          }
        }
      }
      windows = next.length > 256 ? next.slice(0, 256) : next;
    }
    const sortedKey = sorted.join(',');
    for (const w of windows) {
      if (w.length === count && w.join(',') !== sortedKey) out.push(w);
    }
  }

  const aligned = extrasByAlignment(alg, executed);
  if (aligned) out.push(aligned);
  return out;
}

/**
 * Build the rendered line: each contiguous run of extras goes after the display token whose
 * expansion covers the last real move before it, relabeled from the hardware frame into the
 * notation frame in force there.
 */
function place(
  extras: readonly number[], displayTokens: readonly string[],
  rawMoves: readonly string[], alg: Expanded,
): AlgPiece[] | null {
  const extraSet = new Set(extras);
  const runs: { start: number; moves: string[] }[] = [];
  let i = 0;
  while (i < extras.length) {
    let j = i;
    while (j + 1 < extras.length && extras[j + 1] === extras[j]! + 1) j++;
    const idxs = extras.slice(i, j + 1);
    if (idxs.some((k) => k >= rawMoves.length)) return null;
    runs.push({ start: idxs[0]!, moves: idxs.map((k) => rawMoves[k]!) });
    i = j + 1;
  }

  const insertions = new Map<number, string[]>(); // display position -> relabeled tokens
  for (const run of runs) {
    let n = 0;
    for (let k = 0; k < run.start; k++) if (!extraSet.has(k)) n++;
    let pos = 0;
    let orientHere = IDENTITY_ORIENT;
    if (n > 0) {
      const t = alg.cumulative.findIndex((c) => c >= n);
      if (t >= 0) {
        pos = t + 1;
        orientHere = alg.orientAfter[t]!;
      } else {
        pos = displayTokens.length;
        orientHere = alg.orientAfter[alg.orientAfter.length - 1] ?? IDENTITY_ORIENT;
      }
    }
    const inv: Record<string, string> = {}; // actual face -> written face
    for (const [w, a] of Object.entries(orientHere)) inv[a] = w;
    const relabeled = run.moves.map((m) => {
      const f = m[0];
      const w = f === undefined ? undefined : inv[f];
      return w === undefined ? m : w + m.slice(1);
    });
    const list = insertions.get(pos);
    if (list) list.push(...relabeled);
    else insertions.set(pos, relabeled);
  }

  const pieces: AlgPiece[] = [];
  for (let pos = 0; pos <= displayTokens.length; pos++) {
    for (const t of insertions.get(pos) ?? []) pieces.push({ token: t, isCorrection: true });
    if (pos < displayTokens.length) {
      pieces.push({ token: displayTokens[pos]!, isCorrection: false });
    }
  }
  return pieces;
}

/**
 * Does the rendered line turn what the cube reported?
 *
 * This is the invariant every consumer relies on — the solution card claims these are the moves
 * the hands made, and the 3D player only replays a row's native tokens when they reproduce its
 * raw transition. Exact move-for-move agreement is the normal case; the state fallback covers a
 * run of extras the cube reported INSIDE one display token (a mistake between the two quarters
 * of a half turn), which can only be drawn next to that token.
 */
function reproduces(pieces: readonly AlgPiece[], rawMoves: readonly string[]): boolean {
  const expanded = expand(pieces.map((p) => p.token))?.moves;
  if (!expanded) return false;
  if (expanded.length === rawMoves.length && expanded.every((m, i) => m === rawMoves[i])) {
    return true;
  }
  const solved = solvedRenderState();
  return renderStatesEqual(
    applyRenderSequence(solved, expanded), applyRenderSequence(solved, rawMoves));
}

/**
 * `displayTokens` with the cancelled moves of `rawMoves` re-inserted where they were executed.
 * Null when no reading reproduces the executed stream — the caller then falls back to rendering
 * the raw executed moves.
 */
export function insertCorrections(
  displayTokens: readonly string[],
  rawMoves: readonly string[],
  correctionIndices: ReadonlySet<number>,
): AlgPiece[] | null {
  if (!correctionIndices.size) return null;
  const alg = expand(displayTokens);
  if (!alg) return null;
  const extraCount = rawMoves.length - alg.moves.length;
  if (extraCount <= 0) return null;

  for (const extras of extraCandidates(correctionIndices, extraCount, alg.moves, rawMoves)) {
    const pieces = place(extras, displayTokens, rawMoves, alg);
    if (pieces && reproduces(pieces, rawMoves)) return pieces;
  }
  return null;
}

/** The outer quarter turns a token list expands to — the hardware's view of it. */
export function expandToOuterMoves(tokens: readonly string[]): string[] | null {
  return expand(tokens)?.moves ?? null;
}
