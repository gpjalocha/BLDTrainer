/**
 * Port of `BLDTrainer/Models/ReconstructionSchedule.swift` — a recorded solve as a timed
 * stream of moves the 3D player replays 1:1.
 *
 * Two ways to build a schedule:
 *
 * LAYER 1 (`build`) — the raw executed OUTER-move stream. Truest 1:1 by state, but a slice the
 * user physically turned (an `M`) arrives as its two outer components (`L' R`), so it renders
 * as two outer layers rather than a middle slice. Kept as the always-correct fallback.
 *
 * LAYER 2 (`buildNative`) — renders each cleanly-matched alg with its NATIVE reconstruction
 * notation (slices, wides, rotations), exactly the tokens the solution card shows, so the cube
 * turns what the hands actually did. Correctness is guaranteed PER ROW: native tokens are used
 * only when applying them reproduces the same state as that row's raw outer moves. The schedule
 * therefore always replays scramble -> solved, whatever the notation.
 *
 * CHORDS (both layers): genuinely parallel moves — different layers turned at the same instant,
 * e.g. `U D'` in one motion, or a slice's two outer components — arrive within a few ms of each
 * other. `groupChords` fuses such a run into one shared animation window so they animate
 * together instead of the second snapping invisibly (the "parallel move flashes" bug).
 * Detection = adjacent, near-simultaneous, and turning DISJOINT layers.
 */

import {
  applyBase, applyRenderSequence, layerTurn, moveDef, parseToken, renderStatesEqual,
  solvedRenderState, turningLayer, type LayerTurn, type RenderState,
} from './cubeRenderModel';
import {
  combine, driftFaceMap, invertedFaceMap, relabel,
} from './moveTokenAlgebra';
import type { AnalyzedAlg } from './solveAnalyzer';

export interface ScheduledMove {
  /** Layer 1 emits only outer faces; Layer 2 also emits slices, wides and rotations. */
  readonly base: string;
  /** 1, 2 or 3 (3 = prime). */
  readonly amount: number;
  /** Seconds from timer start at which the move COMPLETES. A chord shares its max. */
  time: number;
  /** When the animation should START. A chord shares this too. */
  animStart: number;
  /**
   * True for whole-cube rotations (Layer 2) — a regrip keyframe: animates the whole cube over
   * `ROTATION_DURATION`, sine-eased, and never part of a chord. Always false in Layer 1.
   */
  readonly isRotation: boolean;
  /** The `AnalyzedAlg` this move belongs to, if analysis was supplied. */
  readonly algIndex: number | null;
  /**
   * Raw-stream indices this token covers — one for a Layer-1 or fallback move, empty for a
   * native token (a clean match, never blamed). Drives the DNF mistake highlight.
   */
  readonly rawIndices: number[];
  /** Moves sharing a chordId animate concurrently over one shared window. */
  chordId: number;
  /**
   * For a half turn, whether the user physically spun it opposite to the default animation
   * sense (a `D2` executed as `D' D'`). Purely visual — the discrete state is the same either
   * way. Always false for quarters.
   */
  doubleReversed: boolean;
}

export function moveDuration(m: ScheduledMove): number {
  return Math.max(m.time - m.animStart, 0);
}

// MARK: - Tuning

/**
 * A move animates over the gap since the previous move, capped to `MAX_DURATION` (a pause
 * stays a pause) and floored to `MIN_DURATION` (a fast burst still reads as motion).
 */
export const MAX_DURATION = 0.18;
export const MIN_DURATION = 0.04;
/**
 * Two adjacent moves are one simultaneous chord only when their completion times are within
 * this window and their layers are disjoint. Parallel moves land ~10-20 ms apart; even at 15
 * TPS sequential moves are ~66 ms apart, so 35 ms cleanly separates "together" from "fast but
 * ordered".
 */
export const CHORD_EPSILON = 0.035;
/**
 * A whole-cube rotation is a synthetic keyframe — it produces no wire events, so it has no real
 * timestamps. It animates over this constant window, scheduled BETWEEN the neighbouring moves'
 * windows, pushing later moves when the real pause is too short to fit it.
 */
export const ROTATION_DURATION = 0.25;

export interface ReconstructionSchedule {
  /** The scrambled state the replay starts from. */
  readonly scramble: RenderState;
  /** Moves in execution order, non-decreasing in `time`. */
  readonly moves: ScheduledMove[];
  /** Right edge of the timeline (timer stop), for the playback clock. */
  readonly finishTime: number;
}

export function scheduleStartTime(s: ReconstructionSchedule): number {
  return s.moves[0]?.time ?? 0;
}

/**
 * Both builders funnel through here AFTER spacing: the min-gap pushes and the inserted rotation
 * keyframes can extend the timeline past the recorded timer stop, so the right edge must cover
 * the last scheduled completion or playback would end mid-animation.
 */
function makeSchedule(
  scramble: RenderState, spaced: ScheduledMove[], finishTime: number | null,
): ReconstructionSchedule {
  const last = spaced.length ? Math.max(...spaced.map((m) => m.time)) : 0;
  return { scramble, moves: spaced, finishTime: Math.max(finishTime ?? 0, last) };
}

function isRotationBase(base: string): boolean {
  return base === 'x' || base === 'y' || base === 'z';
}

function tokenStringOf(m: ScheduledMove): string {
  return m.base + (m.amount === 2 ? '2' : m.amount === 3 ? "'" : '');
}

// MARK: - Layer 1: the raw outer stream

/**
 * Build from the raw executed stream. `analysis` (optional) tags each move with its owning alg.
 */
export function build(options: {
  rawMoves: readonly string[];
  rawTimes: readonly number[];
  analysis?: readonly AnalyzedAlg[];
  scramble: RenderState;
  finishTime?: number | null;
}): ReconstructionSchedule {
  const { rawMoves, rawTimes, analysis = [], scramble, finishTime = null } = options;
  const n = Math.min(rawMoves.length, rawTimes.length);
  const algOfRaw = new Map<number, number>();
  for (const [ai, alg] of analysis.entries()) {
    for (const raw of alg.rawIndices) if (raw !== null) algOfRaw.set(raw, ai);
  }

  const out: ScheduledMove[] = [];
  let prevTime = rawTimes[0] ?? 0;
  for (let i = 0; i < n; i++) {
    const token = parseToken(rawMoves[i]!);
    if (!token) continue;
    const t = rawTimes[i]!;
    const dur = Math.min(Math.max(t - prevTime, MIN_DURATION), MAX_DURATION);
    out.push({
      base: token.base,
      amount: token.amount,
      time: t,
      animStart: t - dur,
      isRotation: false,
      algIndex: algOfRaw.get(i) ?? null,
      rawIndices: [i],
      chordId: 0,
      doubleReversed: false,
    });
    prevTime = t;
  }
  return makeSchedule(scramble, enforceMinGap(groupChords(out)), finishTime);
}

/**
 * Convenience: build straight from an analyzed solve, reconstructing the raw move stream from
 * each alg's `rawIndices` (whose non-null entries partition the raw stream in order).
 */
export function buildFromAnalysis(options: {
  analysis: readonly AnalyzedAlg[];
  moveTimes: readonly number[];
  scrambleMoves: readonly string[];
  finishTime?: number | null;
}): ReconstructionSchedule {
  const { analysis, moveTimes, scrambleMoves, finishTime = null } = options;
  const pairs: { raw: number; move: string }[] = [];
  for (const alg of analysis) {
    alg.moves.forEach((m, i) => {
      const ri = alg.rawIndices[i];
      if (ri !== null && ri !== undefined) pairs.push({ raw: ri, move: m });
    });
  }
  pairs.sort((a, b) => a.raw - b.raw);
  const scramble = applyRenderSequence(solvedRenderState(), scrambleMoves);
  return build({
    rawMoves: pairs.map((p) => p.move),
    rawTimes: moveTimes,
    analysis,
    scramble,
    finishTime,
  });
}

// MARK: - Layer 2: native notation

/**
 * One reconstruction row: the raw outer moves the cube reported (always present — the source of
 * truth and the timing) plus, when the row matched a case cleanly, the native display tokens to
 * render instead.
 */
export interface NativeRow {
  /** Raw outer moves for this row, in execution order. */
  rawMoves: string[];
  /** Timestamp each raw move completed, ascending. */
  rawTimes: number[];
  /** Raw-stream index of each raw move, for the DNF blame highlight. */
  rawIndices: number[];
  /** Index of this row's alg in the analysis, if any. */
  algIndex: number | null;
  /** Native tokens to render, or null to render the raw outer moves. */
  nativeTokens: string[] | null;
}

/**
 * A half-turn native token reaches the same state whichever way it spins, so the display alg
 * carries no direction — but the user physically turned it one way, and the raw quarter turns
 * composing it record which.
 *
 * - An OUTER face reports ITSELF, so its raw window rotates the axis in the same sense as the
 *   token's own sign when turned the default way; an opposite net (`D' D'` under `D2`) is
 *   reversed.
 * - A SLICE/WIDE is reported as its OUTER compensation (`M` -> `L' R`), whose net axis rotation
 *   is always the OPPOSITE sign to the slice's own sign — so the same-sign case is the default
 *   and the opposite-sign case is reversed. This inversion is why the naive outer-face rule
 *   silently mis-rendered every slice double.
 *
 * `rawWindow` must already be relabeled into the token's NOTATION frame: a slice/wide/rotation
 * EARLIER in the row drifts the hardware frame, so an `R2` after an `E'` arrives as `B' B'` on
 * the wire. Without the relabel those are a foreign axis, net 0, and the double silently keeps
 * its default sense — a real field bug where hands `R' R'` rendered as `R R`.
 */
function isDoubleReversed(base: string, rawWindow: readonly string[]): boolean {
  const def = moveDef(base);
  if (!def) return false;
  let net = 0;
  for (const raw of rawWindow) {
    const t = parseToken(raw);
    if (!t) continue;
    const d = moveDef(t.base);
    if (!d || d.axis !== def.axis) continue;
    net += d.sign * (t.amount === 3 ? -1 : t.amount); // signed quarter count
  }
  if (net === 0) return false;
  const sameSign = net > 0 === def.sign > 0;
  const isOuter = 'UDRLFB'.includes(base);
  return isOuter ? !sameSign : sameSign;
}

/**
 * How many raw quarter-turn events a native token stands for, for timestamp mapping.
 *
 * The raw stream is quarter turns, so a half turn is two events. A slice is two outer
 * components. A WIDE is ONE: the alg database notates it as "outer face + whole-cube rotation"
 * and the converter drops the rotation (remapping the rest of the alg), so a wide contributes a
 * single outer move to the raw stream, exactly like a face. Rotations are zero.
 */
function rawSpan(token: { base: string; amount: number }): number {
  const quarters = token.amount === 2 ? 2 : 1;
  if (token.base === 'M' || token.base === 'E' || token.base === 'S') return 2 * quarters;
  return quarters;
}

/**
 * Build a native-notation schedule. Each row renders its `nativeTokens` when they reproduce the
 * row's raw outer transition, else the raw moves; the cube state is advanced by the raw truth
 * regardless, so the replay always solves. `memoTime` seeds the first move's timing. Returns
 * null only when there are no moves at all.
 */
export function buildNative(options: {
  rows: readonly NativeRow[];
  scramble: RenderState;
  memoTime: number;
  finishTime?: number | null;
}): ReconstructionSchedule | null {
  const { rows, scramble, memoTime, finishTime = null } = options;
  const out: ScheduledMove[] = [];
  let running = scramble;
  let lastRealTime = memoTime;

  for (const row of rows) {
    const truth = applyRenderSequence(running, row.rawMoves);

    // Prefer native tokens, but only when they reproduce the raw transition.
    let tokens = row.rawMoves;
    let native = false;
    if (row.nativeTokens && renderStatesEqual(applyRenderSequence(running, row.nativeTokens), truth)) {
      tokens = row.nativeTokens;
      native = true;
    }

    const parsed = tokens
      .map((s) => ({ str: s, tok: parseToken(s) }))
      .filter((e): e is { str: string; tok: NonNullable<ReturnType<typeof parseToken>> } =>
        e.tok !== null);
    const realCount = parsed.filter((e) => !isRotationBase(e.tok.base)).length;
    const nr = row.rawTimes.length;
    const spans = parsed.map((e) => (isRotationBase(e.tok.base) ? 0 : rawSpan(e.tok)));
    // Each real token consumes, IN ORDER, as many of the row's raw timestamps as its outer-move
    // span and completes at the MAX of that group — so a slice built from two outer components
    // lands on the later of the two, while a plain 1:1 move keeps its OWN timestamp. This holds
    // only when the spans sum to the raw-move count; otherwise fall back to proportional
    // grouping, so timing degrades rather than corrupts.
    const useSpans = nr > 0 && spans.reduce((a, b) => a + b, 0) === nr;
    const proportionalTime = (j: number): number => {
      if (nr <= 0 || realCount <= 0) return lastRealTime;
      const hi = Math.ceil(((j + 1) / realCount) * nr) - 1;
      return row.rawTimes[Math.min(Math.max(hi, 0), nr - 1)]!;
    };

    let realIdx = 0; // index among non-rotation tokens (proportional fallback)
    let rawCursor = 0; // next unconsumed raw timestamp (span mapping)
    // Tokens already emitted in this row — their accumulated drift is the hardware frame the
    // CURRENT token's raw window was recorded in.
    const priorTokens: string[] = [];

    for (const [ti, entry] of parsed.entries()) {
      const tok = entry.tok;
      if (isRotationBase(tok.base)) {
        // Regrip keyframe. Emitted at the current instant as a placeholder; `enforceMinGap`
        // re-times it into its own window between the neighbouring moves.
        out.push({
          base: tok.base,
          amount: tok.amount,
          time: lastRealTime,
          animStart: lastRealTime,
          isRotation: true,
          algIndex: row.algIndex,
          rawIndices: [],
          chordId: 0,
          doubleReversed: false,
        });
        priorTokens.push(entry.str);
        continue;
      }

      let t: number;
      const blame: number[] = [];
      let reversed = false;
      if (useSpans) {
        const lo = rawCursor;
        const hi = Math.min(rawCursor + spans[ti]!, nr) - 1;
        t = row.rawTimes[Math.min(Math.max(hi, 0), nr - 1)]!;
        // Blame indices only for raw (fallback) rows, where tokens are 1:1 with the raw
        // stream; native rows are clean matches and are never blamed.
        if (!native) {
          for (let k = lo; k <= Math.max(lo, hi); k++) {
            if (k < row.rawIndices.length) blame.push(row.rawIndices[k]!);
          }
        }
        if (tok.amount === 2) {
          const wLo = Math.min(lo, row.rawMoves.length);
          const wHi = Math.min(Math.max(lo, hi) + 1, row.rawMoves.length);
          if (wLo < wHi) {
            const toNotation = invertedFaceMap(driftFaceMap(priorTokens));
            const window = row.rawMoves.slice(wLo, wHi).map((m) => relabel(m, toNotation));
            reversed = isDoubleReversed(tok.base, window);
          }
        }
        rawCursor += spans[ti]!;
      } else {
        t = proportionalTime(realIdx);
        if (!native && realIdx < row.rawIndices.length) blame.push(row.rawIndices[realIdx]!);
      }

      const dur = Math.min(Math.max(t - lastRealTime, MIN_DURATION), MAX_DURATION);
      out.push({
        base: tok.base,
        amount: tok.amount,
        time: t,
        animStart: t - dur,
        isRotation: false,
        algIndex: row.algIndex,
        rawIndices: blame,
        chordId: 0,
        doubleReversed: reversed,
      });
      lastRealTime = t;
      realIdx++;
      priorTokens.push(entry.str);
    }

    running = truth;
  }

  if (!out.length) return null;
  return makeSchedule(scramble, enforceMinGap(groupChords(dropCancellingRotations(out))), finishTime);
}

// MARK: - Cancelling regrip pairs

/**
 * Drop a pair of whole-cube rotations that cancel each other out with nothing but a
 * net-identity detour between them (`x'` … `x`).
 *
 * A cancelled seam splits one physical move across two rows, and when both halves are
 * wides/slices the leftovers are pure frame bookkeeping. The solution card combines them across
 * the row boundary, but the player keeps each row's own tokens — they have to reproduce that
 * row's raw transition or its slices drop back to their wire components — so the pair reaches
 * the schedule as two keyframes that spin the cube away and straight back, half a second the
 * hands never spent. And when a mistake was taken back right at that seam the two are not even
 * adjacent, which is the reported case.
 *
 * The pair is removable whenever the moves BETWEEN them compose to the identity — a taken-back
 * mistake is exactly that: with W = identity, every state before and after the window is
 * untouched and only the two animations go away. The window's moves are relabeled through the
 * rotation (they were written in the rotated frame and now run in the unrotated one), and the
 * rewrite is verified against the render model before it is accepted: this list is what the
 * player replays, so a wrong edit here would show the wrong layers turning.
 *
 * Deliberately NOT part of the per-row native acceptance test — each row still validates with
 * its rotations in place, so a slice stays a slice.
 */
export function dropCancellingRotations(moves: readonly ScheduledMove[]): ScheduledMove[] {
  let out = moves.slice();
  let changed = true;
  while (changed) {
    changed = false;
    for (let i = 0; i < out.length; i++) {
      if (!out[i]!.isRotation) continue;
      let j = i + 1;
      while (j < out.length && !out[j]!.isRotation) j++;
      if (j >= out.length) continue;
      const c = combine(tokenStringOf(out[i]!), tokenStringOf(out[j]!));
      if (!c || c.kind !== 'identity') continue;
      const window = unrotatedWindow(out.slice(i + 1, j), tokenStringOf(out[i]!));
      if (!window) continue;
      out = [...out.slice(0, i), ...window, ...out.slice(j + 1)];
      changed = true;
      break; // indices shifted; rescan
    }
  }
  return out;
}

/**
 * The moves inside a cancelling rotation pair, rewritten to run WITHOUT the pair: each
 * relabeled from the rotated frame back into the physical one, so it still turns the layer the
 * hands turned. Null unless the rewrite provably does the same thing the window did inside the
 * rotations AND amounts to nothing overall — the exact condition under which the pair may go.
 */
function unrotatedWindow(
  window: readonly ScheduledMove[], rotation: string,
): ScheduledMove[] | null {
  const map = driftFaceMap([rotation]);
  const out: ScheduledMove[] = [];
  for (const m of window) {
    const token = relabel(tokenStringOf(m), map);
    const t = parseToken(token);
    if (!t) return null;
    out.push({ ...m, base: t.base, amount: t.amount, isRotation: false });
  }
  const solved = solvedRenderState();
  const inside = [rotation, ...window.map(tokenStringOf), invertRotationToken(rotation)];
  const rewritten = out.map(tokenStringOf);
  if (!renderStatesEqual(applyRenderSequence(solved, rewritten), solved)) return null;
  if (!renderStatesEqual(
    applyRenderSequence(solved, inside), applyRenderSequence(solved, rewritten))) return null;
  return out;
}

function invertRotationToken(t: string): string {
  if (t.endsWith('2')) return t;
  return t.endsWith("'") ? t.slice(0, -1) : `${t}'`;
}

// MARK: - Chord grouping

/**
 * Fuse runs of adjacent, near-simultaneous, disjoint-layer moves into one shared animation
 * window so they animate concurrently. Order is preserved; only each member's timing and
 * `chordId` is rewritten. Rotations never chord.
 */
export function groupChords(moves: readonly ScheduledMove[]): ScheduledMove[] {
  if (!moves.length) return [];
  const out = moves.map((m) => ({ ...m }));
  let cid = 0;
  let i = 0;
  while (i < out.length) {
    const group = [i];
    const union = out[i]!.isRotation ? new Set<number>() : turningLayer(out[i]!.base);
    let j = i + 1;
    while (!out[i]!.isRotation && j < out.length && !out[j]!.isRotation
      && Math.abs(out[j]!.time - out[i]!.time) <= CHORD_EPSILON) {
      const layer = turningLayer(out[j]!.base);
      let disjoint = true;
      for (const p of layer) if (union.has(p)) { disjoint = false; break; }
      if (!disjoint) break;
      group.push(j);
      for (const p of layer) union.add(p);
      j++;
    }
    if (group.length > 1) {
      const animStart = Math.min(...group.map((k) => out[k]!.animStart));
      const time = Math.max(...group.map((k) => out[k]!.time));
      for (const k of group) {
        out[k]!.animStart = animStart;
        out[k]!.time = time;
        out[k]!.chordId = cid;
      }
    } else {
      out[i]!.chordId = cid;
    }
    cid++;
    i = j;
  }
  return out;
}

// MARK: - Minimum-gap spacing

/**
 * Guarantee every move a visible animation window.
 *
 * The renderer cannot begin a move until the previous chord completes, so two consecutive
 * non-parallel moves whose completion times are closer than `MIN_DURATION` render the second as
 * an instantaneous flash. Members of one chord keep their shared instant (a real slice still
 * lands as a single simultaneous motion); only the gap BETWEEN chords is widened, and only when
 * it is too small. Catch-up bounds the drift: an isolated tight cluster shifts forward by at
 * most a few tens of ms and snaps back to real timing at the next real pause.
 *
 * ROTATIONS are re-timed here wholesale: each gets its own `ROTATION_DURATION` window, placed
 * to END right when the next real move's animation begins (so the regrip reads as the lead-in
 * to the alg it belongs to) but never starting before the previous chord completes. When the
 * real pause is shorter, the rotation starts immediately after the previous chord and the
 * following moves are pushed later by the ordinary catch-up — the animated regrip borrows time
 * rather than swallowing, or being swallowed by, a too-short pause. A run of consecutive
 * rotations shares one lookahead so each still gets a full window.
 */
export function enforceMinGap(moves: readonly ScheduledMove[]): ScheduledMove[] {
  if (!moves.length) return [];
  const out = moves.map((m) => ({ ...m }));
  let prevTime = -Infinity;
  let i = 0;
  while (i < out.length) {
    if (out[i]!.isRotation) {
      let r = i;
      while (r < out.length && out[r]!.isRotation) r++;
      // Earliest possible start: after the previous chord, or the placeholder instant when the
      // schedule opens with a rotation.
      let start = Number.isFinite(prevTime) ? prevTime : out[i]!.animStart;
      // Anchor the block to finish as the next real move's window opens.
      if (r < out.length) {
        start = Math.max(start, out[r]!.animStart - ROTATION_DURATION * (r - i));
      }
      for (let k = i; k < r; k++) {
        out[k]!.animStart = start;
        out[k]!.time = start + ROTATION_DURATION;
        start += ROTATION_DURATION;
      }
      prevTime = start;
      i = r;
      continue;
    }
    const cid = out[i]!.chordId;
    let j = i;
    while (j < out.length && out[j]!.chordId === cid && !out[j]!.isRotation) j++;
    const realTime = out[i]!.time; // chord members share this
    const newTime = Math.max(realTime, prevTime + MIN_DURATION);
    const shift = newTime - realTime;
    for (let k = i; k < j; k++) {
      out[k]!.time = newTime;
      out[k]!.animStart += shift;
      // Never open a window under the previous chord/rotation — the renderer cannot animate it
      // until that one completes, and a pre-dated start renders as a mid-turn snap.
      if (Number.isFinite(prevTime)) out[k]!.animStart = Math.max(out[k]!.animStart, prevTime);
    }
    prevTime = newTime;
    i = j;
  }
  return out;
}

// MARK: - Seeking

/**
 * The cube state at time `t`, plus any in-flight turns to interpolate.
 *
 * Moves completing at or before `t` are fully applied; the one chord currently animating is
 * returned as partial layer turns (its members share the window, so they animate together). An
 * in-flight ROTATION animates the whole cube, sine-eased — a regrip settles into the new grip
 * rather than spinning at constant speed; layer moves stay linear. Full replay from the
 * scramble every call, which for at most ~90 moves is trivially cheap.
 */
export function stateAt(
  schedule: ReconstructionSchedule, t: number,
): { state: RenderState; turning: LayerTurn[] } {
  let state = schedule.scramble;
  const turning: LayerTurn[] = [];
  let activeChord: number | null = null;
  for (const m of schedule.moves) {
    if (m.time <= t) {
      state = applyBase(state, m.base, m.amount);
    } else if (m.animStart <= t) {
      if (activeChord === null) activeChord = m.chordId;
      if (m.chordId !== activeChord) break; // the next chord has not started
      const dur = moveDuration(m);
      let frac = dur > 0 ? Math.min(Math.max((t - m.animStart) / dur, 0), 1) : 1;
      if (m.isRotation) frac = (1 - Math.cos(Math.PI * frac)) / 2; // sine ease-in-out
      turning.push(layerTurn(m.base, m.amount, frac, m.doubleReversed));
    } else {
      break; // future move
    }
  }
  return { state, turning };
}

/** The fully-applied state at or before `t`, with no in-flight turn. */
export function settledState(schedule: ReconstructionSchedule, t: number): RenderState {
  let state = schedule.scramble;
  for (const m of schedule.moves) {
    if (m.time <= t) state = applyBase(state, m.base, m.amount);
  }
  return state;
}
