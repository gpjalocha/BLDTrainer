/**
 * Port of `BLDTrainer/Models/SolveMistakeDetector.swift` — WHAT was inserted, from the DNF
 * residual alone.
 *
 * Detects a plausible extra move sequence (at most 2 moves HTM, slices and wides included)
 * accidentally inserted somewhere inside an otherwise-correct blindfolded solve, given nothing
 * but the residual cube state.
 *
 * ## The physical table and the orbit column
 * Every candidate over {U,R,F,D,L,B,M,E,S} x {1,',2} — all singles and pairs, so wide moves
 * arise for free as outer+slice pairs (r = R M', u = U E', f = F S) — is stored by its
 * PHYSICAL state: corners, edges, AND the raw 6-center permutation it performs, the ORBIT
 * column. Outer-only sequences carry the identity orbit; every slice-involving sequence moves
 * centers.
 *
 * The tracked `CubeState` has no centers: the hardware reports a slice as its outer-layer
 * compensation (M as `R L'`). Each slice's physical state is self-derived at build time as
 * tracked x (the unique corner-cleaning rotation) — unique because the rotation group acts
 * faithfully on corners — and that rotation IS the baked one, so its center permutation is the
 * slice's true orbit. No hand-written slice tables to get a direction wrong.
 *
 * ## The drift model
 * A center-shifting mistake X physically rotates the core relative to the solver's hands (an E2
 * spins it y2), and a blindfolded solver keeps executing the rest of the solution B in the HAND
 * frame — so the cube reports the whole tail relabeled through that rotation. The residual is
 * therefore `B⁻¹ · Xphysical · B · drift`: the mistake's physical form conjugated by the tail,
 * times a leftover frame-drift rotation — NOT a conjugate of X's tracked compensation form.
 * Composing the residual with the rotation r that undoes the drift exposes X's cycle structure,
 * and r's center permutation is X's orbit; r = identity covers outer-only mistakes.
 *
 * ## Matching passes
 * 1. EXACT — a full-state hit (pieces + orbit) in some regrip names the exact sequence: "M",
 *    not "one of M/E/S". Sound when the mistake happened at, or conjugates cleanly to, the end
 *    of the solve.
 * 2. STRUCTURAL — mid-solve, conjugation relabels pieces but preserves cycle structure: match
 *    the conjugation-invariant signature within the orbit bucket, for every regrip. Tiered,
 *    most reliable first: (a) corner-solving regrips, i.e. pure slices, whose corners stay an
 *    exact rotation; (b) the identity regrip, i.e. outer-only mistakes; (c) any other regrip —
 *    slice+face and wide mistakes, whose corners are conjugated and so cannot confirm it.
 *    Deep mid-solve the matching orbit can differ from the physical one, so the hint stays
 *    phrased as "possible".
 */

import { CubeState, MOVES } from '../cube/CubeState';

// MARK: - Extended cube model (corners + edges + centers)

/**
 * Corners + edges (the tracked frame, same layout as `CubeState`) plus a 6-center permutation
 * (U=0, R=1, F=2, D=3, L=4, B=5) so slices, wides and rotations can be modelled by their true
 * effect. The tracker never sees `centers`; they are the table's orbit column.
 */
export interface RegripCube {
  cp: number[];
  co: number[];
  ep: number[];
  eo: number[];
  centers: number[];
}

const IDENTITY_CENTERS = [0, 1, 2, 3, 4, 5];

export function identityRegrip(): RegripCube {
  return {
    cp: [0, 1, 2, 3, 4, 5, 6, 7],
    co: new Array<number>(8).fill(0),
    ep: [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11],
    eo: new Array<number>(12).fill(0),
    centers: IDENTITY_CENTERS.slice(),
  };
}

function cornersSolved(s: RegripCube): boolean {
  for (let i = 0; i < 8; i++) if (s.cp[i] !== i || s.co[i] !== 0) return false;
  return true;
}

function isIdentityCube(s: RegripCube): boolean {
  return cornersSolved(s)
    && s.ep.every((v, i) => v === i) && s.eo.every((v) => v === 0)
    && s.centers.every((v, i) => v === i);
}

/** A whole-cube move or rotation as pull-back deltas: `new[to] = old[from]`, plus orientation. */
interface Delta {
  cp: number[];
  co: number[];
  ep: number[];
  eo: number[];
  ct: number[];
}

function applyDelta(d: Delta, s: RegripCube): RegripCube {
  const r = identityRegrip();
  for (let to = 0; to < 8; to++) {
    r.cp[to] = s.cp[d.cp[to]!]!;
    r.co[to] = (s.co[d.cp[to]!]! + d.co[to]!) % 3;
  }
  for (let to = 0; to < 12; to++) {
    r.ep[to] = s.ep[d.ep[to]!]!;
    r.eo[to] = (s.eo[d.ep[to]!]! + d.eo[to]!) % 2;
  }
  for (let to = 0; to < 6; to++) r.centers[to] = s.centers[d.ct[to]!]!;
  return r;
}

/** Compose two states: `a` performed first, then `b` (i.e. b after a). */
export function multiplyRegrip(a: RegripCube, b: RegripCube): RegripCube {
  const r = identityRegrip();
  for (let i = 0; i < 8; i++) {
    r.cp[i] = a.cp[b.cp[i]!]!;
    r.co[i] = (a.co[b.cp[i]!]! + b.co[i]!) % 3;
  }
  for (let i = 0; i < 12; i++) {
    r.ep[i] = a.ep[b.ep[i]!]!;
    r.eo[i] = (a.eo[b.ep[i]!]! + b.eo[i]!) % 2;
  }
  for (let i = 0; i < 6; i++) r.centers[i] = a.centers[b.centers[i]!]!;
  return r;
}

// MARK: - Base moves and rotation generators

/** Outer face moves reuse `CubeState`'s tables and leave the centers fixed. */
function outerDelta(face: number): Delta {
  const m = MOVES[face]!;
  return { cp: [...m.cp], co: [...m.co], ep: [...m.ep], eo: [...m.eo], ct: IDENTITY_CENTERS.slice() };
}

/** Whole-cube rotation x (follows R: U->F->D->B). */
const ROT_X_DELTA: Delta = {
  cp: [3, 2, 6, 7, 0, 1, 5, 4],
  co: [2, 1, 2, 1, 1, 2, 1, 2],
  ep: [11, 3, 10, 7, 8, 1, 9, 5, 0, 2, 6, 4],
  eo: [0, 1, 0, 1, 0, 1, 0, 1, 0, 0, 0, 0],
  ct: [5, 1, 0, 2, 4, 3],
};

/** Whole-cube rotation y (follows U: F->L->B->R). */
const ROT_Y_DELTA: Delta = {
  cp: [3, 0, 1, 2, 7, 4, 5, 6],
  co: [0, 0, 0, 0, 0, 0, 0, 0],
  ep: [3, 0, 1, 2, 7, 4, 5, 6, 11, 8, 9, 10],
  eo: [0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1],
  ct: [0, 5, 1, 3, 2, 4],
};

const FACE_INDEX: Readonly<Record<string, number>> = { U: 0, R: 1, F: 2, D: 3, L: 4, B: 5 };

export function applyMoveTokens(tokens: readonly string[], start: RegripCube): RegripCube {
  let s = start;
  for (const t of tokens) {
    const face = FACE_INDEX[t[0] ?? ''];
    if (face === undefined) continue;
    const times = t.endsWith('2') ? 2 : t.endsWith("'") ? 3 : 1;
    const d = outerDelta(face);
    for (let i = 0; i < times; i++) s = applyDelta(d, s);
  }
  return s;
}

function stateKey(s: RegripCube): string {
  return `${s.cp.join('')}|${s.co.join('')}|${s.ep.join('')}|${s.eo.join('')}|${s.centers.join('')}`;
}

/** The 24 whole-cube rotations, generated by composing x and y from the identity. */
export const ROTATIONS: readonly RegripCube[] = (() => {
  const x = applyDelta(ROT_X_DELTA, identityRegrip());
  const y = applyDelta(ROT_Y_DELTA, identityRegrip());
  const seen = new Map<string, RegripCube>();
  const frontier: RegripCube[] = [identityRegrip()];
  while (frontier.length) {
    const s = frontier.pop()!;
    const k = stateKey(s);
    if (seen.has(k)) continue;
    seen.set(k, s);
    frontier.push(multiplyRegrip(s, x));
    frontier.push(multiplyRegrip(s, y));
  }
  return [...seen.values()];
})();

const IDENTITY_KEY = stateKey(identityRegrip());

// MARK: - Cycle extraction and signature

export type Cycle = readonly [length: number, orientationSum: number];

function perms(perm: readonly number[], ori: readonly number[], mod: number): Cycle[] {
  const seen = new Array<boolean>(perm.length).fill(false);
  const out: Cycle[] = [];
  for (let start = 0; start < perm.length; start++) {
    if (seen[start]) continue;
    let len = 0;
    let twist = 0;
    let i = start;
    do {
      seen[i] = true;
      len++;
      twist += ori[i]!;
      i = perm[i]!;
    } while (i !== start);
    twist %= mod;
    if (len > 1 || twist !== 0) out.push([len, twist]);
  }
  return out.sort((a, b) => (a[0] !== b[0] ? a[0] - b[0] : a[1] - b[1]));
}

export function cornerCycles(cp: readonly number[], co: readonly number[]): Cycle[] {
  return perms(cp, co, 3);
}

export function edgeCycles(ep: readonly number[], eo: readonly number[]): Cycle[] {
  return perms(ep, eo, 2);
}

export function centerCycles(ct: readonly number[]): Cycle[] {
  return perms(ct, new Array<number>(6).fill(0), 1);
}

/** Conjugation-invariant key of a tracked state: its corner and edge cycle structure. */
export function signature(
  cp: readonly number[], co: readonly number[],
  ep: readonly number[], eo: readonly number[],
): string {
  const c = cornerCycles(cp, co).map(([l, t]) => `(${l},${t})`).join('');
  const e = edgeCycles(ep, eo).map(([l, t]) => `(${l},${t})`).join('');
  return `C${c}E${e}`;
}

export interface Regripped {
  /** Corner cycles as (length, twistSum mod 3), edge cycles as (length, flipSum mod 2). */
  readonly cornerCycles: Cycle[];
  readonly edgeCycles: Cycle[];
  /** The center permutation the physical move performed — the orbit — as its cycles. */
  readonly orbitCycles: Cycle[];
  /** True if some regrip left the corners solved (the move is slice-like). */
  readonly cornersCleanable: boolean;
}

/**
 * Search the 24 regrips for one that leaves `observable`'s corners solved. The observable is a
 * tracked state (identity centers); the cleaning rotation's own center permutation is the
 * physical move's orbit. Falls back to the observable's own cycles when nothing cleans.
 */
export function regrip(observable: RegripCube): Regripped {
  for (const r of ROTATIONS) {
    const cand = multiplyRegrip(observable, r);
    if (cornersSolved(cand)) {
      return {
        cornerCycles: cornerCycles(cand.cp, cand.co),
        edgeCycles: edgeCycles(cand.ep, cand.eo),
        // r cleans the corners and the baked rotation was r, so the physical move's center
        // action equals r's center permutation.
        orbitCycles: centerCycles(r.centers),
        cornersCleanable: true,
      };
    }
  }
  return {
    cornerCycles: cornerCycles(observable.cp, observable.co),
    edgeCycles: edgeCycles(observable.ep, observable.eo),
    orbitCycles: [],
    cornersCleanable: false,
  };
}

/** The `(corners);(edges);(orbit)` notation for a regripped move, e.g. `(4)';(4)';(4)`. */
export function cycleNotation(r: Regripped): string {
  const fmt = (cs: readonly Cycle[]) =>
    cs.length ? cs.map(([l, t]) => (t === 0 ? `(${l})` : `(${l})'`)).join('') : '-';
  return `${fmt(r.cornerCycles)};${fmt(r.edgeCycles)};${fmt(r.orbitCycles)}`;
}

// MARK: - Physical move set

/**
 * One single move in the physical frame: its display name, the outer-move expansion the smart
 * cube reports for it (the compensation form, for slices), and its true physical state with
 * the orbit column filled in.
 */
export interface PhysicalToken {
  readonly name: string;
  readonly tracked: readonly string[];
  readonly state: RegripCube;
}

/**
 * The 27 single moves: {U,R,F,D,L,B,M,E,S} x {1,',2}.
 *
 * Each slice's physical state is derived as tracked-compensation x (the unique corner-cleaning
 * rotation): rotations act faithfully on corners, so exactly one rotation solves the tracked
 * form's corners, and it is the baked whole-cube rotation itself (M = R L' x') — its center
 * permutation is the slice's true orbit.
 */
export const PHYSICAL_TOKENS: readonly PhysicalToken[] = (() => {
  const out: PhysicalToken[] = [];
  for (const face of ['U', 'R', 'F', 'D', 'L', 'B']) {
    for (const s of ['', "'", '2']) {
      const mv = face + s;
      out.push({ name: mv, tracked: [mv], state: applyMoveTokens([mv], identityRegrip()) });
    }
  }
  const sliceTracked: readonly (readonly [string, readonly string[]])[] = [
    ['M', ['R', "L'"]], ["M'", ["R'", 'L']], ['M2', ['R2', 'L2']],
    ['E', ['U', "D'"]], ["E'", ["U'", 'D']], ['E2', ['U2', 'D2']],
    ['S', ["F'", 'B']], ["S'", ['F', "B'"]], ['S2', ['F2', 'B2']],
  ];
  for (const [name, tr] of sliceTracked) {
    const t = applyMoveTokens(tr, identityRegrip());
    const cleaner = ROTATIONS.find(
      (r) => stateKey(r) !== IDENTITY_KEY && cornersSolved(multiplyRegrip(t, r)));
    if (!cleaner) throw new Error(`no corner-cleaning rotation for slice ${name}`);
    out.push({ name, tracked: tr, state: multiplyRegrip(t, cleaner) });
  }
  return out;
})();

/**
 * The 18 wide moves as named outer+slice compositions. The pair loop regenerates the same
 * states; registering these by name just gives the merged table entry its friendly
 * single-token spelling.
 */
export const WIDE_TOKENS: readonly PhysicalToken[] = (() => {
  const pairs: readonly (readonly [string, string, string])[] = [
    ['r', 'R', "M'"], ["r'", "R'", 'M'], ['r2', 'R2', 'M2'],
    ['l', 'L', 'M'], ["l'", "L'", "M'"], ['l2', 'L2', 'M2'],
    ['u', 'U', "E'"], ["u'", "U'", 'E'], ['u2', 'U2', 'E2'],
    ['d', 'D', 'E'], ["d'", "D'", "E'"], ['d2', 'D2', 'E2'],
    ['f', 'F', 'S'], ["f'", "F'", "S'"], ['f2', 'F2', 'S2'],
    ['b', 'B', "S'"], ["b'", "B'", 'S'], ['b2', 'B2', 'S2'],
  ];
  const byName = new Map(PHYSICAL_TOKENS.map((t) => [t.name, t]));
  return pairs.map(([wide, a, b]) => {
    const ta = byName.get(a)!;
    const tb = byName.get(b)!;
    return {
      name: wide,
      tracked: [...ta.tracked, ...tb.tracked],
      state: multiplyRegrip(ta.state, tb.state),
    };
  });
})();

/** The observable (tracked, identity-centers) state a token sequence produces. */
export function observableState(outerMoves: readonly string[]): RegripCube {
  return applyMoveTokens(outerMoves, identityRegrip());
}

// MARK: - Human description of an entry's structure

function structureText(s: RegripCube): string {
  const c = cornerCycles(s.cp, s.co);
  const e = edgeCycles(s.ep, s.eo);
  const o = centerCycles(s.centers);
  const list = (cs: readonly Cycle[]) =>
    cs.length ? cs.map(([l]) => `${l}-cycle`).join(' + ') : 'none';

  if (!o.length) {
    if (c.length === 1 && e.length === 1 && c[0]![0] === e[0]![0]) {
      const word = c[0]![0] === 2 ? 'double turn' : 'quarter turn';
      return `${word} — a ${c[0]![0]}-cycle of corners and of edges`;
    }
    return `2-move sequence — corners ${list(c)}, edges ${list(e)}`;
  }
  if (!c.length) {
    const kind = e.every(([l]) => l === 2) ? 'slice double turn' : 'slice quarter turn';
    return `${kind} — corners untouched, edges ${list(e)}, centers shifted`;
  }
  return `wide turn / slice+face sequence — corners ${list(c)}, edges ${list(e)}, centers shifted`;
}

// MARK: - The precomputed table

export interface MistakeCandidate {
  /** All spellings producing this exact state (capped), e.g. ["M"] or ["M", "R L'"]. */
  readonly names: readonly string[];
  /** True if any spelling involves a slice or wide — the physical cube also shows shifted centers. */
  readonly involvesSliceOrWide: boolean;
  /** Human description of the entry's structure. */
  readonly structure: string;
}

export function candidateDisplay(c: MistakeCandidate): string {
  return c.names.join(' / ');
}

interface Table {
  entries: MistakeCandidate[];
  /** Exact physical state (pieces + orbit) -> entry index. */
  byState: Map<string, number>;
  /** Orbit column -> conjugation-invariant signature -> entry indices. */
  bySignatureInOrbit: Map<string, Map<string, number[]>>;
}

const MAX_NAMES_PER_ENTRY = 3;

function isSliceOrWideName(name: string): boolean {
  return name.split(' ').some((tok) => !'URFDLB'.includes(tok[0] ?? ''));
}

let tableCache: Table | null = null;

/**
 * Built on first use rather than at module load: it is ~780 state compositions, and a user who
 * never DNFs never pays for it.
 */
function getTable(): Table {
  if (tableCache) return tableCache;
  const t: Table = { entries: [], byState: new Map(), bySignatureInOrbit: new Map() };

  const register = (name: string, state: RegripCube, sliceOrWide: boolean): void => {
    if (isIdentityCube(state)) return;
    const key = stateKey(state);
    const isSingleToken = !name.includes(' ');
    const existing = t.byState.get(key);
    if (existing !== undefined) {
      const e = t.entries[existing]!;
      const firstOuterSpelling = !sliceOrWide && !e.names.some((n) => !isSliceOrWideName(n));
      if (e.names.length < MAX_NAMES_PER_ENTRY && !e.names.includes(name)
        && (isSingleToken || firstOuterSpelling)) {
        t.entries[existing] = {
          names: [...e.names, name],
          involvesSliceOrWide: e.involvesSliceOrWide || sliceOrWide,
          structure: e.structure,
        };
      }
      return;
    }
    t.byState.set(key, t.entries.length);
    t.entries.push({ names: [name], involvesSliceOrWide: sliceOrWide, structure: structureText(state) });
    const orbitKey = state.centers.join('');
    let byOrbit = t.bySignatureInOrbit.get(orbitKey);
    if (!byOrbit) {
      byOrbit = new Map();
      t.bySignatureInOrbit.set(orbitKey, byOrbit);
    }
    const sig = signature(state.cp, state.co, state.ep, state.eo);
    const list = byOrbit.get(sig);
    if (list) list.push(t.entries.length - 1);
    else byOrbit.set(sig, [t.entries.length - 1]);
  };

  /**
   * Register a sequence by its physical state only. No tracked-compensation aliases: under the
   * drift model a mid-solve slice residual never resembles the compensation form (the reported
   * tail is relabeled by the drift), so those aliases matched nothing physical and only added
   * display noise. End-of-solve compensation readings still surface via the exact pass, which
   * hits the physical outer entry (R L') alongside the slice entry (M).
   */
  const registerSequence = (name: string, tokens: readonly PhysicalToken[]): void => {
    const physical = tokens.slice(1).reduce(
      (acc, tok) => multiplyRegrip(acc, tok.state), tokens[0]!.state);
    register(name, physical, physical.centers.some((v, i) => v !== i));
  };

  for (const tok of PHYSICAL_TOKENS) registerSequence(tok.name, [tok]);
  for (const w of WIDE_TOKENS) registerSequence(w.name, [w]);
  for (const a of PHYSICAL_TOKENS) {
    for (const b of PHYSICAL_TOKENS) registerSequence(`${a.name} ${b.name}`, [a, b]);
  }
  tableCache = t;
  return t;
}

// MARK: - Public API

/**
 * Candidate extra sequences matching the residual DNF state. Empty when the state does not
 * look like "correct solve + one inserted sequence".
 */
export function candidateExtraMoves(residual: CubeState): MistakeCandidate[] {
  if (residual.isSolved) return [];
  const t = getTable();
  const base: RegripCube = {
    cp: [...residual.cp], co: [...residual.co],
    ep: [...residual.ep], eo: [...residual.eo],
    centers: IDENTITY_CENTERS.slice(),
  };

  // Pass 1 — exact orbit-mapped lookup. The tracked residual has identity centers, so
  // multiplying by r lands in orbit bucket r.centers automatically; a full-state hit names the
  // exact sequence. Non-identity orbits first, so the most specific structure headlines the
  // hint; the identity-orbit (no-regrip) hit, when present, is appended last.
  const exact: MistakeCandidate[] = [];
  for (const r of ROTATIONS) {
    if (stateKey(r) === IDENTITY_KEY) continue;
    const i = t.byState.get(stateKey(multiplyRegrip(base, r)));
    if (i !== undefined) exact.push(t.entries[i]!);
  }
  const baseHit = t.byState.get(stateKey(base));
  if (baseHit !== undefined) exact.push(t.entries[baseHit]!);
  if (exact.length) return exact;

  // Pass 2 — structural drift match, tiered by reliability.
  const tierSlice: MistakeCandidate[] = []; // (a) corner-solving regrips — pure slices
  const tierDrift: MistakeCandidate[] = []; // (c) other regrips — slice+face / wide mistakes
  const seenSlice = new Set<number>();
  const seenDrift = new Set<number>();
  for (const r of ROTATIONS) {
    if (stateKey(r) === IDENTITY_KEY) continue;
    const g = multiplyRegrip(base, r);
    const sig = signature(g.cp, g.co, g.ep, g.eo);
    const hits = t.bySignatureInOrbit.get(g.centers.join(''))?.get(sig) ?? [];
    if (cornersSolved(g)) {
      for (const i of hits) if (!seenSlice.has(i)) { seenSlice.add(i); tierSlice.push(t.entries[i]!); }
    } else {
      for (const i of hits) if (!seenDrift.has(i)) { seenDrift.add(i); tierDrift.push(t.entries[i]!); }
    }
  }
  // (b) identity regrip — outer-only mistakes, no drift.
  const sig = signature(base.cp, base.co, base.ep, base.eo);
  const tierOuter = (t.bySignatureInOrbit.get(IDENTITY_CENTERS.join(''))?.get(sig) ?? [])
    .map((i) => t.entries[i]!);

  if (tierSlice.length) {
    // A single-token slice hit is the simplest explanation — trust it exclusively, keeping
    // combo noise out. When only multi-token combos matched, hedge: a buried plain slice can
    // land on a wrong combo's shape, so append the alternatives.
    if (tierSlice.some((c) => c.names.some((n) => !n.includes(' ')))) return tierSlice;
    return [...tierSlice, ...tierOuter, ...tierDrift];
  }
  if (tierOuter.length) return tierOuter;
  return tierDrift;
}

/** Ready-to-display hint for the DNF screen, or null when nothing matches. */
export function hintText(residual: CubeState): string | null {
  const candidates = candidateExtraMoves(residual);
  const first = candidates[0];
  if (!first) return null;
  // Exact/orbit matches pin the sequence down; signature fallbacks cannot tell WHICH face was
  // turned (an extra U matches every quarter turn), so several spellings are listed.
  const seen = new Set<string>();
  const names: string[] = [];
  for (const n of candidates.flatMap((c) => c.names)) {
    if (seen.has(n)) continue;
    seen.add(n);
    names.push(n);
  }
  const examples = names.slice(0, 4).join(' / ');
  const more = names.length > 4 ? ` (or ${names.length - 4} more)` : '';
  let text = `Possible extra move: a ${first.structure}.\nLooks like: ${examples}${more}.`;
  if (candidates.some((c) => c.involvesSliceOrWide)) {
    text += '\nA slice/wide variant would also have shifted the centers.';
  }
  return text;
}
