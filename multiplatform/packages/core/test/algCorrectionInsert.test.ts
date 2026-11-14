/**
 * Port of the "re-inserting a corrected mistake into a matched alg" tests from
 * `BLDTrainerTests/SolveAnalyzerTests.swift`.
 *
 * Every fixture here is a real capture. The recurring failure they guard against: the key
 * canonicalisation OVER-reports which executed moves were taken back, and blaming all of them
 * put one move too many into the rendered line. That line is also what the 3D player replays,
 * and `buildNative` only accepts native tokens that reproduce the row's raw transition — so an
 * over-blamed row silently dropped back to raw outer moves and its slices played as their wire
 * components (`S` as `F' B`). Each test therefore checks the rendered line AND, where it
 * mattered in the field, that the row still replays natively.
 *
 * Tests needing the bundled alg database skip when it is absent, like the other db suites.
 */

import { existsSync, readFileSync } from 'node:fs';
import { join } from 'node:path';
import { beforeAll, describe, expect, it } from 'vitest';
import { AlgDatabase, type AlgTables } from '../src/algs/algDatabase';
import { UserAlgStore } from '../src/algs/userAlgStore';
import { memoryKV } from '../src/settings/kv';
import { canonicalRawMoveKey } from '../src/algs/rawMoveKey';
import { insertCorrections, type AlgPiece } from '../src/algs/algCorrectionInsert';
import { applySeams } from '../src/reconstruction/moveTokenAlgebra';
import {
  applyRenderSequence, parseToken, renderStatesEqual, solvedRenderState, tokenString,
} from '../src/reconstruction/cubeRenderModel';
import {
  buildNative, settledState, type NativeRow,
} from '../src/reconstruction/reconstructionSchedule';

const DB_PATH = join(__dirname, '../../../../BLDTrainer/Resources/blddb_algs.json');
const havePath = existsSync(DB_PATH);

let db: AlgDatabase;

beforeAll(() => {
  const store = new UserAlgStore(memoryKV());
  db = new AlgDatabase(store);
  if (havePath) db.setTables(JSON.parse(readFileSync(DB_PATH, 'utf8')) as AlgTables);
}, 60_000);

function parseMoves(s: string): string[] {
  return s.split(' ').filter(Boolean);
}

function render(pieces: readonly AlgPiece[]): string {
  return pieces.map((p) => (p.isCorrection ? `[${p.token}]` : p.token)).join(' ');
}

function inverseToken(token: string): string {
  const t = parseToken(token);
  if (!t) return token;
  return tokenString({ base: t.base, amount: 4 - t.amount });
}

/** Replays the row natively and asserts the slice survived and the cube solves. */
function assertReplaysNatively(executed: string[], nativeTokens: string[]): void {
  const scramble = applyRenderSequence(
    solvedRenderState(), executed.slice().reverse().map(inverseToken));
  const row: NativeRow = {
    rawMoves: executed,
    rawTimes: executed.map((_, i) => 1.0 + i * 0.1),
    rawIndices: executed.map((_, i) => i),
    algIndex: 0,
    nativeTokens,
  };
  const schedule = buildNative({ rows: [row], scramble, memoTime: 0.9 });
  expect(schedule).not.toBeNull();
  expect(schedule!.moves.some((m) => m.base === 'S'),
    "the player must keep the slice, not its F' B components").toBe(true);
  expect(renderStatesEqual(
    settledState(schedule!, schedule!.finishTime + 1), solvedRenderState())).toBe(true);
}

describe('no drift', () => {
  it('keeps the extras on the face they were executed', () => {
    const pieces = insertCorrections(
      ['R', 'U', "R'", "U'"], ['R', 'F', "F'", 'U', "R'", "U'"], new Set([1, 2]));
    expect(pieces).not.toBeNull();
    expect(render(pieces!)).toBe("R [F] [F'] U R' U'");
  });
});

describe.skipIf(!havePath)('against the bundled database', () => {
  it('relabels a re-inserted mistake through the alg’s own drift', () => {
    // Real capture: an edge comm executed with an extra `F F'` taken back mid-alg. The
    // preceding `E` drifts the frame, so the extras must render as `R R'`.
    const raw = parseMoves("U D' U F F' F' U D' L L U' D F' U' D U'");
    expect([...canonicalRawMoveKey(raw).correctionIndices].sort((a, b) => a - b)).toEqual([3, 4]);
    const match = db.match(raw, 'edge');
    expect(match).not.toBeNull();
    const pieces = insertCorrections(
      match!.displayAlg.split(' '), raw, match!.correctionIndices);
    expect(pieces).not.toBeNull();
    expect(render(pieces!)).toBe("U E [R] [R'] R' E R2 E' R' U' E'");
  });

  it('keeps native notation for a corrected row at a cancelled seam', () => {
    // The seam algebra is applied to the db alg FIRST (`M'` + cancelled `R'` -> `r`), then the
    // corrections are re-inserted into the merged tokens. Before that composition, any
    // corrected row at a cancelled seam rendered raw, showing `M` as `L' R`.
    const executed = parseMoves("L' R F R' F F' B F' U U B' F R' F' L");
    const fullMoves = [...executed, "R'"];
    const canonical = canonicalRawMoveKey(fullMoves);
    expect([...canonical.correctionIndices].sort((a, b) => a - b)).toEqual([4, 5]);

    const seamTokens = applySeams({
      displayAlg: "M D R' E R2 E' R' D' M'",
      leadingCancel: [], applyLeading: false,
      trailingCancel: ["R'"], applyTrailing: true,
    });
    expect(seamTokens.join(' ')).toBe("M D R' E R2 E' R' D' r");

    const pieces = insertCorrections(seamTokens, executed, canonical.correctionIndices);
    expect(pieces).not.toBeNull();
    expect(render(pieces!)).toBe("M D R' [D] [D'] E R2 E' R' D' r");
  });

  it('blames only the true extras next to an identical alg move', () => {
    // Canonical's adjacent-inverse scan flags overlapping pairs, so it reports all three of
    // `R' | R R'`. Blaming all three re-inserted one move too many and dropped the row to raw.
    const executed = parseMoves("R' R R' U F' B U U F B' R R U' R");
    const canonical = canonicalRawMoveKey(executed);
    expect([...canonical.correctionIndices].sort((a, b) => a - b),
      'canonical over-reports here').toEqual([0, 1, 2]);

    const match = db.match(executed, 'edge');
    expect(match).not.toBeNull();
    expect(match!.displayAlg).toBe("R' U S R2 S' R2 U' R");

    const pieces = insertCorrections(
      match!.displayAlg.split(' '), executed, match!.correctionIndices);
    expect(pieces).not.toBeNull();
    expect(render(pieces!)).toBe("R' [R] [R'] U S R2 S' R2 U' R");
    assertReplaysNatively(executed, pieces!.map((p) => p.token));
  });

  it('blames only the true extras around a wobble inside a half turn', () => {
    // Field capture: the `R2` turned as two `R'` with a wobble inside it, so the stream ends
    // `… R' R' R R'`. Only TWO of those four are extra; canonical flags three. Note the stream
    // is not a literal expansion of the alg either — the slice arrives as `B F'`, the alg
    // writes `F' B`.
    const executed = parseMoves("R' U B F' U U B' F R' R' R R' U' R");
    const canonical = canonicalRawMoveKey(executed);
    expect([...canonical.correctionIndices].sort((a, b) => a - b),
      'canonical flags one too many').toEqual([9, 10, 11]);

    const match = db.match(executed, 'edge');
    expect(match).not.toBeNull();
    expect(match!.displayAlg).toBe("R' U S R2 S' R2 U' R");

    const pieces = insertCorrections(
      match!.displayAlg.split(' '), executed, match!.correctionIndices);
    expect(pieces).not.toBeNull();
    expect(pieces!.filter((p) => p.isCorrection).length).toBe(2);
    expect(render(pieces!)).toBe("R' U S R2 S' R2 [R] [R'] U' R");
    assertReplaysNatively(executed, pieces!.map((p) => p.token));
  });
});
