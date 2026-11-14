/**
 * Port of `BLDTrainerTests/ReconstructionScheduleTests.swift` — Layer 1 (raw executed stream),
 * Layer 2 (native notation with per-row fallback), chord fusion of parallel moves, half-turn
 * direction, and the minimum-gap spacing.
 *
 * The invariant every test re-checks: whatever notation a row renders in, the schedule must
 * still replay scramble -> solved.
 */

import { describe, expect, it } from 'vitest';
import {
  applyRenderSequence, applyRenderToken, parseToken, renderStatesEqual, solvedRenderState,
  tokenString, type RenderState,
} from '../src/reconstruction/cubeRenderModel';
import {
  MAX_DURATION, MIN_DURATION, ROTATION_DURATION, build, buildNative, dropCancellingRotations,
  moveDuration, settledState, stateAt, type NativeRow, type ReconstructionSchedule,
  type ScheduledMove,
} from '../src/reconstruction/reconstructionSchedule';
import type { AnalyzedAlg } from '../src/reconstruction/solveAnalyzer';

const MOVES = ['R', 'U', "R'", "U'", 'F2', "D'", 'L2', 'B', 'R', 'U2'];
// Increasing times with a deliberate long pause before "B" (index 7).
const TIMES = [1.0, 1.12, 1.25, 1.34, 1.5, 1.61, 1.8, 2.6, 2.71, 2.8];

function inverse(token: string): string {
  const t = parseToken(token);
  if (!t) return token;
  return tokenString({ base: t.base, amount: 4 - t.amount });
}

function scrambleFor(moves: readonly string[]): RenderState {
  return applyRenderSequence(solvedRenderState(), moves.slice().reverse().map(inverse));
}

function makeSchedule(analysis: AnalyzedAlg[] = []): ReconstructionSchedule {
  return build({
    rawMoves: MOVES, rawTimes: TIMES, analysis, scramble: scrambleFor(MOVES),
  });
}

function chordSchedule(mv: string[], tm: number[]): ReconstructionSchedule {
  return build({ rawMoves: mv, rawTimes: tm, scramble: scrambleFor(mv) });
}

function isSolvedAt(s: ReconstructionSchedule, t: number): boolean {
  return renderStatesEqual(settledState(s, t), solvedRenderState());
}

function alg(moves: string[], rawIndices: number[], start: number, end: number): AnalyzedAlg {
  return {
    type: { kind: 'mistake' }, moves, startTime: start, endTime: end,
    canceledMoves: null, rawIndices,
  };
}

describe('layer 1: the raw stream', () => {
  it('is monotonic and keeps every move', () => {
    const s = makeSchedule();
    const t = s.moves.map((m) => m.time);
    expect(t).toEqual(t.slice().sort((a, b) => a - b));
    expect(s.moves.length).toBe(MOVES.length);
  });

  it('replays to solved', () => {
    const s = makeSchedule();
    expect(isSolvedAt(s, s.finishTime + 1)).toBe(true);
    const seek = stateAt(s, s.finishTime + 1);
    expect(renderStatesEqual(seek.state, solvedRenderState())).toBe(true);
    expect(seek.turning).toEqual([]);
  });

  it('shows the pure scramble before the first move', () => {
    const s = makeSchedule();
    const before = stateAt(s, s.moves[0]!.animStart - 0.001);
    expect(renderStatesEqual(before.state, s.scramble)).toBe(true);
    expect(before.turning).toEqual([]);
    // Inside the window the first move is animating.
    expect(stateAt(s, s.moves[0]!.time - 0.001).turning.length).toBe(1);
    // At its completion time it is fully applied.
    expect(renderStatesEqual(
      settledState(s, s.moves[0]!.time), applyRenderToken(s.scramble, MOVES[0]!))).toBe(true);
  });

  it('has exactly one in-flight turn mid-move', () => {
    const s = makeSchedule();
    const m = s.moves[3]!;
    const t = m.animStart + moveDuration(m) / 2;
    const seek = stateAt(s, t);
    expect(seek.turning.length, 'exactly one move should be animating').toBe(1);
    const expected = applyRenderSequence(s.scramble, MOVES.slice(0, 3));
    expect(renderStatesEqual(seek.state, expected)).toBe(true);
    expect(renderStatesEqual(settledState(s, t), expected)).toBe(true);
  });

  it('does not animate across a pause', () => {
    // The long gap before "B" must be capped, not turned into a 0.8 s spin.
    const s = makeSchedule();
    expect(moveDuration(s.moves[7]!)).toBeCloseTo(MAX_DURATION, 9);
    expect(moveDuration(s.moves[2]!)).toBeLessThanOrEqual(MAX_DURATION);
  });

  it('tags each move with its owning alg', () => {
    const s = makeSchedule([
      alg(MOVES.slice(0, 5), [0, 1, 2, 3, 4], 1.0, 1.61),
      alg(MOVES.slice(5, 10), [5, 6, 7, 8, 9], 1.61, 2.8),
    ]);
    expect(s.moves[0]!.algIndex).toBe(0);
    expect(s.moves[4]!.algIndex).toBe(0);
    expect(s.moves[5]!.algIndex).toBe(1);
    expect(s.moves[9]!.algIndex).toBe(1);
  });

  it('covers each raw index exactly once', () => {
    const s = makeSchedule();
    s.moves.forEach((m, i) => expect(m.rawIndices).toEqual([i]));
  });
});

describe('chords (parallel moves)', () => {
  it('animates genuinely parallel moves together', () => {
    // U and D' turned in one motion: disjoint layers, ~10 ms apart -> one chord.
    const s = chordSchedule(['U', "D'"], [1.0, 1.01]);
    expect(s.moves[0]!.chordId, 'parallel moves share a chord').toBe(s.moves[1]!.chordId);
    expect(s.moves[0]!.time, 'chord members complete together').toBe(s.moves[1]!.time);
    expect(s.moves[0]!.animStart).toBe(s.moves[1]!.animStart);
    // Mid-window BOTH animate simultaneously — the bug was the second one snapping.
    const t = s.moves[0]!.animStart + moveDuration(s.moves[0]!) / 2;
    expect(stateAt(s, t).turning.length, 'both parallel moves animate at once').toBe(2);
    expect(isSolvedAt(s, 2)).toBe(true);
  });

  it('does not chord moves sharing cubies', () => {
    // R then U ~10 ms apart share the UFR corner -> genuinely sequential.
    const s = chordSchedule(['R', 'U'], [1.0, 1.01]);
    expect(s.moves[0]!.chordId).not.toBe(s.moves[1]!.chordId);
    const t = s.moves[0]!.animStart + moveDuration(s.moves[0]!) / 2;
    expect(stateAt(s, t).turning.length, 'only one of R/U animates at a time').toBe(1);
  });

  it('does not chord disjoint but clearly ordered moves', () => {
    const s = chordSchedule(['R', 'L'], [1.0, 1.2]);
    expect(s.moves[0]!.chordId).not.toBe(s.moves[1]!.chordId);
  });
});

describe('layer 2: native notation', () => {
  const row = (r: Partial<NativeRow> & Pick<NativeRow, 'rawMoves' | 'rawTimes'>): NativeRow => ({
    rawIndices: r.rawMoves.map((_, i) => i),
    algIndex: 0,
    nativeTokens: null,
    ...r,
  });

  it('renders slice tokens when they reproduce the raw transition', () => {
    const seq = ['M', 'U', "M'", "U'"];
    const s = buildNative({
      rows: [row({ rawMoves: seq, rawTimes: [1.0, 1.1, 1.2, 1.3], nativeTokens: seq })],
      scramble: scrambleFor(seq),
      memoTime: 0.9,
    })!;
    expect(s.moves.map((m) => m.base)).toEqual(['M', 'U', 'M', 'U']);
    expect(isSolvedAt(s, s.finishTime + 1)).toBe(true);
  });

  it('falls back to raw when the native tokens mismatch', () => {
    // M is not R — it moves centers — so the native tokens must be ignored.
    const s = buildNative({
      rows: [row({ rawMoves: ['R'], rawTimes: [1.0], rawIndices: [7], nativeTokens: ['M'] })],
      scramble: applyRenderToken(solvedRenderState(), inverse('R')),
      memoTime: 0.9,
    })!;
    expect(s.moves.map((m) => m.base), 'mismatched native falls back to raw').toEqual(['R']);
    expect(s.moves[0]!.rawIndices, 'fallback keeps the blame index').toEqual([7]);
    expect(isSolvedAt(s, 2)).toBe(true);
  });

  /** The `x R x'` fixture (== R as a state, so native is accepted). */
  const regripSchedule = (): ReconstructionSchedule => buildNative({
    rows: [row({ rawMoves: ['R'], rawTimes: [1.0], nativeTokens: ['x', 'R', "x'"] })],
    scramble: applyRenderToken(solvedRenderState(), inverse('R')),
    memoTime: 0.9,
  })!;

  it('gives each rotation keyframe its own constant window', () => {
    // The tight pause around R cannot fit one, so R is pushed past the first regrip's window
    // (and stays visible) instead of the regrip snapping instantaneously.
    const s = regripSchedule();
    expect(s.moves.map((m) => m.base)).toEqual(['x', 'R', 'x']);
    expect(s.moves.map((m) => m.isRotation)).toEqual([true, false, true]);
    expect(moveDuration(s.moves[0]!)).toBeCloseTo(ROTATION_DURATION, 9);
    expect(moveDuration(s.moves[2]!)).toBeCloseTo(ROTATION_DURATION, 9);
    expect(s.moves[1]!.animStart, "R's window opens only after the regrip completes")
      .toBeGreaterThanOrEqual(s.moves[0]!.time - 1e-9);
    expect(moveDuration(s.moves[1]!)).toBeGreaterThanOrEqual(MIN_DURATION - 1e-9);
    // The trailing rotation extends the timeline: playback must reach its end.
    expect(s.finishTime).toBeGreaterThanOrEqual(s.moves[2]!.time - 1e-9);
    expect(isSolvedAt(s, s.finishTime + 1)).toBe(true);
  });

  it('animates a regrip over the whole cube, sine-eased', () => {
    const s = regripSchedule();
    const m = s.moves[0]!;
    const seek = stateAt(s, m.animStart + moveDuration(m) / 4);
    expect(seek.turning.length).toBe(1);
    expect(seek.turning[0]!.layer.size, 'a regrip turns every cubie').toBe(26);
    const eased = (1 - Math.cos(Math.PI * 0.25)) / 2;
    expect(seek.turning[0]!.angle).toBeCloseTo((-Math.PI / 2) * eased, 9);
    // And it still converges onto the exact discrete state at the window's end.
    expect(renderStatesEqual(
      settledState(s, m.time), applyRenderToken(s.scramble, 'x'))).toBe(true);
  });

  it('anchors a regrip to the next move across a long pause', () => {
    // R … long pause … x U x' (== F). With pause to spare the regrip anchors to END exactly
    // when U's window opens, and U keeps its real time — the rotation borrows from the pause,
    // never from the moves.
    const s = buildNative({
      rows: [row({
        rawMoves: ['R', 'F'], rawTimes: [1.0, 3.0], nativeTokens: ['R', 'x', 'U', "x'"],
      })],
      scramble: applyRenderSequence(solvedRenderState(), ["F'", "R'"]),
      memoTime: 0.9,
    })!;
    expect(s.moves.map((m) => m.isRotation)).toEqual([false, true, false, true]);
    expect(s.moves[0]!.time).toBeCloseTo(1.0, 9);
    expect(moveDuration(s.moves[1]!)).toBeCloseTo(ROTATION_DURATION, 9);
    expect(s.moves[1]!.time, 'regrip completes exactly as the next window opens')
      .toBeCloseTo(s.moves[2]!.animStart, 9);
    expect(s.moves[2]!.time, 'the real move keeps its real timestamp').toBeCloseTo(3.0, 9);
    expect(isSolvedAt(s, s.finishTime + 1)).toBe(true);
  });

  it('keeps a plain move on its own timestamp before a collapsed token', () => {
    // Regression: the old proportional mapping shifted it forward onto the next raw time.
    const s = buildNative({
      rows: [row({
        rawMoves: ['U', 'R', 'R'], rawTimes: [1.0, 1.1, 1.2], nativeTokens: ['U', 'R2'],
      })],
      scramble: applyRenderSequence(solvedRenderState(), ['R2', "U'"]),
      memoTime: 0.9,
    })!;
    expect(s.moves.map((m) => m.base)).toEqual(['U', 'R']);
    expect(s.moves[0]!.time, 'plain U keeps its own raw time').toBeCloseTo(1.0, 9);
    expect(s.moves[1]!.time, 'R2 lands on the later raw time').toBeCloseTo(1.2, 9);
    expect(isSolvedAt(s, 2)).toBe(true);
  });

  it('spans a wide over one raw move, not two', () => {
    // A wide is "outer face + whole-cube rotation" with the rotation dropped, so it maps to
    // ONE raw move. `l x == R`, so native [l, x, D2] reproduces raw [R, D, D].
    const s = buildNative({
      rows: [row({
        rawMoves: ['R', 'D', 'D'], rawTimes: [1.0, 1.1, 1.2], nativeTokens: ['l', 'x', 'D2'],
      })],
      scramble: applyRenderSequence(solvedRenderState(), ["D'", "D'", "R'"]),
      memoTime: 0.9,
    })!;
    expect(s.moves.map((m) => m.base)).toEqual(['l', 'x', 'D']);
    expect(s.moves.map((m) => m.isRotation)).toEqual([false, true, false]);
    expect(s.moves[0]!.time, "wide takes its single raw move's time").toBeCloseTo(1.0, 9);
    // The x regrip between l and D2 is a keyframe the 0.2 s pause cannot fit, so D2 is pushed
    // just past the rotation's window instead of keeping its raw 1.20.
    expect(s.moves[2]!.time).toBeCloseTo(s.moves[1]!.time + MIN_DURATION, 9);
    expect(s.moves[2]!.amount).toBe(2);
    expect(isSolvedAt(s, s.finishTime + 1)).toBe(true);
  });

  it('gives a collapsed token the later of its raw timestamps', () => {
    const s = buildNative({
      rows: [row({
        rawMoves: ['R', 'R'], rawTimes: [2.0, 2.02], rawIndices: [3, 4], nativeTokens: ['R2'],
      })],
      scramble: applyRenderToken(solvedRenderState(), 'R2'),
      memoTime: 1.9,
    })!;
    expect(s.moves.map((m) => m.base)).toEqual(['R']);
    expect(s.moves[0]!.amount).toBe(2);
    expect(s.moves[0]!.time, 'collapsed token takes the max raw time').toBeCloseTo(2.02, 9);
    expect(isSolvedAt(s, 3)).toBe(true);
  });
});

describe('cancelling regrip pairs', () => {
  it('drops the seam pair from a real capture', () => {
    // A cancelled seam whose two halves are wides/slices leaves each row a bookkeeping
    // rotation (`… x'` | `x …`). The card combines those away, but the player keeps each row's
    // own tokens, so the pair used to reach the schedule as two keyframes — half a second of
    // the cube spinning away and straight back, which the hands never did.
    const raw0 = ['R', 'U', "R'", "U'", 'L', "R'", 'F', 'R', "F'"];
    const raw1 = ["R'", 'R', "F'", 'R', 'F', "L'", 'L', "L'", 'R', "U'", "R'", 'U', "R'"];
    const times0 = [7.7, 7.75, 7.84, 7.93, 8.02, 8.02, 8.18, 8.23, 8.29];
    const times1 = [8.51, 8.96, 9.17, 9.29, 9.37, 9.49, 9.62, 9.74, 9.92, 9.93, 10.07, 10.11, 10.24];
    const rows: NativeRow[] = [
      {
        rawMoves: raw0, rawTimes: times0, rawIndices: raw0.map((_, i) => i), algIndex: 0,
        nativeTokens: ['R', 'U', "R'", "U'", "M'", 'U', 'R', "U'", "x'"],
      },
      {
        rawMoves: raw1, rawTimes: times1,
        rawIndices: raw1.map((_, i) => raw0.length + i), algIndex: 1,
        nativeTokens: ["R'", 'R', 'x', "U'", 'R', 'U', 'M', 'L', "L'", "U'", "R'", 'U', "R'"],
      },
    ];
    const s = buildNative({
      rows, scramble: scrambleFor([...raw0, ...raw1]), memoTime: 7.0,
    })!;
    expect(s.moves.some((m) => m.isRotation),
      `the seam's x'/x pair never happened: ${s.moves.map((m) => m.base).join('')}`).toBe(false);
    expect(s.moves.filter((m) => m.base === 'M').length,
      'both rows still replay natively, so the slices survive').toBe(2);
    expect(isSolvedAt(s, s.finishTime + 1)).toBe(true);
  });

  it('relabels the window a dropped pair swallows', () => {
    // Inside an `x'` … `x` pair a written `F` is physically the U layer, so dropping the
    // rotations without relabeling would animate the wrong layer — the pair's whole point is
    // that the cube never moved.
    const rot = (base: string, amount: number): ScheduledMove => ({
      base, amount, time: 2, animStart: 2, isRotation: true, algIndex: 0,
      rawIndices: [], chordId: 0, doubleReversed: false,
    });
    const move = (base: string, amount: number, t: number): ScheduledMove => ({
      base, amount, time: t, animStart: t - 0.05, isRotation: false, algIndex: 0,
      rawIndices: [], chordId: 0, doubleReversed: false,
    });
    const input = [
      move('R', 1, 1.0), rot('x', 3), move('F', 1, 2.0), move('F', 3, 2.1),
      rot('x', 1), move('U', 1, 3.0),
    ];
    const out = dropCancellingRotations(input);
    const toks = (ms: readonly ScheduledMove[]) =>
      ms.map((m) => m.base + (m.amount === 2 ? '2' : m.amount === 3 ? "'" : ''));
    expect(toks(out)).toEqual(['R', 'U', "U'", 'U']);
    expect(renderStatesEqual(
      applyRenderSequence(solvedRenderState(), toks(out)),
      applyRenderSequence(solvedRenderState(), toks(input))),
    'the rewrite must not change what the replay does').toBe(true);
    expect(out.map((m) => m.time), 'timing is untouched').toEqual([1.0, 2.0, 2.1, 3.0]);
  });

  it('keeps a rotation pair wrapping real moves', () => {
    // The moves it wraps are the frame the following tokens were written in, not a detour.
    const s = buildNative({
      rows: [{
        rawMoves: ['R'], rawTimes: [1.0], rawIndices: [0], algIndex: 0,
        nativeTokens: ['x', 'R', "x'"],
      }],
      scramble: applyRenderToken(solvedRenderState(), inverse('R')),
      memoTime: 0.9,
    })!;
    expect(s.moves.map((m) => m.isRotation)).toEqual([true, false, true]);
  });
});

describe('half-turn direction', () => {
  /** The fixture is sanity-checked first: a mismatch would silently fall back to raw. */
  const directionSchedule = (raw: string[], native: string[]): ReconstructionSchedule => {
    expect(renderStatesEqual(
      applyRenderSequence(solvedRenderState(), native),
      applyRenderSequence(solvedRenderState(), raw)),
    `test fixture: native ${native.join(' ')} != raw ${raw.join(' ')}`).toBe(true);
    return buildNative({
      rows: [{
        rawMoves: raw,
        rawTimes: raw.map((_, i) => 1.0 + i * 0.3),
        rawIndices: raw.map((_, i) => i),
        algIndex: 0,
        nativeTokens: native,
      }],
      scramble: solvedRenderState(),
      memoTime: 0.5,
    })!;
  };

  const half = (base: string, s: ReconstructionSchedule) =>
    s.moves.find((m) => m.base === base && m.amount === 2);

  it('reverses a half turn hidden under cross-axis drift', () => {
    // Field bug: an `R2` after an `E'` in the same row arrives on the wire as `B' B'` (the
    // slice drifted the hardware frame). Hands turned `R' R'`, so it must animate reversed —
    // the un-relabeled window read as a foreign axis, net 0, and kept the default sense.
    const s = directionSchedule(
      ["U'", 'D', "B'", "B'", 'U', "D'", 'R'], ["E'", 'R2', 'E', 'R']);
    expect(s.moves.some((m) => m.base === 'E'), 'native tokens were not used').toBe(true);
    expect(half('R', s)?.doubleReversed,
      "R2 executed as B' B' under E' drift must animate as R' R'").toBe(true);
  });

  it('follows the hands directly with no drift', () => {
    expect(half('R', directionSchedule(['R', 'R'], ['R2']))?.doubleReversed).toBe(false);
    expect(half('R', directionSchedule(["R'", "R'"], ['R2']))?.doubleReversed).toBe(true);
  });

  it('applies the inverted-sign rule to slice doubles', () => {
    // A slice's compensation net is opposite to its own sign: M M arrives as R L' R L' and is
    // the DEFAULT sense; M' M' is reversed. The trailing x2 balances the row so the native
    // tokens verify (a bare M2 differs from its compensation by a whole-cube x2).
    expect(half('M', directionSchedule(['R', "L'", 'R', "L'"], ['M2', 'x2']))?.doubleReversed)
      .toBe(false);
    expect(half('M', directionSchedule(["R'", 'L', "R'", 'L'], ['M2', 'x2']))?.doubleReversed)
      .toBe(true);
  });
});

describe('minimum-gap spacing', () => {
  it('spaces sequential moves that are too close', () => {
    // Without spacing the U would render over 0.01 s — a "light-speed" flash.
    const s = chordSchedule(['R', 'U'], [1.0, 1.01]);
    expect(s.moves[0]!.chordId).not.toBe(s.moves[1]!.chordId);
    expect(s.moves[1]!.time - s.moves[0]!.time,
      'second move is pushed at least minDuration past the first')
      .toBeGreaterThanOrEqual(MIN_DURATION - 1e-9);
    expect(isSolvedAt(s, 3), 'spacing never changes the outcome').toBe(true);
  });

  it('keeps chord members on one instant', () => {
    const s = chordSchedule(['U', "D'"], [1.0, 1.01]);
    expect(s.moves[0]!.chordId).toBe(s.moves[1]!.chordId);
    expect(s.moves[0]!.time).toBeCloseTo(s.moves[1]!.time, 9);
  });

  it('does not drift past a real pause', () => {
    const s = chordSchedule(['R', 'U', "R'"], [1.0, 1.01, 2.0]);
    expect(s.moves[2]!.time, 'the move after the pause keeps its real time').toBeCloseTo(2.0, 9);
    const times = s.moves.map((m) => m.time);
    expect(times, 'times stay non-decreasing').toEqual(times.slice().sort((a, b) => a - b));
  });
});
