/**
 * Port of `BLDTrainerTests/SolveMistakeDetectorTests.swift`.
 *
 * The core idea: take a random scramble, use its inverse as the solution, splice one extra
 * move into the middle, and the detector — given only the final tracked state — must name that
 * extra move, or its class. A mistake at the END of the solve must be named EXACTLY (M, not
 * "one of M/E/S"), because the exact pass maps the full state including the orbit vector.
 *
 * The drift simulator (`reportedStream`) is the ground truth for mid-solve mistakes: it models
 * the real physics, where a center-shifting slip rotates the core relative to the solver's
 * hands and the solver keeps turning in the HAND frame, so the cube reports the whole tail
 * relabeled.
 */

import { describe, expect, it } from 'vitest';
import { CubeState } from '../src/cube/CubeState';
import {
  PHYSICAL_TOKENS, ROTATIONS, WIDE_TOKENS, candidateExtraMoves, centerCycles, edgeCycles,
  hintText, observableState, regrip, signature, type PhysicalToken,
} from '../src/reconstruction/solveMistakeDetector';

const OUTER_MOVES = [
  'U', "U'", 'U2', 'R', "R'", 'R2', 'F', "F'", 'F2',
  'D', "D'", 'D2', 'L', "L'", 'L2', 'B', "B'", 'B2',
];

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

function randomMoves(count: number, rng: RNG): string[] {
  return Array.from({ length: count }, () => OUTER_MOVES[rng.next(OUTER_MOVES.length)]!);
}

function invert(moves: readonly string[]): string[] {
  return moves.slice().reverse().map((m) => {
    if (m.endsWith('2')) return m;
    if (m.endsWith("'")) return m.slice(0, -1);
    return `${m}'`;
  });
}

/**
 * Simulates the real physics: a center-shifting mistake rotates the core relative to the
 * solver's hands, and the solver continues in the HAND frame — so the cube reports every
 * subsequent user-frame turn as whichever face's center currently sits at that slot.
 */
function reportedStream(
  pre: readonly string[], extra: readonly PhysicalToken[], post: readonly string[],
): string[] {
  const slotNames = ['U', 'R', 'F', 'D', 'L', 'B'];
  const slotIndex: Record<string, number> = { U: 0, R: 1, F: 2, D: 3, L: 4, B: 5 };
  let centers = [0, 1, 2, 3, 4, 5]; // centers[slot] = which face's center sits at this slot
  const reported: string[] = [];
  const doUserMove = (m: string) => {
    const slot = slotIndex[m[0]!]!;
    reported.push(slotNames[centers[slot]!]! + m.slice(1));
  };
  for (const m of pre) doUserMove(m);
  for (const tok of extra) {
    for (const m of tok.tracked) doUserMove(m); // compensation, relabeled by the current drift
    const old = centers; // then the physical center shift composes
    centers = old.map((_, slot) => old[tok.state.centers[slot]!]!);
  }
  for (const m of post) doUserMove(m);
  return reported;
}

/** The tracked residual the detector sees after a mid-solve slip, hand frame throughout. */
function simulatedResidual(
  scramble: readonly string[], extra: readonly PhysicalToken[], at: number,
): CubeState {
  const solution = invert(scramble);
  const cut = Math.max(0, Math.min(at, solution.length));
  return stateOf(reportedStream(
    [...scramble, ...solution.slice(0, cut)], extra, solution.slice(cut)));
}

function names(s: CubeState): string[] {
  return candidateExtraMoves(s).flatMap((c) => c.names);
}

const ALL_TOKENS: PhysicalToken[] = [...PHYSICAL_TOKENS, ...WIDE_TOKENS];

describe('rotation machinery', () => {
  it('has 24 whole-cube rotations', () => {
    expect(ROTATIONS.length).toBe(24);
  });

  it('keeps the signature invariant under conjugation', () => {
    const sig = (s: CubeState) => signature(s.cp, s.co, s.ep, s.eo);
    const mul = (a: CubeState, b: CubeState): CubeState => {
      const r = a.clone();
      for (let i = 0; i < 8; i++) {
        r.cp[i] = a.cp[b.cp[i]!]!;
        r.co[i] = (a.co[b.cp[i]!]! + b.co[i]!) % 3;
      }
      for (let i = 0; i < 12; i++) {
        r.ep[i] = a.ep[b.ep[i]!]!;
        r.eo[i] = (a.eo[b.ep[i]!]! + b.eo[i]!) % 2;
      }
      return r;
    };
    const rng = new RNG(0x51ed270bn);
    for (let i = 0; i < 200; i++) {
      const g = stateOf(randomMoves(3 + rng.next(12), rng));
      const q = stateOf(randomMoves(1 + rng.next(20), rng));
      expect(sig(mul(mul(q.inverse, g), q)), 'conjugation changed the signature').toBe(sig(g));
    }
  });

  it('recovers slice structure through a regrip', () => {
    for (const obs of [['R', "L'"], ['U', "D'"], ["F'", 'B']]) { // M, E, S
      const rg = regrip(observableState(obs));
      expect(rg.cornersCleanable).toBe(true);
      expect(rg.cornerCycles).toEqual([]);
      expect(rg.edgeCycles.map((c) => c[0])).toEqual([4]);
      expect(rg.orbitCycles.map((c) => c[0])).toEqual([4]);
    }
    for (const obs of [['R2', 'L2'], ['U2', 'D2'], ['F2', 'B2']]) { // M2, E2, S2
      const rg = regrip(observableState(obs));
      expect(rg.cornerCycles).toEqual([]);
      expect(rg.edgeCycles.map((c) => c[0])).toEqual([2, 2]);
    }
  });
});

describe('physical move set', () => {
  it('has 27 single moves and 18 wides', () => {
    expect(PHYSICAL_TOKENS.length).toBe(27);
    expect(WIDE_TOKENS.length).toBe(18);
  });

  it('derives every slice as a true slice', () => {
    // Corners solved, one edge 4-cycle (quarter) or two 2-cycles (half), matching non-identity
    // orbit. This pins the direction conventions: the self-derived baked rotation is unique, so
    // a wrong direction anywhere would leave the corners unsolved and fail here.
    for (const tok of PHYSICAL_TOKENS) {
      if ('URFDLB'.includes(tok.name[0]!)) continue;
      const ec = edgeCycles(tok.state.ep, tok.state.eo);
      const oc = centerCycles(tok.state.centers);
      const isHalf = tok.name.endsWith('2');
      const solved = tok.state.cp.every((v, i) => v === i) && tok.state.co.every((v) => v === 0);
      expect(solved, `${tok.name} corners not solved`).toBe(true);
      expect(ec.map((c) => c[0]), `${tok.name} edge cycles`).toEqual(isHalf ? [2, 2] : [4]);
      expect(oc.map((c) => c[0]), `${tok.name} orbit`).toEqual(isHalf ? [2, 2] : [4]);
    }
  });

  it('tracks every wide move as the opposite outer face', () => {
    // u == D, r == L, f == B — this pins the wide = outer+slice composition directions.
    const expected: Record<string, string> = {
      r: 'L', "r'": "L'", r2: 'L2', l: 'R', "l'": "R'", l2: 'R2',
      u: 'D', "u'": "D'", u2: 'D2', d: 'U', "d'": "U'", d2: 'U2',
      f: 'B', "f'": "B'", f2: 'B2', b: 'F', "b'": "F'", b2: 'F2',
    };
    for (const w of WIDE_TOKENS) {
      const got = observableState(w.tracked);
      const want = observableState([expected[w.name]!]);
      expect({ cp: got.cp, co: got.co, ep: got.ep, eo: got.eo },
        `wide ${w.name} tracked form is not ${expected[w.name]}`)
        .toEqual({ cp: want.cp, co: want.co, ep: want.ep, eo: want.eo });
    }
  });
});

describe('regressions captured from the real app', () => {
  it('names a drifted extra S2 exactly', () => {
    // Corners are a whole-cube half rotation. Matched in its orbit bucket, so it must name the
    // exact slice — S2 alone, not the M2/E2/S2 class and not the spurious combos that merely
    // share the signature.
    const s = new CubeState();
    s.cp = [5, 4, 7, 6, 1, 0, 3, 2];
    s.co = [0, 0, 0, 0, 0, 0, 0, 0];
    s.ep = [1, 5, 3, 7, 2, 6, 0, 4, 9, 8, 11, 10];
    s.eo = [1, 0, 1, 0, 0, 1, 0, 1, 0, 0, 0, 0];

    const cands = candidateExtraMoves(s);
    expect(cands.length, 'should be the single exact slice, not a pile of combos').toBe(1);
    expect(cands[0]!.names).toEqual(['S2']);
    expect(names(s).some((n) => n.includes(' ')), 'no multi-move combos should leak in')
      .toBe(false);
    expect(hintText(s)).toContain('slice double turn');
  });

  it('names a drifted extra M exactly', () => {
    const s = new CubeState();
    s.cp = [4, 5, 1, 0, 7, 6, 2, 3];
    s.co = [2, 1, 2, 1, 1, 2, 1, 2];
    s.ep = [8, 11, 9, 1, 3, 5, 10, 7, 4, 6, 2, 0];
    s.eo = [0, 0, 0, 1, 0, 1, 0, 0, 0, 0, 0, 0];
    expect(candidateExtraMoves(s)[0]!.names).toEqual(['M']);
  });
});

describe('generate and detect', () => {
  it('detects every single token executed mid-solve, under its own name', () => {
    const rng = new RNG(0xb16b00b5n);
    for (const tok of ALL_TOKENS) {
      for (let i = 0; i < 8; i++) {
        const scramble = randomMoves(15, rng);
        const k = 1 + rng.next(Math.max(1, invert(scramble).length - 1));
        const s = simulatedResidual(scramble, [tok], k);
        expect(names(s), `token ${tok.name} executed at ${k} not detected`).toContain(tok.name);
      }
    }
  }, 60_000);

  it('lists only outer spellings for a mid-solve outer half turn', () => {
    // Under the drift model a real wide would have relabeled the rest of the solve, producing a
    // different residual — so a wide name here would be wrong.
    const rng = new RNG(0x1dea0ffn);
    const scramble = randomMoves(15, rng);
    const u2 = PHYSICAL_TOKENS.find((t) => t.name === 'U2')!;
    const got = names(simulatedResidual(scramble, [u2], 5));
    expect(got).toContain('U2');
    expect(got.every((n) => !'rludfbMES'.includes(n[0]!)),
      `slice/wide names leaked into an outer-only match: ${got.join(', ')}`).toBe(true);
  });

  it('detects a mid-solve slice+face combo', () => {
    // The reported case that motivated the drift model: a physical "E2 L" buried mid-solve.
    const rng = new RNG(0xe2135eedn);
    const byName = new Map(PHYSICAL_TOKENS.map((t) => [t.name, t]));
    for (let i = 0; i < 5; i++) {
      const scramble = randomMoves(15, rng);
      const k = 1 + rng.next(Math.max(1, invert(scramble).length - 1));
      const s = simulatedResidual(scramble, [byName.get('E2')!, byName.get('L')!], k);
      const cands = candidateExtraMoves(s);
      expect(cands.flatMap((c) => c.names), `E2 L at ${k} not in candidates`).toContain('E2 L');
      expect(cands[0]!.structure).toContain('centers shifted');
    }
  });

  it('detects every single token spliced at the very end', () => {
    const rng = new RNG(0x0ddba11en);
    for (const tok of ALL_TOKENS) {
      const scramble = randomMoves(15, rng);
      const s = stateOf([...scramble, ...invert(scramble), ...tok.tracked]);
      expect(names(s), `end token ${tok.name} not detected`).toContain(tok.name);
    }
  }, 30_000);

  it('never names a wrong-axis slice for an end-spliced slice', () => {
    const rng = new RNG(0x0ddba11en);
    const axisOf: Record<string, string> = {
      M: 'M', E: 'E', S: 'S', r: 'M', l: 'M', u: 'E', d: 'E', f: 'S', b: 'S',
    };
    for (const tok of ALL_TOKENS) {
      if ('URFDLB'.includes(tok.name[0]!)) continue;
      const scramble = randomMoves(15, rng);
      const s = stateOf([...scramble, ...invert(scramble), ...tok.tracked]);
      const axis = axisOf[tok.name[0]!]!;
      const wrong = names(s).filter((n) => {
        const f = n[0]!;
        return ['M', 'E', 'S'].includes(f) && f !== axis && !n.includes(' ');
      });
      expect(wrong, `end ${tok.name} surfaced wrong-axis names`).toEqual([]);
    }
  }, 30_000);

  it('produces candidates for a random two-token mistake', () => {
    const rng = new RNG(0xcafef00dn);
    for (let i = 0; i < 150; i++) {
      const a = PHYSICAL_TOKENS[rng.next(PHYSICAL_TOKENS.length)]!;
      const b = PHYSICAL_TOKENS[rng.next(PHYSICAL_TOKENS.length)]!;
      const scramble = randomMoves(15, rng);
      const k = 1 + rng.next(Math.max(1, scramble.length));
      const s = simulatedResidual(scramble, [a, b], k);
      if (s.isSolved) continue; // net-identity mistake (M M', U2 U2) — undetectable by design
      expect(candidateExtraMoves(s).length, `pair ${a.name} ${b.name} produced no candidates`)
        .toBeGreaterThan(0);
    }
  }, 60_000);
});

describe('negatives: ordinary BLD leftovers', () => {
  it('does not mistake a normal unsolved case for an extra move', () => {
    const edge3 = new CubeState();
    edge3.ep = [1, 5, 2, 3, 4, 0, 6, 7, 8, 9, 10, 11];
    expect(candidateExtraMoves(edge3), 'edge 3-cycle').toEqual([]);

    const corner3 = new CubeState();
    corner3.cp = [3, 1, 2, 7, 4, 5, 6, 0];
    expect(candidateExtraMoves(corner3), 'corner 3-cycle').toEqual([]);

    const twist = new CubeState();
    twist.co = [1, 2, 0, 0, 0, 0, 0, 0];
    expect(candidateExtraMoves(twist), 'twisted pair').toEqual([]);

    const flip = new CubeState();
    flip.eo = [1, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0];
    expect(candidateExtraMoves(flip), 'flipped pair').toEqual([]);
  });

  it('keeps the slice false-positive rate low', () => {
    // History of the bound: 5% for the hardcoded-pattern matcher, 6.2% when the per-orbit
    // table added combo shapes, 9.5% with the general drift tier that catches real mid-solve
    // slice+face/wide mistakes. Each step trades a little junk noise for real coverage, and the
    // hint is phrased "possible" throughout.
    const rng = new RNG(0xfeedfacen);
    let fired = 0;
    let total = 0;
    for (let i = 0; i < 3000; i++) {
      const s = stateOf(randomMoves(4 + rng.next(4), rng));
      if (s.isSolved) continue;
      total++;
      if (candidateExtraMoves(s).some((c) => c.structure.includes('slice'))) fired++;
    }
    const rate = fired / total;
    expect(rate, `slice false-positive rate too high: ${rate}`).toBeLessThan(0.12);
  }, 60_000);

  it('gives no hint for a solved cube', () => {
    expect(hintText(new CubeState())).toBeNull();
    expect(candidateExtraMoves(new CubeState())).toEqual([]);
  });
});
