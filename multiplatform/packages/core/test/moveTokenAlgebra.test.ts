/**
 * Port of `MoveTokenAlgebraTests` (in `BLDTrainerTests/SolveAnalyzerTests.swift`) — the layer
 * arithmetic and drift relabeling behind the solution card's seam merging.
 *
 * The field bug this exists for: a cancellation into a slice/wide edge token was appended
 * rather than merged (`… U M R'` / `R l' U …`), showing moves the hands never turned and
 * breaking the 3D player's token-to-timestamp mapping for those rows.
 *
 * Every claim is checked against `cubeRenderModel`, which is the geometric source of truth the
 * player itself replays.
 */

import { describe, expect, it } from 'vitest';
import {
  ALL_BASES, applyRenderSequence, renderStatesEqual, solvedRenderState, stickerFace,
  type Vec3,
} from '../src/reconstruction/cubeRenderModel';
import {
  applySeams, combine, combineSeamResidue, driftFaceMap, isRotation,
} from '../src/reconstruction/moveTokenAlgebra';

const ALL_TOKENS: string[] = ALL_BASES.flatMap((b) => ['', '2', "'"].map((s) => b + s));

function stateOf(sequence: readonly string[]) {
  return applyRenderSequence(solvedRenderState(), sequence);
}

function sameState(a: readonly string[], b: readonly string[]): boolean {
  return renderStatesEqual(stateOf(a), stateOf(b));
}

describe('combine', () => {
  it('reproduces the pair state in the render model, for every combinable pair', () => {
    let merges = 0;
    for (const a of ALL_TOKENS) {
      for (const b of ALL_TOKENS) {
        const c = combine(a, b);
        if (c === null) continue;
        merges++;
        const expected = c.kind === 'identity' ? [] : [c.token];
        expect(sameState([a, b], expected), `${a} ${b} -> ${expected.join(' ') || 'identity'}`)
          .toBe(true);
      }
    }
    expect(merges, 'all same-axis pairs should combine').toBeGreaterThan(300);
    expect(combine('U', 'R')).toBeNull();
  });

  it('handles the spot cases the display depends on', () => {
    expect(combine('M', "R'")).toEqual({ kind: 'single', token: "r'" });
    expect(combine('R', "l'")).toEqual({ kind: 'single', token: 'x' });
    expect(combine("S'", 'B')).toEqual({ kind: 'single', token: 'b' });
    expect(combine('b', "F'")).toEqual({ kind: 'single', token: "z'" });
    expect(combine('U2', 'U')).toEqual({ kind: 'single', token: "U'" });
    expect(combine("r'", 'x')).toEqual({ kind: 'single', token: "L'" });
    expect(combine("z'", 'z')).toEqual({ kind: 'identity' });
  });
});

describe('drift face map', () => {
  it('agrees with where the render model puts the center stickers', () => {
    // map[f] must be the center sitting at position f after the sequence.
    const normals: readonly (readonly [string, Vec3])[] = [
      ['U', [0, 1, 0]], ['D', [0, -1, 0]], ['R', [1, 0, 0]],
      ['L', [-1, 0, 0]], ['F', [0, 0, 1]], ['B', [0, 0, -1]],
    ];
    let seed = 0x5eed;
    const rnd = (n: number) => {
      seed = (seed * 1103515245 + 12345) & 0x7fffffff;
      return seed % n;
    };
    for (let trial = 0; trial < 200; trial++) {
      const seq = Array.from({ length: 1 + rnd(8) }, () => ALL_TOKENS[rnd(ALL_TOKENS.length)]!);
      const map = driftFaceMap(seq);
      const state = stateOf(seq);
      for (const [face, normal] of normals) {
        expect(map[face], `seq ${seq.join(' ')} face ${face}`)
          .toBe(stickerFace(state, normal, normal));
      }
    }
  });

  it('relabels a trailing cancel through the alg’s own drift', () => {
    // A trailing cancel is reported in the HARDWARE frame; after `R U S`, the hardware's `U`
    // is the notation's `R`, so the merge has to relabel before it can combine.
    expect(applySeams({
      displayAlg: 'R U S',
      leadingCancel: [], applyLeading: false,
      trailingCancel: ['U'], applyTrailing: true,
    })).toEqual(['R', 'U', 'S', "R'"]);
  });

  it('leaves an outer-only sequence on the identity map', () => {
    expect(driftFaceMap(['R', 'U', "R'", "U'"])).toEqual(driftFaceMap([]));
  });
});

describe('seam merging', () => {
  it('merges a slice/wide seam into one outer move (field case 1)', () => {
    // `… U' L' U M | l' U R' E R U'` executed as one `L'` at the seam (hardware cancel `R`).
    const tail = applySeams({
      displayAlg: "U' L' U M",
      leadingCancel: [], applyLeading: false,
      trailingCancel: ['R'], applyTrailing: true,
    });
    const head = applySeams({
      displayAlg: "l' U R' E R U'",
      leadingCancel: ['R'], applyLeading: true,
      trailingCancel: [], applyTrailing: false,
    });
    expect(tail).toEqual(["U'", "L'", 'U', "r'"]);
    expect(head).toEqual(['x', 'U', "R'", 'E', 'R', "U'"]);

    const combined = combineSeamResidue(tail, head);
    expect(combined).not.toBeNull();
    expect(combined!.tail).toEqual(["U'", "L'", 'U', "L'"]);
    expect(combined!.head).toEqual(['U', "R'", 'E', 'R', "U'"]);
  });

  it('makes a fully cancelled slice seam disappear (field case 2)', () => {
    // `… R U S' | S U' R` with the whole seam cancelled (hardware `F B'`): `S' B F' = z'`,
    // `F B' S = z`, and the z'/z regrip pair vanishes — zero seam moves, matching the stream.
    const tail = applySeams({
      displayAlg: "R U S'",
      leadingCancel: [], applyLeading: false,
      trailingCancel: ['F', "B'"], applyTrailing: true,
    });
    const head = applySeams({
      displayAlg: "S U' R",
      leadingCancel: ['F', "B'"], applyLeading: true,
      trailingCancel: [], applyTrailing: false,
    });
    expect(tail).toEqual(['R', 'U', "z'"]);
    expect(head).toEqual(['z', "U'", 'R']);

    const combined = combineSeamResidue(tail, head);
    expect(combined!.tail).toEqual(['R', 'U']);
    expect(combined!.head).toEqual(["U'", 'R']);
  });

  it('still does the legacy same-face partial merge', () => {
    // Leading `U2` under a cancelled `U` reads `U'`.
    expect(applySeams({
      displayAlg: "U2 R U' R'",
      leadingCancel: ['U'], applyLeading: true,
      trailingCancel: [], applyTrailing: false,
    })).toEqual(["U'", 'R', "U'", "R'"]);
  });
});

describe('cross-seam residue', () => {
  it('breaks per-row replay, which is why the player keeps the split form', () => {
    // The combination is a CARD rendering of the seam as a whole: it moves a token across the
    // row boundary, so NEITHER row reproduces its own raw transition afterwards.
    // `buildNative` accepts a row's native tokens only when they do — with the combined form
    // both rows silently replay as raw outer moves and every slice shows as its wire
    // components (`M` as `L' R`, `S` as `F' B`).
    const tailTruth = stateOf(["U'", "L'", 'U', 'M', "R'"]);
    const headTruth = stateOf(['R', "l'", 'U', "R'", 'E', 'R', "U'"]);

    const tail = ["U'", "L'", 'U', "r'"];
    const head = ['x', 'U', "R'", 'E', 'R', "U'"];
    expect(renderStatesEqual(stateOf(tail), tailTruth),
      'the split form must replay the row exactly').toBe(true);
    expect(renderStatesEqual(stateOf(head), headTruth)).toBe(true);

    const combined = combineSeamResidue(tail, head)!;
    expect(renderStatesEqual(stateOf(combined.tail), tailTruth),
      'combining moves the frame change onto the neighbour').toBe(false);
    expect(renderStatesEqual(stateOf(combined.head), headTruth)).toBe(false);
    // Together they still cover the seam — only the boundary moved.
    expect(sameState([...combined.tail, ...combined.head], [...tail, ...head])).toBe(true);
  });

  it('never merges two plain content tokens', () => {
    // Two real hand moves meeting at a seam must stay separate; merging them would cancel
    // more than the analyzer found.
    expect(combineSeamResidue(['R', "U'"], ['U', "R'"])).toBeNull();
  });

  it('lands a combined content token on the content side', () => {
    const combined = combineSeamResidue(['R', 'U', "z'"], ['f', "U'"])!;
    expect(combined.tail).toEqual(['R', 'U']);
    expect(combined.head).toEqual(['B', "U'"]);
  });

  it('reaches across a taken-back mistake at the end of the first row', () => {
    const combined = combineSeamResidue(['R', 'U', "z'", 'F', "F'"], ['z', 'R'], 2)!;
    expect(combined.tail).toEqual(['R', 'U', 'F', "F'"]);
    expect(combined.head).toEqual(['R']);
  });

  it('refuses to cross real content moves', () => {
    // Skipping over content would claim the rotation happened somewhere the hands never were.
    expect(combineSeamResidue(['R', 'U', "z'"], ['U', 'z', 'R'], 0, 1)).toBeNull();
    expect(combineSeamResidue(['R', "z'", 'U'], ['z', 'R'], 1, 0)).toBeNull();
  });

  it('keeps the physical move count when it does combine', () => {
    const tail = ['R', 'U', "z'", 'F', "F'"];
    const head = ['z', 'R'];
    const combined = combineSeamResidue(tail, head, 2)!;
    expect(sameState([...combined.tail, ...combined.head], [...tail, ...head])).toBe(true);
    expect(combined.tail.some(isRotation) || combined.head.some(isRotation)).toBe(false);
  });
});
