/**
 * Port of `BLDTrainer/Models/SolveMistakeLocalizer.swift` — WHERE in a recorded solve stream a
 * single outer-move slip happened, given the DNF residual.
 *
 * Complements `solveMistakeDetector`, which identifies WHAT was inserted from the residual
 * alone but cannot see position (and, for its structural pass, cannot even tell which face was
 * turned — every quarter turn shares one cycle signature).
 *
 * ## The math (backward conjugation walk)
 * Let the executed stream be m1..mn and E the tracked residual at DNF (scramble composed with
 * every executed move; identity would mean solved). If the stream is "a correct solve with
 * sequence X inserted at gap k", then with S_k the suffix transform the intended prefix
 * satisfies P = S_k⁻¹, so
 *
 *     E = S_k⁻¹ · X · S_k            extra executed moves — X IS moves k+1..k+j
 *     E = S_k⁻¹ · X⁻¹ · S_k          missing move — X was intended at gap k but skipped
 *     E = S_j⁻¹ · X⁻¹ · m_j · S_j    wrong move — executed m_j where X was intended
 *
 * (That conjugation is also why the residual's cycle ELEMENTS never match the mistake move's
 * own piece indices unless the slip was at the very end — the suffix relabels them.)
 *
 * Define D_k = S_k · E · S_k⁻¹. Then D_n = E and D_(k-1) = m_k · D_k · m_k⁻¹ — one cheap
 * incremental update per move walking backward — and each hypothesis becomes an O(1) exact
 * state-equality or hash-lookup test per gap. The full scan is O(n) state multiplications,
 * well under a millisecond for a real solve.
 *
 * ## Slice / wide slips (drift-adjusted ledgers)
 * A physical slice or wide never appears in the stream: the cube reports layer motion relative
 * to its core, so M arrives as the compensation events `R L'` (and r as just `L`), and every
 * move recorded AFTER the slip is relabeled through the drift rotation. The trailing drift
 * factor breaks the plain walk's fixed-candidate test, but it factors out analytically because
 * each candidate pins its rotation: with S̃ the RECORDED suffix after the compensation window
 * and W that window's product,
 *
 *     S̃ · (ρ·E) · S̃⁻¹  =  ρ · W          (at the slip gap)
 *
 * so one extra backward ledger per distinct drift rotation (at most 23), seeded with ρ·E and
 * walked with the same recurrence, turns every center-shifting candidate into the same O(1)
 * lookup against the fixed target ρ·comp. A hit is additionally GATED on a recorded window's
 * product equalling the candidate's compensation state, which anchors the position to real
 * recorded moves and is robust to event order and direction variants — hardware may deliver an
 * M2 as any interleaving of R/L quarter events, in either direction pair.
 *
 * ## Ambiguity
 * One physical slip can match at several adjacent positions (the insertion commutes with its
 * neighbours — an extra U slides freely past U'/D moves), and an extra X is always
 * re-expressible as a missing X⁻¹ at the two adjacent gaps. `localize` coalesces in a fixed
 * priority and reports ALL surviving positions: the spread IS the uncertainty.
 */

import { CubeState } from '../cube/CubeState';
import { PHYSICAL_TOKENS, ROTATIONS, WIDE_TOKENS, type PhysicalToken } from './solveMistakeDetector';
import type { StreamCorrection } from './solveAnalyzer';

export type LocalizationKind = 'extra' | 'missing' | 'wrong';

export interface Localization {
  readonly kind: LocalizationKind;
  /**
   * Indices into the solve move stream of the executed moves at fault (extra/wrong). Empty for
   * `missing` — there is no executed move to point at.
   */
  readonly highlightIndices: Set<number>;
  /** Ready-to-display position hint, e.g. "extra F' at move 43 of 118". */
  readonly summary: string;
  /**
   * The slip as concrete stream edits. Each entry is one ALTERNATIVE reading of the same
   * single slip (position smears across commuting neighbours, so `highlightIndices` is their
   * union): apply exactly one. Consumers try them in order and verify by replay.
   */
  readonly corrections: StreamCorrection[];
}

/** One window-anchored "extra" hit, from either the plain walk or a drift ledger. */
interface ExtraHit {
  index: number;
  length: number;
  name: string;
  tailRelabel: Readonly<Record<string, string>> | null;
}

// MARK: - Move tables

const ALL_18 = [
  'U', "U'", 'U2', 'R', "R'", 'R2', 'F', "F'", 'F2',
  'D', "D'", 'D2', 'L', "L'", 'L2', 'B', "B'", 'B2',
];

function stateOfToken(token: string): CubeState {
  const s = new CubeState();
  s.applyMoveString(token);
  return s;
}

function stateKey(s: CubeState): string {
  return `${s.cp.join('')}|${s.co.join('')}|${s.ep.join('')}|${s.eo.join('')}`;
}

const SINGLE_BY_STATE: ReadonlyMap<string, string> = (() => {
  const d = new Map<string, string>();
  for (const t of ALL_18) d.set(stateKey(stateOfToken(t)), t);
  return d;
})();

/**
 * 2-move sequences not already reachable as a single move (or the identity) — the MISSING
 * lookup's second tier, mirroring the detector's at-most-2-token candidate space.
 */
const PAIR_BY_STATE: ReadonlyMap<string, string> = (() => {
  const d = new Map<string, string>();
  for (const a of ALL_18) {
    for (const b of ALL_18) {
      const s = stateOfToken(a);
      s.applyMoveString(b);
      const key = stateKey(s);
      if (s.isSolved || SINGLE_BY_STATE.has(key) || d.has(key)) continue;
      d.set(key, `${a} ${b}`);
    }
  }
  return d;
})();

// MARK: - Physical-sequence drift tables

interface DriftCandidate {
  readonly name: string;
  /**
   * Quarter-turn events the compensation occupies in the recorded stream (M -> 2 for `R L'`;
   * M2 -> 4; r -> 1 for the lone `L`). On physical duplicates the SMALLEST spelling's count is
   * kept — the window gate's slack covers longer executions of the same physical sequence.
   */
  readonly window: number;
  /**
   * Expected product of that window, in the tracked frame. For a multi-token sequence this
   * accounts for the later tokens' compensation arriving relabeled through the earlier tokens'
   * drift: comp(a then b) = comp_a · (zeta_a · comp_b · zeta_a⁻¹).
   */
  readonly compensation: CubeState;
}

interface DriftGroup {
  /** The drift rotation's piece action — the ledger seed multiplier. */
  readonly seedRotation: CubeState;
  /** Ledger target state -> index into `candidates`. Unique within a group. */
  readonly byTarget: Map<string, number>;
  readonly candidates: DriftCandidate[];
  /**
   * Recorded face -> hands-frame face, undoing this drift's relabeling of the tail. Pure face
   * arithmetic from the group's centers map: a hands-frame turn of face f is recorded as
   * centers[f], so the undo is centers[f] -> f.
   */
  readonly undoRelabel: Readonly<Record<string, string>>;
}

const IDENTITY_CENTERS = [0, 1, 2, 3, 4, 5];
const SLOT_NAMES = ['U', 'R', 'F', 'D', 'L', 'B'];

/**
 * Every at-most-2-token physical sequence with a center shift — the same candidate space the
 * detector names hints from — grouped by total drift rotation. All built by COMPOSITION from
 * the detector's physical tokens, so there is one source of drift physics.
 *
 * Each candidate's target is `rho · comp`, where comp is its expected window product, built
 * recursively. NB an earlier form of the target, `rho⁻¹ · X · rho` with X the slip's physical
 * state, agreed with `rho · comp` for every SINGLE token — a slice's drift rotation shares its
 * axis, so rho² commutes with it — and only mixed-axis pairs exposed the difference. Do not
 * "simplify" back to a conjugated-X form without re-running the two-token combo tests.
 */
let driftGroupsCache: DriftGroup[] | null = null;

function getDriftGroups(): DriftGroup[] {
  if (driftGroupsCache) return driftGroupsCache;

  const composeCenters = (a: readonly number[], b: readonly number[]) =>
    IDENTITY_CENTERS.map((_, i) => a[b[i]!]!);

  const rotationPieces = (centers: readonly number[]): CubeState => {
    const r = ROTATIONS.find((rot) => rot.centers.every((v, i) => v === centers[i]))!;
    return new CubeState([...r.cp], [...r.co], [...r.ep], [...r.eo]);
  };

  /**
   * Quarter-turn event count of one token's compensation: net per-face turns mod 4 (the faces
   * of one compensation are parallel, so per-face nets are exact), 90/270 = 1 event, 180 = 2,
   * cancelled = 0 — a wide r's formal `R R' L` is physically the single event L.
   */
  const eventCount = (tracked: readonly string[]): number => {
    const net = new Map<string, number>();
    for (const t of tracked) {
      const amt = t.endsWith('2') ? 2 : t.endsWith("'") ? 3 : 1;
      net.set(t[0]!, (net.get(t[0]!) ?? 0) + amt);
    }
    let total = 0;
    for (const v of net.values()) total += [0, 1, 2, 1][v % 4]!;
    return total;
  };

  const trackedState = (tok: PhysicalToken): CubeState => {
    const s = new CubeState();
    for (const m of tok.tracked) s.applyMoveString(m);
    return s;
  };

  interface Raw { name: string; comp: CubeState; centers: number[]; window: number }
  const raws: Raw[] = [];
  const singles = PHYSICAL_TOKENS;
  // Singles first — their names and event counts win on physical duplicates ("M2" over "M M",
  // a wide r's 1-event window over the 3-event "R M'" execution).
  for (const tok of [...singles, ...WIDE_TOKENS]) {
    raws.push({
      name: tok.name,
      comp: trackedState(tok),
      centers: [...tok.state.centers],
      window: eventCount(tok.tracked),
    });
  }
  for (const a of singles) {
    const compA = trackedState(a);
    const zetaA = a.state.centers.every((v, i) => v === i)
      ? null : rotationPieces(a.state.centers);
    for (const b of singles) {
      const compB = trackedState(b);
      const relabeledB = zetaA ? zetaA.applying(compB).applying(zetaA.inverse) : compB;
      raws.push({
        name: `${a.name} ${b.name}`,
        comp: compA.applying(relabeledB),
        centers: composeCenters(a.state.centers, b.state.centers),
        window: eventCount(a.tracked) + eventCount(b.tracked),
      });
    }
  }

  interface Group {
    rotation: CubeState;
    byTarget: Map<string, number>;
    candidates: DriftCandidate[];
    centers: number[];
  }
  const groups = new Map<string, Group>();
  const seen = new Map<string, { centersKey: string; index: number }>();

  for (const raw of raws) {
    if (raw.centers.every((v, i) => v === i)) continue; // outer-equivalent: the main walk's job
    if (raw.comp.isSolved) continue; // a pure regrip is not a mistake
    const centersKey = raw.centers.join('');
    const physKey = `${stateKey(raw.comp)}#${centersKey}`;
    const prior = seen.get(physKey);
    if (prior) {
      // Same physical sequence, different spelling — keep the smallest window.
      const g = groups.get(prior.centersKey)!;
      const old = g.candidates[prior.index]!;
      if (raw.window < old.window) {
        g.candidates[prior.index] = { name: old.name, window: raw.window, compensation: old.compensation };
      }
      continue;
    }
    let g = groups.get(centersKey);
    if (!g) {
      g = {
        rotation: rotationPieces(raw.centers),
        byTarget: new Map(),
        candidates: [],
        centers: raw.centers,
      };
      groups.set(centersKey, g);
    }
    g.byTarget.set(stateKey(g.rotation.applying(raw.comp)), g.candidates.length);
    g.candidates.push({ name: raw.name, window: raw.window, compensation: raw.comp });
    seen.set(physKey, { centersKey, index: g.candidates.length - 1 });
  }

  driftGroupsCache = [...groups.values()].map((g) => {
    const undo: Record<string, string> = {};
    for (let f = 0; f < 6; f++) undo[SLOT_NAMES[g.centers[f]!]!] = SLOT_NAMES[f]!;
    return {
      seedRotation: g.rotation,
      byTarget: g.byTarget,
      candidates: g.candidates,
      undoRelabel: undo,
    };
  });
  return driftGroupsCache;
}

// MARK: - Public API

/**
 * Scan the executed solve stream for a single-slip explanation of `residual`. Null when no
 * single extra/missing/wrong outer move (or 2-move sequence) explains it.
 */
export function localize(moves: readonly string[], residual: CubeState): Localization | null {
  if (residual.isSolved || !moves.length) return null;
  const n = moves.length;
  const mStates = moves.map(stateOfToken);
  const mInverse = mStates.map((s) => s.inverse);

  const extras: ExtraHit[] = [];
  const wrongs: { index: number; intended: string }[] = [];
  const missings: { gap: number; name: string }[] = [];

  let D = residual; // D_g, starting at gap n
  for (let g = n; g >= 0; g--) {
    const Dinv = D.inverse;
    const missSingle = SINGLE_BY_STATE.get(stateKey(Dinv));
    if (missSingle !== undefined) {
      missings.push({ gap: g, name: missSingle });
    } else {
      const missPair = PAIR_BY_STATE.get(stateKey(Dinv));
      if (missPair !== undefined) missings.push({ gap: g, name: missPair });
    }
    if (g >= 1) {
      if (D.equals(mStates[g - 1]!)) {
        extras.push({ index: g - 1, length: 1, name: moves[g - 1]!, tailRelabel: null });
      } else {
        const x = SINGLE_BY_STATE.get(stateKey(mStates[g - 1]!.applying(Dinv)));
        if (x !== undefined && x !== moves[g - 1]) wrongs.push({ index: g - 1, intended: x });
      }
    }
    if (g >= 2 && D.equals(mStates[g - 2]!.applying(mStates[g - 1]!))) {
      extras.push({
        index: g - 2, length: 2, name: `${moves[g - 2]} ${moves[g - 1]}`, tailRelabel: null,
      });
    }
    if (g >= 1) D = mStates[g - 1]!.applying(D).applying(mInverse[g - 1]!);
  }

  // Slice/wide pass: one drift-adjusted ledger per distinct drift rotation.
  const driftExtras: ExtraHit[] = [];
  const driftLoose: { gap: number; window: number; name: string }[] = [];
  for (const group of getDriftGroups()) {
    let Drho = group.seedRotation.applying(residual);
    for (let g = n; g >= 0; g--) {
      const ci = group.byTarget.get(stateKey(Drho));
      if (ci !== undefined) {
        const cand = group.candidates[ci]!;
        // Gate on a recorded window's product being the candidate's compensation state:
        // anchors the hit to real recorded moves, order- and direction-agnostic. Lengths
        // w..w+4, shortest first — a turn wobble (the rotation threshold crossed and
        // re-crossed mid-slice) inserts cancelling pairs INSIDE the window, which the product
        // absorbs but an exact-length window would miss. That was a real "detected but not
        // localized" M2.
        let gated = false;
        if (g >= cand.window) {
          for (let len = cand.window; len <= Math.min(cand.window + 4, g); len++) {
            const win = new CubeState();
            for (let i = g - len; i < g; i++) win.applyMoveString(moves[i]!);
            if (!win.equals(cand.compensation)) continue;
            if (!driftExtras.some((e) => e.index === g - len && e.name === cand.name)) {
              driftExtras.push({
                index: g - len, length: len, name: cand.name, tailRelabel: group.undoRelabel,
              });
            }
            gated = true;
            break;
          }
        }
        // Algebra-confirmed but with no clean window (heavier fumbling around the slip): keep
        // as an approximate-position fallback rather than dropping a real localization.
        if (!gated) driftLoose.push({ gap: g, window: cand.window, name: cand.name });
      }
      if (g >= 1) Drho = mStates[g - 1]!.applying(Drho).applying(mInverse[g - 1]!);
    }
  }

  return coalesce(extras, driftExtras, driftLoose, wrongs, missings, moves);
}

// MARK: - Coalescing into one displayable answer

/**
 * Extras beat wrong-move readings beat missing readings — an extra X always re-expresses as
 * "missing X⁻¹" at the adjacent gaps, and the extra is the direct statement: delete these
 * executed moves and the solve works.
 *
 * Within extras: outer single > slice/wide > outer pair. A slice's end-of-solve residual also
 * reads as its compensation pair and the slice is the likelier physical event; an outer single
 * can never be drift-confused, so it stays on top.
 */
function coalesce(
  extras: readonly ExtraHit[],
  driftExtras: readonly ExtraHit[],
  driftLoose: readonly { gap: number; window: number; name: string }[],
  wrongs: readonly { index: number; intended: string }[],
  missings: readonly { gap: number; name: string }[],
  moves: readonly string[],
): Localization | null {
  const n = moves.length;

  const extraResult = (chosen: readonly ExtraHit[], note?: string): Localization => {
    const indices = new Set<number>();
    for (const e of chosen) {
      for (let i = e.index; i < e.index + e.length; i++) indices.add(i);
    }
    const name = chosen[0]!.name;
    const first = Math.min(...indices) + 1;
    const last = Math.max(...indices) + 1;
    const position = first === last ? `at move ${first}` : `at moves ${first}–${last}`;
    let summary = `extra ${name} ${position} of ${n}`;
    if (note) summary += ` — ${note}`;
    // Each hit is one self-sufficient reading of the slip, so one correction per hit.
    const corrections: StreamCorrection[] = chosen.map((e) => {
      const removed = new Set<number>();
      for (let i = e.index; i < e.index + e.length; i++) removed.add(i);
      return {
        removedIndices: removed,
        tailRelabel: e.tailRelabel,
        replacements: new Map<number, string>(),
        insertions: new Map<number, string>(),
      };
    });
    return { kind: 'extra', highlightIndices: indices, summary, corrections };
  };

  const singleExtras = extras.filter((e) => e.length === 1);
  if (singleExtras.length) return extraResult(singleExtras);

  if (driftExtras.length) {
    // The rest of the recorded stream sits in a rotated frame — worth telling the user, unless
    // the slip was the very last thing they did.
    const end = Math.max(...driftExtras.map((e) => e.index + e.length));
    return extraResult(
      driftExtras, end < n ? 'moves after it were tracked in a rotated frame' : undefined);
  }

  if (extras.length) return extraResult(extras);

  const w = wrongs[0];
  if (w) {
    // Several wrong-move readings of one slip are rare; the first (latest in the solve, since
    // the walk runs backward) is as good as any — all get highlighted.
    return {
      kind: 'wrong',
      highlightIndices: new Set(wrongs.map((x) => x.index)),
      summary: `move ${w.index + 1} of ${n} was ${moves[w.index]} — `
        + `${w.intended} would have been correct`,
      corrections: wrongs.map((x) => ({
        removedIndices: new Set<number>(),
        tailRelabel: null,
        replacements: new Map([[x.index, x.intended]]),
        insertions: new Map<number, string>(),
      })),
    };
  }

  const m = missings[0];
  if (m) {
    const gaps = missings.map((x) => x.gap);
    const lo = Math.min(...gaps);
    const hi = Math.max(...gaps);
    const position = lo === hi
      ? `before move ${Math.min(lo + 1, n)}`
      : `between moves ${lo} and ${hi + 1}`;
    return {
      kind: 'missing',
      highlightIndices: new Set<number>(),
      summary: `missing ${m.name} ${position} of ${n}`,
      corrections: missings.map((x) => ({
        removedIndices: new Set<number>(),
        tailRelabel: null,
        replacements: new Map<number, string>(),
        insertions: new Map([[x.gap, x.name]]),
      })),
    };
  }

  // Ungated drift hits, LAST: the ledger algebra confirmed a slice/wide slip and its gap, but
  // no clean compensation window anchors it (heavily fumbled execution). Report the
  // approximate position without highlighting — the gap can smear backward through moves that
  // commute with the slip, so the number is "around", not exact. Bottom of the priority order
  // because with neither a window anchor nor an exact position it is the weakest reading: an
  // outer wrong/missing residual can trip a drift ledger coincidentally somewhere ungated, and
  // must not be hijacked by it.
  const loose = driftLoose[0];
  if (loose) {
    const minGap = Math.min(...driftLoose.map((x) => x.gap));
    const maxGap = Math.max(...driftLoose.map((x) => x.gap));
    let summary = `extra ${loose.name} around move ${Math.max(1, minGap - loose.window + 1)} of ${n}`;
    if (maxGap < n) summary += ' — moves after it were tracked in a rotated frame';
    return { kind: 'extra', highlightIndices: new Set<number>(), summary, corrections: [] };
  }

  return null;
}
