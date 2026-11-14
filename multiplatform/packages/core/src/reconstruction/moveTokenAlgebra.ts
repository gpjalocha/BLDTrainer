/**
 * Port of `BLDTrainer/Models/MoveTokenAlgebra.swift` — same-axis layer arithmetic and
 * center-drift bookkeeping for single move tokens (outer faces, slices M/E/S, wides
 * r/l/u/d/f/b, rotations x/y/z).
 *
 * Built directly on `cubeRenderModel`'s move definitions, so the algebra can never disagree
 * with the 3D player's geometry.
 *
 * This powers the seam-cancellation display in the reconstruction: the analyzer cancels OUTER
 * moves at an alg seam (they are what the hardware reports), but a published alg's edge token
 * can be a slice or a wide — removing the cancelled moves from the display then needs real
 * layer algebra (`M · R' = r'`, `R · l' = x`, `S' · B F' = z'`), plus a face relabel when the
 * alg's own slices drifted the hardware frame away from the notation frame. Same-face merging
 * alone appended bogus tokens the hands never turned, which also broke the player's
 * token-to-timestamp mapping for those rows.
 */

import {
  ALL_BASES, applyRenderSequence, moveDef, parseToken, renderStatesEqual, rotateQuarterCW,
  solvedRenderState, type Axis, type Vec3,
} from './cubeRenderModel';

/**
 * A token reduced to its axis plus the quarter turns (mod 4, measured in the axis-POSITIVE
 * direction: R / U / F) of its three layers, ordered [positive outer, middle, negative outer].
 *
 * All layers on one axis commute, so two same-axis tokens compose by adding these vectors.
 */
export interface AlgebraToken {
  readonly axis: Axis;
  /** 3 entries, each 0..3. */
  readonly vec: readonly [number, number, number];
}

/** Layer coordinates along the axis, in `vec` order. */
const LAYER_COORDS = [1, 0, -1] as const;

export function parseAlgebraToken(token: string): AlgebraToken | null {
  const t = parseToken(token);
  if (!t) return null;
  const def = moveDef(t.base);
  if (!def) return null;
  const q = (((def.sign * t.amount) % 4) + 4) % 4;
  return {
    axis: def.axis,
    vec: [
      def.inLayer(LAYER_COORDS[0]) ? q : 0,
      def.inLayer(LAYER_COORDS[1]) ? q : 0,
      def.inLayer(LAYER_COORDS[2]) ? q : 0,
    ],
  };
}

function tokenKey(t: AlgebraToken): number {
  return ((t.axis * 4 + t.vec[0]) * 4 + t.vec[1]) * 4 + t.vec[2];
}

/** (axis, vec) -> the unique single token producing it, over every base x {1, 2, 3}. */
const SINGLE_TOKENS: ReadonlyMap<number, string> = (() => {
  const out = new Map<number, string>();
  for (const base of ALL_BASES) {
    for (const suffix of ['', '2', "'"]) {
      const name = base + suffix;
      const t = parseAlgebraToken(name);
      if (t) out.set(tokenKey(t), name);
    }
  }
  return out;
})();

export type Combined =
  | { kind: 'identity' }
  | { kind: 'single'; token: string };

/**
 * `a` then `b` as one token, when both parse to the SAME axis and their layer sum is
 * expressible as a single token (or as nothing at all).
 *
 * Returns null for different axes, unparseable input, or a sum needing more than one token.
 */
export function combine(a: string, b: string): Combined | null {
  const ta = parseAlgebraToken(a);
  const tb = parseAlgebraToken(b);
  if (!ta || !tb || ta.axis !== tb.axis) return null;
  const sum: [number, number, number] = [
    (ta.vec[0] + tb.vec[0]) % 4,
    (ta.vec[1] + tb.vec[1]) % 4,
    (ta.vec[2] + tb.vec[2]) % 4,
  ];
  if (sum[0] === 0 && sum[1] === 0 && sum[2] === 0) return { kind: 'identity' };
  const token = SINGLE_TOKENS.get(tokenKey({ axis: ta.axis, vec: sum }));
  return token === undefined ? null : { kind: 'single', token };
}

export function isRotation(token: string): boolean {
  const first = token[0];
  return first !== undefined && 'xyz'.includes(first);
}

// MARK: - Drift face map (notation face -> hardware face)

export type DriftFaceMap = Readonly<Record<string, string>>;

const FACE_CHARS = ['U', 'R', 'F', 'D', 'L', 'B'] as const;

export const IDENTITY_FACE_MAP: DriftFaceMap =
  Object.fromEntries(FACE_CHARS.map((f) => [f, f]));

const NORMAL_BY_FACE: Readonly<Record<string, Vec3>> = {
  U: [0, 1, 0], D: [0, -1, 0],
  R: [1, 0, 0], L: [-1, 0, 0],
  F: [0, 0, 1], B: [0, 0, -1],
};

function faceForNormal(n: Vec3): string | undefined {
  for (const [face, normal] of Object.entries(NORMAL_BY_FACE)) {
    if (normal[0] === n[0] && normal[1] === n[1] && normal[2] === n[2]) return face;
  }
  return undefined;
}

/**
 * Where each face's CONTENT lands after one clockwise quarter rotation about `axis` — the
 * geometric source of truth being `rotateQuarterCW`.
 */
function quarterContentMap(axis: Axis): DriftFaceMap {
  const out: Record<string, string> = {};
  for (const [face, normal] of Object.entries(NORMAL_BY_FACE)) {
    out[face] = faceForNormal(rotateQuarterCW(normal, axis)) ?? face;
  }
  return out;
}

/** `outer ∘ inner` — apply `inner` first. */
function composeFaceMaps(outer: DriftFaceMap, inner: DriftFaceMap): DriftFaceMap {
  const out: Record<string, string> = {};
  for (const f of FACE_CHARS) out[f] = outer[inner[f] ?? f] ?? f;
  return out;
}

/** All drift maps are permutations of the 6 faces. */
export function invertedFaceMap(map: DriftFaceMap): DriftFaceMap {
  const out: Record<string, string> = {};
  for (const [from, to] of Object.entries(map)) out[to] = from;
  return out;
}

/**
 * After `tokens`, the core (center spider) has rotated by every slice/wide/rotation quarter in
 * the sequence: turning the face the NOTATION calls `f` is reported by the hardware as face
 * `map[f]`.
 *
 * A token's drift is its MIDDLE-layer component — the centers ride the middle slice — so an
 * outer-only sequence maps to the identity.
 */
export function driftFaceMap(tokens: readonly string[]): DriftFaceMap {
  let map = IDENTITY_FACE_MAP;
  for (const tok of tokens) {
    const t = parseAlgebraToken(tok);
    if (!t) continue;
    const m = t.vec[1];
    if (m === 0) continue;
    const step = quarterContentMap(t.axis);
    let d = IDENTITY_FACE_MAP;
    // The token's own drift is the content map applied -m times.
    for (let i = 0; i < (4 - m) % 4; i++) d = composeFaceMaps(d, step);
    // Later tokens sit innermost: phi(f) = phi_prev(phi_token(f)).
    map = composeFaceMaps(map, d);
  }
  return map;
}

/**
 * An OUTER move token with its face substituted through `map`. Rotations preserve handedness,
 * so the power carries over unchanged; an unknown face passes through untouched.
 */
export function relabel(move: string, map: DriftFaceMap): string {
  const f = move[0];
  if (f === undefined) return move;
  const g = map[f];
  return g === undefined ? move : g + move.slice(1);
}

// MARK: - Seam merging (display)

/**
 * `tokens <- tokens · move`: merge into the last token when the algebra allows (a same-axis
 * layer sum that reads as one token — `M · R' = r'`; an exact cancel removes it), else append.
 */
export function mergeIntoEnd(tokens: string[], move: string): void {
  const last = tokens[tokens.length - 1];
  const c = last === undefined ? null : combine(last, move);
  if (c === null) { tokens.push(move); return; }
  if (c.kind === 'identity') tokens.pop();
  else tokens[tokens.length - 1] = c.token;
}

/** `tokens <- move · tokens`: the same, into the first token. */
export function mergeIntoFront(tokens: string[], move: string): void {
  const first = tokens[0];
  const c = first === undefined ? null : combine(move, first);
  if (c === null) { tokens.unshift(move); return; }
  if (c.kind === 'identity') tokens.shift();
  else tokens[0] = c.token;
}

/** Inverse of one outer move token. */
function invertToken(move: string): string {
  if (move.endsWith("'")) return move.slice(0, -1);
  if (move.endsWith('2')) return move;
  return `${move}'`;
}

/**
 * A matched published alg's tokens with the analyzer's seam cancellations applied — only what
 * the hands actually turned at this row.
 *
 * `leadingCancel`/`trailingCancel` are the analyzer's cancel parts: outer moves in the
 * HARDWARE frame that the split appended to this alg (trailing) or prepended inverted to it
 * (leading). Removing the trailing cancel first relabels each move back into the notation
 * frame through the alg's own accumulated drift — after `R U S`, the hardware's `U'` is the
 * notation's `R'`. The leading cancel sits BEFORE the alg, where the two frames coincide.
 */
export function applySeams(options: {
  displayAlg: string;
  leadingCancel: readonly string[];
  applyLeading: boolean;
  trailingCancel: readonly string[];
  applyTrailing: boolean;
}): string[] {
  const { displayAlg, leadingCancel, applyLeading, trailingCancel, applyTrailing } = options;
  const tokens = displayAlg.split(' ').filter((t) => t.length > 0);
  if (applyTrailing && trailingCancel.length) {
    const toNotation = invertedFaceMap(driftFaceMap(tokens));
    for (const m of [...trailingCancel].reverse()) {
      mergeIntoEnd(tokens, relabel(invertToken(m), toNotation));
    }
  }
  if (applyLeading && leadingCancel.length) {
    for (const m of [...leadingCancel].reverse()) mergeIntoFront(tokens, m);
  }
  return tokens;
}

/**
 * Cross-seam residue: after both sides of one cancelled seam were merged, the first alg's last
 * token and the next alg's first token can still be two halves of ONE physical move
 * (`… r'` + `x …` = a single `L'`) or a pure regrip pair (`… z'` + `z …` = nothing at all).
 *
 * Combine them ONLY when a whole-cube rotation is involved — a rotation is zero physical
 * moves, pure frame bookkeeping. Two plain content tokens stay separate: they were two real
 * hand moves, and merging them would cancel more than the analyzer found. A combined content
 * token lands on the non-rotation side, so each row's tokens keep covering that row's raw
 * events. Returns null when there is nothing to combine.
 *
 * `tailSkip`/`headSkip` let the residue tokens sit BEHIND re-inserted corrected-mistake moves
 * (a row rendered as `[R'] [R] x U' …` — the taken-back pair the user turned before starting
 * the alg): the two boundary tokens are then `tail[count-1-tailSkip]` and `head[headSkip]`.
 * Crossing is allowed only when the skipped tokens compose to IDENTITY, which is exactly what
 * a taken-back mistake is — the merged token then reproduces the same state at the same
 * physical move count wherever in the pair it is drawn. Without this, a mistake at the start
 * of an alg left the whole seam uncombined and the bookkeeping rotations showed raw.
 */
export function combineSeamResidue(
  tail: readonly string[],
  head: readonly string[],
  tailSkip = 0,
  headSkip = 0,
): { tail: string[]; head: string[] } | null {
  const ti = tail.length - 1 - tailSkip;
  const hi = headSkip;
  if (ti < 0 || hi >= head.length) return null;
  if (!isIdentity([...tail.slice(tail.length - tailSkip), ...head.slice(0, headSkip)])) {
    return null;
  }
  const ta = tail[ti]!;
  const hb = head[hi]!;
  if (!isRotation(ta) && !isRotation(hb)) return null;
  const c = combine(ta, hb);
  if (c === null) return null;

  const newTail = tail.slice();
  const newHead = head.slice();
  if (c.kind === 'identity') {
    newTail.splice(ti, 1);
    newHead.splice(hi, 1);
  } else if (isRotation(ta) && !isRotation(hb)) {
    newTail.splice(ti, 1);
    newHead[hi] = c.token;
  } else {
    newTail[ti] = c.token;
    newHead.splice(hi, 1);
  }
  return { tail: newTail, head: newHead };
}

/** Does this token sequence do nothing at all to the cube? An empty sequence does. */
export function isIdentity(tokens: readonly string[]): boolean {
  if (!tokens.length) return true;
  const solved = solvedRenderState();
  return renderStatesEqual(applyRenderSequence(solved, tokens), solved);
}
