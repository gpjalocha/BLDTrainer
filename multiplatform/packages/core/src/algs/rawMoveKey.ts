/**
 * Port of the `RawMoveKey` enum in `BLDTrainer/Services/AlgDatabase.swift`.
 *
 * Canonicalises a sequence of executed outer-layer moves into the `rawMovesFormat` join key the
 * bundled blddb tables use:
 *   - same-face moves merge mod 4, INCLUDING across a commuting opposite-face move (`L R L'` ->
 *     `R`), and identity results drop out;
 *   - each maximal run of parallel (same-axis) moves is sorted alphabetically;
 *   - concatenated without spaces: `"RUR'U'"`, `"L2R'"`.
 *
 * This reduction must stay byte-identical to `Tools/blddb/convert_blddb.py`, which generated the
 * tables, or keys stop matching entirely.
 */

const AXIS_OF: Readonly<Record<string, number>> = {
  U: 0, D: 0, L: 1, R: 1, F: 2, B: 2,
};

export interface ReducedMove { face: string; amt: number }

export interface RawMoveKeyResult {
  key: string;
  /**
   * Indices of moves that cancelled to identity — the "wrong move + its undo" pairs. The
   * reduced key still matches the clean alg after a corrected mistake, so without this a fixed
   * error would silently display as a perfect execution.
   */
  correctionIndices: Set<number>;
  /**
   * True when the execution likely contained a corrected mistake: cancelled moves, or three
   * identical quarter turns in a row (wanted U, did U', corrected the long way). The triple case
   * sets no indices — it cannot be localised, and some blinders execute R3 deliberately for R'.
   */
  hadCorrections: boolean;
  /**
   * The reduced moves in EXECUTION order, before the parallel-run sort that produces `key`.
   * The setup-conjugate detection needs the real first/last executed tokens, which the sorted
   * key may reorder.
   */
  reduced: ReducedMove[];
}

function amountOf(move: string): number {
  return move.endsWith("'") ? 3 : move.endsWith('2') ? 2 : 1;
}

export function moveToken(m: ReducedMove): string {
  return m.face + (m.amt === 2 ? '2' : m.amt === 3 ? "'" : '');
}

export function invertedToken(m: ReducedMove): string {
  return moveToken({ face: m.face, amt: (4 - m.amt) % 4 });
}

/**
 * Sorts each maximal run of parallel moves alphabetically and concatenates — the final
 * canonicalisation step, shared with the setup-conjugate middle-key lookup.
 */
export function serializeKey(moves: readonly ReducedMove[]): string {
  const sorted: ReducedMove[] = [];
  let i = 0;
  while (i < moves.length) {
    let j = i;
    while (j < moves.length && AXIS_OF[moves[j]!.face] === AXIS_OF[moves[i]!.face]) j++;
    sorted.push(...moves.slice(i, j).sort((a, b) => (a.face < b.face ? -1 : a.face > b.face ? 1 : 0)));
    i = j;
  }
  return sorted.map(moveToken).join('');
}

export function canonicalRawMoveKey(moves: readonly string[]): RawMoveKeyResult {
  const corrections = new Set<number>();
  let tripleRun = false;
  for (let i = 0; i + 2 < moves.length; i++) {
    if (moves[i] === moves[i + 1] && moves[i] === moves[i + 2]) { tripleRun = true; break; }
  }
  // An adjacent inverse pair (R R'): the greedy merge below can absorb one without ever
  // cancelling to zero (`R R R'` merges as R2 + R' -> R), so scan for it directly. No reduced
  // alg ever expands to an adjacent inverse pair — that would be a wasted move.
  for (let i = 0; i + 1 < moves.length; i++) {
    if (moves[i]![0] === moves[i + 1]![0]
        && (amountOf(moves[i]!) + amountOf(moves[i + 1]!)) % 4 === 0) {
      corrections.add(i);
      corrections.add(i + 1);
    }
  }

  const stack: { face: string; amt: number; indices: number[] }[] = [];
  moves.forEach((m, idx) => {
    const face = m[0];
    if (face === undefined) return;
    const axis = AXIS_OF[face];
    if (axis === undefined) return;
    const amt = amountOf(m);
    let merged = false;
    for (let i = stack.length - 1; i >= 0 && AXIS_OF[stack[i]!.face] === axis; i--) {
      if (stack[i]!.face !== face) continue;
      const sum = (stack[i]!.amt + amt) % 4;
      if (sum === 0) {
        for (const k of stack[i]!.indices) corrections.add(k);
        corrections.add(idx);
        stack.splice(i, 1);
      } else {
        stack[i]!.amt = sum;
        stack[i]!.indices.push(idx);
      }
      merged = true;
      break;
    }
    if (!merged) stack.push({ face, amt, indices: [idx] });
  });

  const reduced: ReducedMove[] = stack.map((s) => ({ face: s.face, amt: s.amt }));
  return {
    key: serializeKey(reduced),
    correctionIndices: corrections,
    hadCorrections: tripleRun || corrections.size > 0,
    reduced,
  };
}

// MARK: - Whole-cube rotation orbit

export type FaceMap = Record<string, string>;

export interface OrbitEntry {
  /**
   * The face relabelling written moves pick up when the cube is held in this orientation: an
   * alg executed after a regrip reports `map`-relabelled faces.
   */
  map: FaceMap;
  /** A shortest rotation sequence performing that regrip (BFS guarantees at most 2 tokens). */
  tokens: string[];
}

export function inverseMap(map: FaceMap): FaceMap {
  const inv: FaceMap = {};
  for (const [k, v] of Object.entries(map)) inv[v] = k;
  return inv;
}

function compose(a: FaceMap, b: FaceMap): FaceMap {
  const out: FaceMap = {};
  for (const [k, v] of Object.entries(a)) out[k] = b[v]!;
  return out;
}

/** All 24 cube orientations, identity first. */
export const ROTATION_ORBIT: readonly OrbitEntry[] = (() => {
  const x: FaceMap = { F: 'U', U: 'B', B: 'D', D: 'F', R: 'R', L: 'L' };
  const y: FaceMap = { F: 'L', L: 'B', B: 'R', R: 'F', U: 'U', D: 'D' };
  const z: FaceMap = { U: 'R', R: 'D', D: 'L', L: 'U', F: 'F', B: 'B' };
  const identity: FaceMap = { U: 'U', D: 'D', L: 'L', R: 'R', F: 'F', B: 'B' };
  const signature = (m: FaceMap) => [...'URFDLB'].map((f) => m[f]!).join('');
  const generators: { token: string; map: FaceMap }[] = [
    { token: 'x', map: x }, { token: 'y', map: y }, { token: 'z', map: z },
    { token: "x'", map: inverseMap(x) }, { token: "y'", map: inverseMap(y) },
    { token: "z'", map: inverseMap(z) },
    { token: 'x2', map: compose(x, x) }, { token: 'y2', map: compose(y, y) },
    { token: 'z2', map: compose(z, z) },
  ];
  const seen = new Set<string>();
  const order: OrbitEntry[] = [];
  const frontier: OrbitEntry[] = [{ map: identity, tokens: [] }];
  while (frontier.length) {
    const entry = frontier.shift()!;
    const sig = signature(entry.map);
    if (seen.has(sig)) continue;
    seen.add(sig);
    order.push(entry);
    for (const g of generators) {
      frontier.push({ map: compose(entry.map, g.map), tokens: [...entry.tokens, g.token] });
    }
  }
  return order;
})();

/**
 * Relabels a canonical key's faces through a rotation map and re-sorts the parallel runs.
 * Amounts are unchanged — rotations preserve handedness.
 */
export function remapKey(key: string, map: FaceMap): string {
  const moves: ReducedMove[] = [];
  let i = 0;
  while (i < key.length) {
    const face = map[key[i]!];
    if (face === undefined) return key; // malformed — give up
    i++;
    let amt = 1;
    if (key[i] === '2') { amt = 2; i++; } else if (key[i] === "'") { amt = 3; i++; }
    moves.push({ face, amt });
  }
  return serializeKey(moves);
}

/** A rawKey's tokens: `"L2R'U"` -> `["L2", "R'", "U"]`. */
export function movesFromRawKey(key: string): string[] {
  const out: string[] = [];
  let i = 0;
  while (i < key.length) {
    let move = key[i]!;
    i++;
    if (key[i] === '2' || key[i] === "'") { move += key[i]; i++; }
    out.push(move);
  }
  return out;
}
