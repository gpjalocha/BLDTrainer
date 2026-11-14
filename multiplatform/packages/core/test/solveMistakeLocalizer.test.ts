/**
 * Port of `SolveMistakeLocalizerTests` (in `BLDTrainerTests/SolveMistakeDetectorTests.swift`).
 *
 * Ground truth is built the same way as the detector suite: a random "correct" solve stream,
 * one slip spliced in (extra / missing / wrong-direction), residual = inverse(correct) composed
 * with the executed stream — the localizer must name the slip AND its position.
 *
 * Positions can legitimately smear across a few adjacent indices when the slip commutes with
 * its neighbours, so the assertions allow that small window. That spread IS the uncertainty,
 * not sloppiness in the test.
 */

import { describe, expect, it } from 'vitest';
import { CubeState } from '../src/cube/CubeState';
import {
  PHYSICAL_TOKENS, WIDE_TOKENS, type PhysicalToken,
} from '../src/reconstruction/solveMistakeDetector';
import { localize } from '../src/reconstruction/solveMistakeLocalizer';

const QUARTER_MOVES = ['U', "U'", 'R', "R'", 'F', "F'", 'D', "D'", 'L', "L'", 'B', "B'"];

/** Deterministic xorshift RNG, so a failure is reproducible. */
class RNG {
  private s: bigint;
  constructor(seed: bigint) { this.s = seed; }
  next(n: number): number {
    const M = (1n << 64n) - 1n;
    this.s = (this.s ^ ((this.s << 13n) & M)) & M;
    this.s = (this.s ^ (this.s >> 7n)) & M;
    this.s = (this.s ^ ((this.s << 17n) & M)) & M;
    return Number(this.s % BigInt(n));
  }
}

function stateOf(moves: readonly string[]): CubeState {
  const s = new CubeState();
  for (const m of moves) s.applyMoveString(m);
  return s;
}

/** A quarter-turn stream with no immediate same-face repeats, like a real solve's events. */
function randomStream(count: number, rng: RNG): string[] {
  const out: string[] = [];
  while (out.length < count) {
    const m = QUARTER_MOVES[rng.next(QUARTER_MOVES.length)]!;
    if (out[out.length - 1]?.[0] === m[0]) continue;
    out.push(m);
  }
  return out;
}

/**
 * Residual of `executed` deviating from `correct`. The scramble is by construction the inverse
 * of the correct stream, so scramble composed with correct is the identity.
 */
function residual(correct: readonly string[], executed: readonly string[]): CubeState {
  return stateOf(correct).inverse.applying(stateOf(executed));
}

describe('outer-move slips', () => {
  it('localizes an extra quarter move', () => {
    const rng = new RNG(0x1ea7beefn);
    for (let i = 0; i < 40; i++) {
      const correct = randomStream(60, rng);
      const at = rng.next(correct.length + 1);
      const extra = QUARTER_MOVES[rng.next(QUARTER_MOVES.length)]!;
      const executed = correct.slice();
      executed.splice(at, 0, extra);
      const loc = localize(executed, residual(correct, executed));
      expect(loc, `extra ${extra} at ${at} not localized`).not.toBeNull();
      expect(loc!.kind).toBe('extra');
      expect([...loc!.highlightIndices].some((x) => Math.abs(x - at) <= 2),
        `extra ${extra} at ${at}, highlighted ${[...loc!.highlightIndices].sort((a, b) => a - b).join(',')}`)
        .toBe(true);
      expect(loc!.summary).toContain(`extra ${extra} `);
    }
  }, 30_000);

  it('localizes an extra half turn as a pair', () => {
    const rng = new RNG(0xd00df00dn);
    for (let i = 0; i < 40; i++) {
      const correct = randomStream(60, rng);
      const at = rng.next(correct.length + 1);
      const extra = QUARTER_MOVES[rng.next(QUARTER_MOVES.length)]!;
      const executed = correct.slice();
      executed.splice(at, 0, extra, extra); // a half turn arrives as two quarter events
      const loc = localize(executed, residual(correct, executed));
      expect(loc, `extra ${extra} ${extra} at ${at} not localized`).not.toBeNull();
      expect(loc!.kind).toBe('extra');
      expect([...loc!.highlightIndices].some((x) => Math.abs(x - at) <= 2)).toBe(true);
    }
  }, 30_000);

  it('localizes a missing move', () => {
    const rng = new RNG(0xcafebaben);
    for (let i = 0; i < 40; i++) {
      const correct = randomStream(60, rng);
      const at = rng.next(correct.length);
      const executed = correct.slice();
      const [skipped] = executed.splice(at, 1);
      const loc = localize(executed, residual(correct, executed));
      expect(loc, `missing ${skipped} at ${at} not localized`).not.toBeNull();
      if (loc!.kind === 'missing') {
        expect(loc!.highlightIndices.size, 'missing has no executed move to point at').toBe(0);
        expect(loc!.summary).toContain(`missing ${skipped} `);
      } else {
        // Equivalent reading: when the skipped move commutes back to sit next to a same-face
        // executed move, "missing X before X'" IS "extra X'" (they cancel), or "that X should
        // have been X2". The localizer prefers those because they give an executed move to
        // highlight — verify it points at the right neighbourhood.
        expect([...loc!.highlightIndices].some((x) => Math.abs(x - at) <= 3),
          `missing ${skipped} at ${at} read as '${loc!.summary}'`).toBe(true);
      }
    }
  }, 30_000);

  it('localizes a wrong-direction move', () => {
    const rng = new RNG(0xfacefeedn);
    for (let i = 0; i < 40; i++) {
      const correct = randomStream(60, rng);
      const at = rng.next(correct.length);
      const executed = correct.slice();
      const intended = executed[at]!;
      executed[at] = intended.endsWith("'") ? intended.slice(0, -1) : `${intended}'`;
      const loc = localize(executed, residual(correct, executed));
      expect(loc, `wrong move at ${at} not localized`).not.toBeNull();
      expect(loc!.kind).toBe('wrong');
      expect(loc!.highlightIndices.has(at)).toBe(true);
      expect(loc!.summary).toContain(intended);
    }
  }, 30_000);
});

describe('negatives', () => {
  it('returns null for a solved residual or an empty stream', () => {
    expect(localize(['R', 'U'], new CubeState())).toBeNull();
    const oneMove = new CubeState();
    oneMove.applyMoveString('R');
    expect(localize([], oneMove)).toBeNull();
  });

  it('refuses to confabulate a position for two separated slips', () => {
    // Two extra moves far apart are not a single insertion — the walk must find nothing.
    const rng = new RNG(0x0b57ac1en);
    const correct = randomStream(60, rng);
    const executed = correct.slice();
    executed.splice(10, 0, 'U');
    executed.splice(40, 0, 'R');
    const loc = localize(executed, residual(correct, executed));
    expect(loc?.summary ?? null).toBeNull();
  });
});

/**
 * Simulates the recorded stream for a mid-solve physical slice/wide turn: the turn arrives as
 * its outer compensation, and every subsequent hand-frame move is reported under the shifted
 * face labels. The compensation is emitted as QUARTER events (hardware never reports an "R2"
 * token) in reduced form — a wide r's formal `R R' L` compensation is physically just `L`,
 * since the R layer never moves relative to the core.
 */
function recordedStream(
  pre: readonly string[], tokens: readonly PhysicalToken[], post: readonly string[],
): { recorded: string[]; window: number } {
  const slotNames = ['U', 'R', 'F', 'D', 'L', 'B'];
  const slotIndex: Record<string, number> = { U: 0, R: 1, F: 2, D: 3, L: 4, B: 5 };
  let centers = [0, 1, 2, 3, 4, 5];
  const recorded: string[] = [];
  const doUserMove = (m: string) => {
    recorded.push(slotNames[centers[slotIndex[m[0]!]!]!]! + m.slice(1));
  };
  for (const m of pre) doUserMove(m); // pre-slip: no drift yet, recorded verbatim
  let window = 0;
  for (const token of tokens) {
    // Each token's compensation lands under the drift accumulated by the tokens BEFORE it.
    const net = new Map<string, number>();
    for (const t of token.tracked) {
      const amt = t.endsWith('2') ? 2 : t.endsWith("'") ? 3 : 1;
      net.set(t[0]!, (net.get(t[0]!) ?? 0) + amt);
    }
    for (const face of [...net.keys()].sort()) {
      switch (net.get(face)! % 4) {
        case 1: doUserMove(face); window += 1; break;
        case 2: doUserMove(face); doUserMove(face); window += 2; break;
        case 3: doUserMove(`${face}'`); window += 1; break;
        default: break;
      }
    }
    const old = centers;
    centers = old.map((_, slot) => old[token.state.centers[slot]!]!);
  }
  for (const m of post) doUserMove(m);
  return { recorded, window };
}

describe('slice and wide slips', () => {
  it('localizes every slice and wide token by name at its exact window', () => {
    const rng = new RNG(0x51decafen);
    const tokens = [...PHYSICAL_TOKENS, ...WIDE_TOKENS]
      .filter((t) => !t.state.centers.every((v, i) => v === i));
    expect(tokens.length).toBe(27);
    for (const token of tokens) {
      for (let i = 0; i < 4; i++) {
        const pre = randomStream(10 + rng.next(20), rng);
        const post = randomStream(10 + rng.next(20), rng);
        const { recorded, window } = recordedStream(pre, [token], post);
        const loc = localize(recorded, residual([...pre, ...post], recorded));
        expect(loc, `extra ${token.name} not localized`).not.toBeNull();
        expect(loc!.kind, `${token.name}: ${loc!.summary}`).toBe('extra');
        expect(loc!.summary).toContain(`extra ${token.name} `);
        for (let j = pre.length; j < pre.length + window; j++) {
          expect(loc!.highlightIndices.has(j),
            `${token.name} at ${pre.length}, highlighted ${[...loc!.highlightIndices].sort((a, b) => a - b).join(',')}`)
            .toBe(true);
        }
      }
    }
  }, 120_000);

  it('localizes two consecutive physical turns as one slip', () => {
    // Real field cases. The second token's compensation arrives relabeled through the first's
    // drift; the composed candidate table encodes that. NB the mixed-axis pairs here are
    // exactly what distinguishes the correct target form from the conjugated-X one.
    const rng = new RNG(0x2571ce55n);
    const byName = new Map(PHYSICAL_TOKENS.map((t) => [t.name, t]));
    for (const combo of [["M'", "S'"], ["E'", "M'"], ["S'", "E'"], ['M', 'U'], ['M2', "E'"]]) {
      for (let i = 0; i < 3; i++) {
        const pre = randomStream(10 + rng.next(20), rng);
        const post = randomStream(10 + rng.next(20), rng);
        const tokens = combo.map((n) => byName.get(n)!);
        const { recorded, window } = recordedStream(pre, tokens, post);
        const loc = localize(recorded, residual([...pre, ...post], recorded));
        expect(loc, `extra ${combo.join(' ')} not localized`).not.toBeNull();
        expect(loc!.kind, `${combo.join(' ')}: ${loc!.summary}`).toBe('extra');
        for (const t of combo) expect(loc!.summary, combo.join(' ')).toContain(t);
        for (let j = pre.length; j < pre.length + window; j++) {
          expect(loc!.highlightIndices.has(j),
            `${combo.join(' ')} at ${pre.length} w${window}: ${loc!.summary}`).toBe(true);
        }
      }
    }
  }, 60_000);

  it('absorbs a wobble inside the compensation window', () => {
    // A real M2 often wobbles: a rotation threshold crossed and re-crossed emits a cancelling
    // pair INSIDE the window (here `R R'` mid-M2, an actual field failure — "detected but not
    // localized"). The variable-length gate must absorb it and still pin the slip.
    const rng = new RNG(0x4d324d32n);
    const pre = randomStream(25, rng);
    const post = randomStream(25, rng);
    const comp = ['R', "L'", 'R', "R'", 'R', "L'"]; // M2 events plus one wobble pair
    const map: Record<string, string> = { U: 'D', D: 'U', F: 'B', B: 'F', R: 'R', L: 'L' };
    const relabelX2 = (m: string) => map[m[0]!]! + m.slice(1);
    const recorded = [...pre, ...comp, ...post.map(relabelX2)];
    const loc = localize(recorded, residual([...pre, ...post], recorded));
    expect(loc, 'wobbled M2 not localized').not.toBeNull();
    expect(loc!.summary).toContain('extra M2 ');
    for (let j = pre.length; j < pre.length + comp.length; j++) {
      expect(loc!.highlightIndices.has(j),
        `highlighted ${[...loc!.highlightIndices].sort((a, b) => a - b).join(',')}`).toBe(true);
    }
  });

  it('names an end-of-solve slice as a slice, with no rotated-frame note', () => {
    // The residual is its compensation with no tail to relabel, so it also reads as a raw
    // "extra R L'" pair — the slice name must win, and nothing came after it to relabel.
    const rng = new RNG(0x0ddba11n);
    const token = PHYSICAL_TOKENS.find((t) => t.name === 'M')!;
    const pre = randomStream(30, rng);
    const { recorded, window } = recordedStream(pre, [token], []);
    const loc = localize(recorded, residual(pre, recorded));
    expect(loc, 'end-of-solve M not localized').not.toBeNull();
    expect(loc!.summary).toContain('extra M ');
    expect(loc!.summary).not.toContain('rotated frame');
    for (let j = pre.length; j < pre.length + window; j++) {
      expect(loc!.highlightIndices.has(j)).toBe(true);
    }
  });
});
