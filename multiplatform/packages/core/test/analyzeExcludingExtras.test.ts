/**
 * Port of the DNF re-analysis half of `BLDTrainerTests/SolveAnalyzerTests.swift` — the
 * successful reconstruction hiding inside a one-slip DNF.
 *
 * End to end: build a stream with a known slip, localize it, then `analyzeExcludingExtras`
 * must reconstruct the solve as if it had succeeded, with the blamed executed moves
 * re-inserted for display (carrying their raw-stream indices) and intended-but-not-executed
 * tokens present as synthetic null-index moves, so the alg lookup sees the intended alg.
 */

import { describe, expect, it } from 'vitest';
import { CubeState } from '../src/cube/CubeState';
import {
  analyzeExcludingExtras, invAlg, type CorrectedAnalysis,
} from '../src/reconstruction/solveAnalyzer';
import { localize } from '../src/reconstruction/solveMistakeLocalizer';
import { PHYSICAL_TOKENS } from '../src/reconstruction/solveMistakeDetector';
import { BufferOrder } from '../src/bld/stickerMap';

const buffers = new BufferOrder();
const options = { buffers };

const comm = "R U R' D R U' R' D'".split(' '); // corner 3-cycle commutator
const uPerm = "R U' R U R U R U' R' U' R2".split(' '); // Ua perm — edge 3-cycle

function syntheticTimes(moves: readonly string[]): number[] {
  return moves.map((_, i) => i);
}

/** Replays scramble + executed to the residual the localizer sees at DNF time. */
function residual(scramble: string, executed: readonly string[]): CubeState {
  const s = new CubeState();
  s.applyAlgorithm(scramble);
  for (const m of executed) s.applyMoveString(m);
  return s;
}

/**
 * The corrected analysis must be the clean 2-alg reconstruction, with every executed move —
 * blamed ones included — appearing exactly once, re-inserted at its raw index.
 */
function assertTwoAlgReconstruction(
  corrected: CorrectedAnalysis, moves: readonly string[], times: readonly number[],
): void {
  expect(corrected.algs.length,
    `expected the clean 2-alg reconstruction, got ${corrected.algs.map((a) => a.type.kind).join(', ')}`)
    .toBe(2);
  expect(corrected.algs.some((a) => a.type.kind === 'mistake'),
    'no mistake block — the corrected stream is a successful solve').toBe(false);
  const allRaw = corrected.algs
    .flatMap((a) => a.rawIndices)
    .filter((r): r is number => r !== null)
    .sort((a, b) => a - b);
  expect(allRaw).toEqual(moves.map((_, i) => i));
  for (const e of corrected.extraIndices) {
    const alg = corrected.algs.find((a) => a.rawIndices.includes(e));
    expect(alg, `extra move ${e} not re-inserted into any row`).toBeDefined();
    // The row's span covers the re-inserted move's timestamp.
    expect(alg!.startTime).toBeLessThanOrEqual(times[e]!);
    expect(alg!.endTime).toBeGreaterThanOrEqual(times[e]!);
  }
}

describe('extra move', () => {
  it('reconstructs both algs with the extra move re-inserted', () => {
    const clean = [...comm, ...uPerm];
    const scramble = invAlg(clean).join(' ');
    const extraIdx = comm.length;
    const moves = clean.slice();
    moves.splice(extraIdx, 0, 'F'); // the slip, at the seam
    const times = syntheticTimes(moves);

    const loc = localize(moves, residual(scramble, moves));
    expect(loc).not.toBeNull();
    expect(loc!.kind).toBe('extra');
    expect(loc!.corrections.length).toBeGreaterThan(0);

    const corrected = analyzeExcludingExtras(moves, times, loc!, scramble, options);
    expect(corrected).not.toBeNull();
    assertTwoAlgReconstruction(corrected!, moves, times);
    expect([...corrected!.extraIndices]).toEqual([extraIdx]);
    const row = corrected!.algs.find((a) => a.rawIndices.includes(extraIdx))!;
    expect(row.moves[row.rawIndices.indexOf(extraIdx)]).toBe('F');
  });

  it('still reconstructs when the extra move is ambiguous', () => {
    // An extra move next to a same-face alg move smears across several commuting readings —
    // the localizer's highlight union cannot be removed wholesale (a real "still shows Mistake
    // somewhere here" bug); the per-candidate corrections must be tried until one verifies.
    const clean = [...comm, ...uPerm];
    const scramble = invAlg(clean).join(' ');
    const moves = clean.slice();
    moves.splice(comm.length, 0, 'R'); // extra R right before uPerm's leading R
    const times = syntheticTimes(moves);

    const loc = localize(moves, residual(scramble, moves));
    expect(loc!.kind).toBe('extra');

    const corrected = analyzeExcludingExtras(moves, times, loc!, scramble, options);
    expect(corrected).not.toBeNull();
    assertTwoAlgReconstruction(corrected!, moves, times);
    expect(corrected!.extraIndices.size).toBe(1);
    for (const i of corrected!.extraIndices) expect(loc!.highlightIndices.has(i)).toBe(true);
  });
});

describe('slice slip', () => {
  it('reconstructs the tail in the hands frame', () => {
    // A physical slice mid-solve: the cube records its outer compensation and the whole tail in
    // a rotated frame. The correction must drop the compensation window AND relabel the tail
    // back — the reconstruction then shows the algs the user actually executed, verbatim.
    const slotNames = ['U', 'R', 'F', 'D', 'L', 'B'];
    const slotIndex: Record<string, number> = { U: 0, R: 1, F: 2, D: 3, L: 4, B: 5 };

    for (const name of ['M', 'M2', "E'"]) {
      const token = PHYSICAL_TOKENS.find((t) => t.name === name)!;
      const comp = token.tracked.flatMap((t) => (t.endsWith('2') ? [t[0]!, t[0]!] : [t]));
      const relabeledTail = uPerm.map(
        (m) => slotNames[token.state.centers[slotIndex[m[0]!]!]!]! + m.slice(1));
      const moves = [...comm, ...comp, ...relabeledTail];
      const times = syntheticTimes(moves);
      const scramble = invAlg([...comm, ...uPerm]).join(' ');

      const loc = localize(moves, residual(scramble, moves));
      expect(loc, `${name} slip not localized`).not.toBeNull();
      expect(loc!.summary).toContain(`extra ${name} `);

      const corrected = analyzeExcludingExtras(moves, times, loc!, scramble, options);
      expect(corrected, `${name}: no correction verified`).not.toBeNull();
      assertTwoAlgReconstruction(corrected!, moves, times);
      // The verified window can shift across commuting neighbours (an M's window may trade its
      // R for the tail's leading R — physically identical), so assert size and containment in
      // the union rather than the exact indices.
      expect(corrected!.extraIndices.size, `${name}: wrong window size`).toBe(comp.length);
      for (const i of corrected!.extraIndices) {
        expect(loc!.highlightIndices.has(i), `${name}: window outside the union`).toBe(true);
      }
      // The tail row shows the hands-frame uPerm, minus the re-inserted compensation moves.
      const tailRow = corrected!.algs[1]!;
      const ownMoves = tailRow.rawIndices
        .map((r, i) => ({ r, i }))
        .filter(({ r }) => r === null || !corrected!.extraIndices.has(r))
        .map(({ i }) => tailRow.moves[i]!);
      expect(ownMoves, `${name}: tail not relabeled back to the hands frame`).toEqual(uPerm);
    }
  });
});

describe('wrong move', () => {
  it('substitutes the intended token and keeps the executed one for display', () => {
    // The real field case that still showed "Mistake somewhere here". The executed move
    // re-enters the row at its raw index (so it renders as the blamed move), while the
    // intended token enters as a synthetic null-index move so the alg lookup sees the
    // intended alg.
    const clean = [...comm, ...uPerm];
    const scramble = invAlg(clean).join(' ');
    const moves = clean.slice();
    const wrongIdx = 3;
    const intended = moves[wrongIdx]!; // "D"
    moves[wrongIdx] = 'F'; // executed F where D belonged
    const times = syntheticTimes(moves);

    const loc = localize(moves, residual(scramble, moves));
    expect(loc!.kind).toBe('wrong');
    expect(loc!.corrections.length).toBeGreaterThan(0);

    const corrected = analyzeExcludingExtras(moves, times, loc!, scramble, options);
    expect(corrected).not.toBeNull();
    assertTwoAlgReconstruction(corrected!, moves, times);
    expect([...corrected!.extraIndices]).toEqual([wrongIdx]);

    const row = corrected!.algs.find((a) => a.rawIndices.includes(wrongIdx))!;
    const pos = row.rawIndices.indexOf(wrongIdx);
    expect(row.moves[pos], 'the executed move is what renders as the mistake').toBe('F');
    expect(row.rawIndices.some((r, i) => r === null && row.moves[i] === intended),
      `intended ${intended} not present as a synthetic move in ${row.moves.join(' ')}`).toBe(true);
  });
});

describe('missing move', () => {
  it('inserts the intended token with nothing to highlight', () => {
    const clean = [...comm, ...uPerm];
    const scramble = invAlg(clean).join(' ');
    const moves = clean.slice();
    const [skipped] = moves.splice(comm.length + 2, 1); // uPerm's 3rd move; faces differ around it
    const times = syntheticTimes(moves);

    const loc = localize(moves, residual(scramble, moves));
    expect(loc!.kind).toBe('missing');

    const corrected = analyzeExcludingExtras(moves, times, loc!, scramble, options);
    expect(corrected).not.toBeNull();
    assertTwoAlgReconstruction(corrected!, moves, times);
    expect(corrected!.extraIndices.size, 'nothing executed to highlight').toBe(0);
    expect(corrected!.algs.some(
      (a) => a.rawIndices.some((r, i) => r === null && a.moves[i] === skipped)),
    `skipped ${skipped} not present as a synthetic move`).toBe(true);
  });
});

describe('verification', () => {
  it('rejects a correction that does not replay to solved', () => {
    // Bogus blame must yield null so callers fall back to the plain analysis.
    const clean = [...comm, ...uPerm];
    const scramble = invAlg(clean).join(' ');
    const moves = clean.slice();
    moves.splice(comm.length, 0, 'F');
    const loc = {
      corrections: [{
        removedIndices: new Set([0]),
        tailRelabel: null,
        replacements: new Map<number, string>(),
        insertions: new Map<number, string>(),
      }],
    };
    expect(analyzeExcludingExtras(moves, syntheticTimes(moves), loc, scramble, options)).toBeNull();
  });
});
