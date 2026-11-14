/**
 * Port of `BLDTrainer/Models/ScrambleProgress.swift`.
 *
 * Pure, stateless comparison between a scramble (display tokens like "L2", "U'", "F") and the
 * quarter turns the user has physically performed. No cube, no BLE — just two string arrays.
 *
 * ## Axis-group model
 *
 * Faces on opposite ends of one axis (U/D, R/L, F/B) act on disjoint layers, so their turns
 * commute: the cube ends up identical whichever order they are done in. A maximal run of
 * consecutive same-axis tokens ("D2 U", "R L") is therefore a GROUP the user may execute in any
 * interleaving. Progress is tracked as net quarter turns per face mod 4, which is what lets
 * "R L" match when executed "L R", and lets an over-turned "D2" (four D quarters, net 0) fall
 * back to pending instead of producing a spurious "Fix: D2".
 */

export type ScrambleProgressStatus =
  /** In sync so far, nothing to fix, not finished. */
  | 'noFix'
  /** Diverged — `correctionMoves` must be performed to get back in sync. */
  | 'fix'
  /** Every token matched, nothing left over. */
  | 'scrambled';

export type ScrambleTokenState =
  /** Every quarter turn of this token has been physically performed. */
  | 'matched'
  /** A correct-direction prefix is done (one "L" of an "L2"). */
  | 'partial'
  /** Not reached yet, or unreachable because of an earlier divergence. */
  | 'pending';

export interface ScrambleProgress {
  status: ScrambleProgressStatus;
  tokenStates: ScrambleTokenState[];
  /** Leading tokens confirmed fully executed, in order. */
  matchedTokens: string[];
  /** Canonicalised moves needed to get back in sync. Empty unless `status === 'fix'`. */
  correctionMoves: string[];
}

/** Axis of a face letter: U/D -> 0, R/L -> 1, F/B -> 2 (-1 for anything unexpected). */
function axisOf(face: string): number {
  switch (face) {
    case 'U': case 'D': return 0;
    case 'R': case 'L': return 1;
    case 'F': case 'B': return 2;
    default: return -1;
  }
}

/** Target quarter turns a token represents: "" -> 1, "2" -> 2, "'" -> 3. */
function power(token: string): number {
  if (token.endsWith('2')) return 2;
  if (token.endsWith("'")) return 3;
  return 1;
}

type FaceClass = 'done' | 'pending' | 'partial' | 'wrong';

/**
 * Classifies a face's net quarter turns (mod 4) against its target for this group.
 * `pending` = not started but recoverable; `partial` = a valid halfway point of a double;
 * `wrong` = turned somewhere no prefix of the target can reach.
 */
function classify(net: number, target: number): FaceClass {
  const n = ((net % 4) + 4) % 4;
  if (target === 0) return n === 0 ? 'done' : 'wrong';
  if (target === 2) {
    if (n === 2) return 'done';
    if (n === 0) return 'pending';
    return 'partial'; // one quarter of the double, either direction
  }
  if (n === target) return 'done';
  if (n === 0) return 'pending';
  return 'wrong';
}

interface GroupToken { index: number; face: string; power: number }
interface Group { tokens: GroupToken[]; axis: number; targetByFace: Map<string, number> }

/** Splits the scramble into maximal runs of consecutive same-axis tokens. */
function buildGroups(scrambleMoves: readonly string[]): Group[] {
  const groups: Group[] = [];
  let i = 0;
  while (i < scrambleMoves.length) {
    const ax = axisOf(scrambleMoves[i]![0]!);
    const tokens: GroupToken[] = [];
    const targetByFace = new Map<string, number>();
    let j = i;
    while (j < scrambleMoves.length && axisOf(scrambleMoves[j]![0]!) === ax) {
      const token = scrambleMoves[j]!;
      const f = token[0]!;
      const p = power(token);
      tokens.push({ index: j, face: f, power: p });
      targetByFace.set(f, ((targetByFace.get(f) ?? 0) + p) % 4);
      j++;
    }
    groups.push({ tokens, axis: ax, targetByFace });
    i = j;
  }
  return groups;
}

/** Satisfied = every target face at its exact target, and no other face on the axis turned. */
function isSatisfied(net: Map<string, number>, group: Group): boolean {
  for (const [face, target] of group.targetByFace) {
    if (classify(net.get(face) ?? 0, target) !== 'done') return false;
  }
  for (const [face, n] of net) {
    if (!group.targetByFace.has(face) && classify(n, 0) !== 'done') return false;
  }
  return true;
}

function groupHasWrong(net: Map<string, number>, group: Group): boolean {
  for (const [face, n] of net) {
    if (classify(n, group.targetByFace.get(face) ?? 0) === 'wrong') return true;
  }
  return false;
}

export function evaluateScrambleProgress(
  scrambleMoves: readonly string[], cubeMoves: readonly string[],
): ScrambleProgress {
  const tokenStates: ScrambleTokenState[] = scrambleMoves.map(() => 'pending');
  const groups = buildGroups(scrambleMoves);
  let idx = 0;
  /** Index into `cubeMoves` from which everything is a stray to be undone. */
  let wrongStart: number | null = null;

  for (const group of groups) {
    const groupStart = idx;
    const net = new Map<string, number>();
    // Consume this group's same-axis moves, stopping the moment the group is satisfied so that
    // further same-axis turns fall out as strays instead of silently undoing correct progress.
    while (idx < cubeMoves.length && axisOf(cubeMoves[idx]![0]!) === group.axis) {
      const f = cubeMoves[idx]![0]!;
      net.set(f, ((net.get(f) ?? 0) + power(cubeMoves[idx]!)) % 4);
      idx++;
      if (isSatisfied(net, group)) break;
    }

    if (isSatisfied(net, group)) {
      for (const t of group.tokens) tokenStates[t.index] = 'matched';
      continue;
    }

    // Group not yet complete — reflect each token's per-face progress.
    for (const t of group.tokens) {
      const c = classify(net.get(t.face) ?? 0, t.power);
      tokenStates[t.index] = c === 'done' ? 'matched' : c === 'partial' ? 'partial' : 'pending';
    }

    const ranOut = idx === cubeMoves.length;
    if (groupHasWrong(net, group)) {
      // The consumed moves themselves contain a mistake — undo the whole group onward.
      wrongStart = groupStart;
    } else if (!ranOut) {
      // Clean partial progress, but the user moved to a different axis before finishing this
      // group — the correct partial turns stay; only the later strays need undoing.
      wrongStart = idx;
    } // else: clean partial at the frontier — nothing to fix yet.
    break;
  }

  // All groups satisfied but moves remain -> those trailing moves are strays.
  if (wrongStart === null && idx < cubeMoves.length) wrongStart = idx;

  const correctionMoves = wrongStart === null
    ? []
    : canonicalizedInverse(cubeMoves.slice(wrongStart));

  const matchedTokens: string[] = [];
  for (let i = 0; i < scrambleMoves.length && tokenStates[i] === 'matched'; i++) {
    matchedTokens.push(scrambleMoves[i]!);
  }

  let status: ScrambleProgressStatus;
  if (correctionMoves.length) status = 'fix';
  else if (tokenStates.every((s) => s === 'matched') && idx === cubeMoves.length) status = 'scrambled';
  else status = 'noFix';

  return { status, tokenStates, matchedTokens, correctionMoves };
}

/** Stable emission order for the commuting faces of one same-axis run. */
const FACE_ORDER: Readonly<Record<string, number>> = { U: 0, D: 1, R: 2, L: 3, F: 4, B: 5 };

function toMoveString(face: string, quarters: number): string {
  switch (((quarters % 4) + 4) % 4) {
    case 1: return face;
    case 2: return `${face}2`;
    case 3: return `${face}'`;
    default: return ''; // full cancellation, never emitted
  }
}

interface Atom { face: string; quarters: number }

/**
 * Reduces a sequence to minimal canonical notation, exploiting same-axis commutation: same-face
 * turns combine mod 4 EVEN WHEN separated by other same-axis turns, so `U D U D U` collapses to
 * `U D2` and `D2 U2 D2` to `U2`. Runs on different axes keep their relative order.
 */
function canonicalize(moves: readonly Atom[]): Atom[] {
  let atoms = moves.filter((m) => m.quarters % 4 !== 0);
  // Fixpoint: a run that fully cancels can bring two previously separated same-axis runs
  // together, so repeat until the sequence stops shrinking.
  for (;;) {
    const result: Atom[] = [];
    let i = 0;
    while (i < atoms.length) {
      const ax = axisOf(atoms[i]!.face);
      const perFace = new Map<string, number>();
      const seen: string[] = [];
      let j = i;
      while (j < atoms.length && axisOf(atoms[j]!.face) === ax) {
        const f = atoms[j]!.face;
        if (!perFace.has(f)) seen.push(f);
        perFace.set(f, ((perFace.get(f) ?? 0) + atoms[j]!.quarters) % 4);
        j++;
      }
      for (const face of seen.sort((a, b) => (FACE_ORDER[a] ?? 0) - (FACE_ORDER[b] ?? 0))) {
        const q = perFace.get(face) ?? 0;
        if (q % 4 !== 0) result.push({ face, quarters: q });
      }
      i = j;
    }
    if (result.length === atoms.length) return result;
    atoms = result;
  }
}

/**
 * Reduces a move sequence to minimal canonical notation in place (no inversion).
 *
 * Keeping the live `cubeMoves` array reduced is load-bearing: without it a self-corrected
 * mistake leaves residue that permanently desyncs the matcher. `D D` -> `D2`, `D D D'` -> `D`,
 * `U2 D U'` -> `U D`, `F2 U U' D` -> `F2 D`.
 */
export function reducedMoves(moves: readonly string[]): string[] {
  const atoms: Atom[] = [];
  for (const move of moves) {
    const face = move[0];
    if (face === undefined) continue;
    atoms.push({ face, quarters: power(move) });
  }
  return canonicalize(atoms).map((a) => toMoveString(a.face, a.quarters));
}

/**
 * Inverts each move, reverses the order (undo is most-recent-first), then reduces — so undoing
 * `L L U B B` reads `B2 U' L2`, and undoing the stray `U D U D U` reads `U D2`.
 */
export function canonicalizedInverse(moves: readonly string[]): string[] {
  const inverted: Atom[] = moves.slice().reverse().map((move) => ({
    face: move[0]!,
    quarters: (4 - power(move)) % 4,
  }));
  return canonicalize(inverted).map((a) => toMoveString(a.face, a.quarters));
}
