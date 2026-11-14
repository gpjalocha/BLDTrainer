/**
 * Port of the analyzer half of `BLDTrainerTests/SolveAnalyzerTests.swift`.
 *
 * The valuable cases here are real captured solves, kept verbatim from the Swift suite: they
 * pin the "must not swallow a splittable composite" policy that the last-resort types (LTCT,
 * outside-buffer cycles) and the deferred parity registration exist for. Getting any of those
 * wrong mislabels a real solve rather than crashing, so nothing but a captured stream catches
 * it.
 *
 * Every fixture below was cross-checked by RUNNING `SolveAnalyzer.swift` itself over the same
 * captures: the two implementations agree byte for byte on alg types, letters, stickers,
 * buffers, cancel labels and rawIndices.
 */

import { describe, expect, it } from 'vitest';
import { CubeState } from '../src/cube/CubeState';
import { concatenateMoves, movesToString, solve } from '../src/solve/cubeSolver';
import {
  expectedStates, generateAllPairs, generateLTCTCases, marathonPool, permuteCycleCorners,
  permuteCycleEdges,
} from '../src/bld/pairGenerator';
import { BufferOrder } from '../src/bld/stickerMap';
import { analyze, type AlgType, type AnalyzedAlg } from '../src/reconstruction/solveAnalyzer';

const buffers = new BufferOrder();

function parseMoves(s: string): string[] {
  return s.split(' ').filter(Boolean);
}

function syntheticTimes(moves: readonly string[]): number[] {
  return moves.map((_, i) => i);
}

function solveMoves(state: CubeState): string[] {
  return movesToString(solve(state)).split(' ').filter(Boolean);
}

function run(s: string): AnalyzedAlg[] {
  const m = parseMoves(s);
  return analyze(m, syntheticTimes(m), { buffers });
}

function kinds(result: readonly AnalyzedAlg[]): string[] {
  return result.map((a) => a.type.kind);
}

describe('clean alg boundaries produce no spurious cancel', () => {
  /**
   * Deliberately NOT the Swift suite's random draw.
   *
   * That version is documented as ~10% flaky, and the flakiness is real rather than a bug: two
   * randomly drawn pairs can CHAIN (draw "TA" then "AK" and the two comms compose to a single
   * clean 3-cycle through the buffer), which the analyzer then correctly registers as one alg.
   * A test that fails one run in ten is worth less than the property it is guarding.
   *
   * Picking pairs with pairwise-disjoint targets removes the ambiguity by construction: two
   * 3-cycles through one buffer with no shared target compose to a 5-cycle, which is no known
   * alg diff, so the analyzer MUST split them. Same property, no coin flip.
   */
  const cleanComms = (type: 'corner' | 'edge', buffer: string, count: number) => {
    const used = new Set<string>();
    const picked: string[] = [];
    for (const pair of marathonPool(type, buffer, buffers)) {
      if ([...pair].some((c) => used.has(c))) continue;
      for (const c of pair) used.add(c);
      picked.push(pair);
      if (picked.length === count) break;
    }
    if (picked.length < count) return null;
    const states = expectedStates(type, buffer, picked, buffers);
    if (states.length !== count) return null;
    const algs = states.map(solveMoves);
    if (algs.some((a) => !a.length)) return null;
    return algs.flat();
  };

  it('splits two corner comms with no cancellation', () => {
    const combined = cleanComms('corner', 'UFR', 2);
    if (!combined) return;
    const result = analyze(combined, syntheticTimes(combined), { buffers });
    expect(result.length, `got ${kinds(result).join(', ')}`).toBe(2);
    expect(result[0]!.canceledMoves).toBeNull();
    expect(result[1]!.canceledMoves).toBeNull();
  });

  it('splits two edge comms with no cancellation', () => {
    const combined = cleanComms('edge', 'UF', 2);
    if (!combined) return;
    const result = analyze(combined, syntheticTimes(combined), { buffers });
    expect(result.length, `got ${kinds(result).join(', ')}`).toBe(2);
    expect(result[0]!.canceledMoves).toBeNull();
    expect(result[1]!.canceledMoves).toBeNull();
  });

  it('splits three corner comms with no cancellation', () => {
    const combined = cleanComms('corner', 'UFR', 3);
    if (!combined) return;
    const result = analyze(combined, syntheticTimes(combined), { buffers });
    expect(result.length, `got ${kinds(result).join(', ')}`).toBe(3);
    for (const alg of result) expect(alg.canceledMoves).toBeNull();
  });
});

describe('mistake detection', () => {
  it('registers an unparseable stream rather than returning nothing', () => {
    expect(run("R U R' F B L").length).toBeGreaterThan(0);
  });
});

describe('parity labelling', () => {
  it('names the buffer by its home sticker and the target by the shot sticker', () => {
    // Real capture. The buffer's own sticker DEFINES the swap, so it is always the home one;
    // printing whatever orientation the state left it in named a sticker nobody memorises.
    const result = run("D' U2 R' F R2 U' R' U' R U R' F' R U R' U D");
    expect(result.length).toBe(1);
    expect(result[0]!.canceledMoves).toBeNull();
    const t = result[0]!.type as Extract<AlgType, { kind: 'parity' }>;
    expect(t.kind).toBe('parity');
    expect(t.edgeStickers).toBe('UF-UR'); // buffer UF first, then target UR
    // NB the Swift suite still asserts "RFU-BDR" here, which is the PRE-FIX behaviour its own
    // source comment describes as the bug ("a UFR-FDL parity read as RFU-FDL"). Running the
    // real `SolveAnalyzer.swift` on this capture prints "UFR-BDR" — that Swift test is stale.
    expect(t.cornerStickers).toBe('UFR-BDR'); // buffer UFR (home sticker), target BDR
  });
});

describe('parity must not swallow a splittable composite', () => {
  it('splits an edge comm followed by a parity alg', () => {
    // The net state is itself a parity signature (UB-UR + UFR-UBR), so before parity was
    // deferred to the split searches this registered instantly as ONE parity.
    const result = run(
      "R' R' U' R R F' B U' U' B' F U R R R U R' F' R U R' U' R' F R R U' R' U'");
    expect(kinds(result)).toEqual(['edgeCycle', 'parity']);
  });

  it('keeps a single parity alg whole rather than false-splitting it', () => {
    // The UF-UR UFR-UBL parity alg decomposes (falsely) as a corner comm + parity with two
    // cancelled moves at the seam — the >=2-cancel corner-comm guard must keep it whole.
    const result = run("R' D' R U U R' D F R R U' R' U' R U R' F' R U R' U");
    expect(kinds(result)).toEqual(['parity']);
  });
});

describe('consecutive edge comms composing to two flips', () => {
  it('merges them into one edge twist', () => {
    // Real capture: UB-floating ZG + OZ comms whose composition is FL and DB flipped in place
    // — the standard two-comms-through-the-buffer way of solving two flipped edges, one alg.
    const result = run("B D U' L' L' U D' B B L' L' B' R L' D L' L' D' L R'");
    expect(kinds(result)).toEqual(['edgeTwist']);
    expect((result[0]!.type as Extract<AlgType, { kind: 'edgeTwist' }>).stickers).toBe('DB-FL');
  });
});

describe('secondary-buffer cycle labelling', () => {
  // A cycle that does NOT contain the main buffer but runs from a secondary one must still be
  // lettered with that buffer's scheme, not returned as a no-buffer cycle. The analyzer reports
  // the two targets in its own traversal order, the reverse of the generator's letter order —
  // a pre-existing direction convention, identical for the main buffer.

  it('letters a corner cycle from the secondary buffer UBR', () => {
    const state = permuteCycleCorners('UBR', 'AE', buffers); // UBR -> A(UBL) -> E(DFR)
    const moves = solveMoves(state);
    if (!moves.length) return;
    const result = analyze(moves, syntheticTimes(moves), { buffers });
    expect(result.length).toBe(1);
    const t = result[0]!.type as Extract<AlgType, { kind: 'cornerCycle' }>;
    expect(t.kind).toBe('cornerCycle');
    expect(t.letters).toBe('EA');
    expect(t.stickers).toBe('DFR-UBL');
    expect(t.buffer).toBe('UBR');
  });

  it('letters an edge cycle from the secondary buffer UB', () => {
    const state = permuteCycleEdges('UB', 'CE', buffers); // UB -> C(UR) -> E(DF)
    const moves = solveMoves(state);
    if (!moves.length) return;
    const result = analyze(moves, syntheticTimes(moves), { buffers });
    expect(result.length).toBe(1);
    const t = result[0]!.type as Extract<AlgType, { kind: 'edgeCycle' }>;
    expect(t.kind).toBe('edgeCycle');
    expect(t.letters).toBe('EC');
    expect(t.stickers).toBe('DF-UR');
    expect(t.buffer).toBe('UB');
  });

  it('uses closed-cycle notation outside every declared buffer', () => {
    // A 3-cycle among DR(4), DL(6), BL(10) — none of them declared edge buffers.
    const state = new CubeState();
    state.ep[4] = 10;
    state.ep[6] = 4;
    state.ep[10] = 6;
    const moves = solveMoves(state);
    if (!moves.length) return;
    const result = analyze(moves, syntheticTimes(moves), { buffers });
    expect(result.length).toBe(1);
    const t = result[0]!.type as Extract<AlgType, { kind: 'edgeCycleNoBuffer' }>;
    expect(t.kind).toBe('edgeCycleNoBuffer');
    expect(t.letters).toBe('PHFP'); // closed cycle BL -> DR -> DL -> BL
    expect(t.stickers).toBe('BL-DR-DL');
  });
});

describe('timing across a cancelled seam', () => {
  it('does not collapse the pause to zero', () => {
    // Merge two comms so the seam cancels, forcing a depth-1/2 cancel split. The second alg's
    // startTime must then be strictly after the first alg's endTime — the appended cancel
    // moves take the previous alg's last real timestamp, the prepended inverses the next
    // alg's first.
    const pairs = generateAllPairs('corner', 'UFR', 30, buffers);
    for (let i = 0; i + 1 < pairs.length; i += 2) {
      const states = expectedStates('corner', 'UFR', [pairs[i]!, pairs[i + 1]!], buffers);
      if (states.length !== 2) continue;
      const merged = concatenateMoves(solve(states[0]!), solve(states[1]!));
      const moves = movesToString(merged).split(' ').filter(Boolean);
      if (moves.length <= 10) continue;
      const result = analyze(moves, syntheticTimes(moves), { buffers });
      const ci = result.findIndex((a) => a.canceledMoves !== null);
      if (ci < 0 || ci + 1 >= result.length) continue;
      expect(result[ci + 1]!.startTime,
        'pause across a cancelled seam collapsed to 0').toBeGreaterThan(result[ci]!.endTime);
      return;
    }
    // No cancelled-seam split in the sample — nothing to assert, as in the Swift skip.
  });
});

describe('LTCT must not swallow a splittable composite', () => {
  it('splits a parity followed by a corner 3-twist', () => {
    const result = run(
      "R D' U R' F' R U R' U' R' F R R U' R' U' R D R' R R U R' U R' D' R L F' F' L' U U R R D R");
    expect(kinds(result)).toEqual(['parity', 'corner3Twist']);
  });

  it('splits a corner 3-cycle followed by a parity', () => {
    const result = run("R' R' D' R U' R' D R U R U R' U R U' B L' B L B' B' R B' R' B");
    expect(kinds(result)).toEqual(['cornerCycle', 'parity']);
  });

  it('splits a comm cancelling into a parity', () => {
    // Real capture: the net state is LTCT-signature, but it is a corner comm cancelling into
    // a parity. The validated cancel search must find it.
    const result = run("R U' L U R' U' L' U' B' R' U R U' R' R' F R F' R U' B");
    expect(kinds(result)).toEqual(['cornerCycle', 'parity']);
    expect(result[0]!.canceledMoves, 'seam cancel must be reported').not.toBeNull();
  });

  it('splits a long LTCT-signature capture with a cancelled seam', () => {
    const result = run(
      "D R U' R' U U R' D R U U R' D' R R U R' U U R' F R R U' R' U' R U R' F' R U R' U D'");
    expect(kinds(result)).toEqual(['cornerCycle', 'parity']);
  });

  it('keeps a genuine single LTCT whole', () => {
    const cases = generateLTCTCases(new Set(['UU', 'UD', 'DU', 'DD']));
    const ltct = cases[0];
    if (!ltct) return;
    const moves = solveMoves(ltct.state);
    if (!moves.length) return;
    const result = analyze(moves, syntheticTimes(moves), { buffers });
    expect(kinds(result), 'a genuine single LTCT must not split').toEqual(['ltct']);
  });
});

describe('outside-buffer cycles must not swallow a splittable composite', () => {
  it('splits two UFR comms whose buffer motion cancels out', () => {
    // Real capture: the net state is a corner 3-cycle outside all declared buffers, but it is
    // actually two UFR comms with a cancelled move at the seam.
    const result = run("D R' D R U' R' D' R D' F F R B R' F F R B' R' U");
    expect(kinds(result)).toEqual(['cornerCycle', 'cornerCycle']);
    expect(result[0]!.canceledMoves, 'seam cancel must be reported').not.toBeNull();
  });
});

describe('rawIndices threading', () => {
  /**
   * Every row's `rawIndices` must stay parallel to its `moves`; a non-null entry must carry
   * the raw stream's token at that index (null = a synthetic seam move); and across all rows
   * the non-null entries must reproduce 0..n-1 exactly once, in order.
   *
   * This is the invariant the analysis view relies on to map the DNF localizer's raw-stream
   * indices onto rendered rows.
   */
  const assertPartition = (s: string) => {
    const m = parseMoves(s);
    const result = analyze(m, syntheticTimes(m), { buffers });
    for (const [r, alg] of result.entries()) {
      expect(alg.rawIndices.length, `row ${r} (${alg.type.kind}) not parallel to moves`)
        .toBe(alg.moves.length);
      for (const [j, raw] of alg.rawIndices.entries()) {
        if (raw === null) continue;
        expect(alg.moves[j], `row ${r} move ${j}: rawIndex ${raw} points at a different token`)
          .toBe(m[raw]);
      }
    }
    const real = result.flatMap((a) => a.rawIndices).filter((r): r is number => r !== null);
    expect(real, 'non-null rawIndices must partition the raw stream in order')
      .toEqual(m.map((_, i) => i));
  };

  it('holds across a clean split', () => {
    assertPartition("R' R' U' R R F' B U' U' B' F U R R R U R' F' R U R' U' R' F R R U' R' U'");
  });

  it('holds across a cancelled seam', () => {
    // Both segments carry synthetic seam moves, which must be null while the real indices stay
    // a clean partition.
    assertPartition("R U' L U R' U' L' U' B' R' U R U' R' R' F R F' R U' B");
  });

  it('holds across a merged edge twist', () => {
    assertPartition("B D U' L' L' U D' B B L' L' B' R L' D L' L' D' L R'");
  });

  it('holds across a mistake block', () => {
    assertPartition("R U R' F B L");
  });
});
