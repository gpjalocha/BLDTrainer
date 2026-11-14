/**
 * Port of the lookup half of `BLDTrainer/Services/AlgDatabase.swift`.
 *
 * The bundled blddb tables are `{ type: { rawMovesFormat: [algs] } }` — about 24k keys and 27k
 * algs, 1.45 MB. A key holds EVERY published notation with those executed outer moves, so the
 * same key can carry several written forms and only the user knows which one they perform.
 *
 * Four readings are tried, in this order, and the SAME order is used by both `match` (display)
 * and `algCandidates` (learning):
 *   1. the executed key itself,
 *   2. its rotation orbit — the same alg performed after a regrip reports relabelled faces,
 *   3. a setup conjugate `S A S⁻¹`,
 *   4. a cyclic shift — the alg started from a different point in its cycle.
 *
 * A fallback reading contributes its WRAPPED text (`x' <alg> x`), never the bare db alg: the
 * bare alg solves the rotated/conjugated case, while the wrapper expands move-for-move to what
 * the hands turned and therefore solves the case the execution actually reached.
 *
 * Loading is deferred: the app hands in the parsed JSON (fetched lazily), so a user who never
 * opens an alg table never pays the 1.45 MB.
 */

import { CubeState } from '../cube/CubeState';
import type { PieceType } from '../bld/stickerMap';
import { userAlgStore, type UserAlgStore } from './userAlgStore';
import {
  ROTATION_ORBIT, canonicalRawMoveKey, invertedToken, moveToken, movesFromRawKey, remapKey,
  serializeKey, type RawMoveKeyResult,
} from './rawMoveKey';

export type AlgDBTable = 'corner' | 'edge' | 'flips' | 'ltct' | 'parity' | 'twists';

export const ALG_DB_TABLES: readonly AlgDBTable[] =
  ['corner', 'edge', 'flips', 'ltct', 'parity', 'twists'];

export type AlgTables = Partial<Record<AlgDBTable, Record<string, string[]>>>;

/**
 * Canonical case identity: the cp/co/ep/eo of the state a case's alg produces from solved.
 *
 * The exact format matters beyond this module — `UserAlgStore` keys main algs by it, and those
 * keys travel between devices in a backup file, so this must stay byte-identical to the Swift
 * app's `AlgDatabase.stateKey`.
 */
export function stateKey(s: CubeState): string {
  return [...s.cp, ...s.co, ...s.ep, ...s.eo].join(',');
}

/** The case-state key a rawKey's moves produce from solved. */
export function caseKeyForRawKey(rawKey: string): string {
  const state = new CubeState();
  for (const move of movesFromRawKey(rawKey)) state.applyMoveString(move);
  return stateKey(state);
}

/** The table a training type's cases live in on blddb (the fallback search covers the rest). */
export function preferredTableForTraining(pieceType: PieceType): AlgDBTable {
  switch (pieceType) {
    case 'corner': return 'corner';
    case 'edge': return 'edge';
    case 'ltct': return 'ltct';
    case 'parity': return 'parity';
    case 'corner3Twist':
    case 'corner2Twist': return 'twists';
    case 'edgeTwist': return 'flips';
  }
}

export interface AlgDBMatch {
  /** The resolved alg for the row, wrapped in regrip or setup moves on a fallback reading. */
  displayAlg: string;
  table: AlgDBTable;
  rawKey: string;
  hadCorrections: boolean;
  correctionIndices: Set<number>;
  /** EVERY published alg with this key, in db order. Empty for conjugate hits. */
  alternatives: string[];
  /** The identity `UserAlgStore` keys main algs by. Null for conjugate hits. */
  caseKey: string | null;
  usedMainAlg: boolean;
  /**
   * The user's algs sharing this key. Two or more means the executed moves genuinely cannot
   * distinguish them, so the reconstruction keeps asking even though a main alg exists.
   */
  userAlgsInKey: string[];
  isConjugate: boolean;
}

export interface CaseAlg {
  /** The alg exactly as published (wide/slice moves, spaces). */
  display: string;
  table: AlgDBTable;
}

/** Wraps a db alg in a regrip rotation and its undo. */
export function regripDisplay(display: string, tokens: readonly string[]): string {
  const invert = (t: string) => (t.endsWith('2') ? t : t.endsWith("'") ? t.slice(0, -1) : `${t}'`);
  return [...tokens, display, ...tokens.slice().reverse().map(invert)].join(' ');
}

interface Hit { key: string; algs: string[]; table: AlgDBTable; tokens: string[] }

/** Longest wrapper a cyclic-shift reading may add on each side. */
const MAX_CYCLIC_WRAP = 4;

export class AlgDatabase {
  private tables: AlgTables | null = null;
  /** Case-state key -> every db alg producing that state. Built lazily; ~24k rawKey replays. */
  private stateIndex: Map<string, CaseAlg[]> | null = null;

  constructor(private store: UserAlgStore = userAlgStore()) {}

  get isLoaded(): boolean { return this.tables !== null; }

  /** Installs the parsed tables. The app fetches the JSON and calls this once. */
  setTables(tables: AlgTables): void {
    this.tables = tables;
    this.stateIndex = null;
  }

  table(table: AlgDBTable): Record<string, string[]> | undefined {
    return this.tables?.[table];
  }

  /**
   * Injects a user's custom alg into the live tables so every lookup surfaces it like a
   * published one. Idempotent.
   */
  injectCustom(entry: { table: AlgDBTable; rawKey: string; display: string; stateKey: string }): void {
    if (!this.tables) return;
    const list = (this.tables[entry.table] ??= {})[entry.rawKey] ??= [];
    if (!list.includes(entry.display)) list.push(entry.display);
    if (this.stateIndex) {
      const existing = this.stateIndex.get(entry.stateKey) ?? [];
      if (!existing.some((c) => c.display === entry.display && c.table === entry.table)) {
        existing.push({ display: entry.display, table: entry.table });
        this.stateIndex.set(entry.stateKey, existing);
      }
    }
  }

  private tableOrder(preferred: AlgDBTable | null): AlgDBTable[] {
    const order = ALG_DB_TABLES.slice();
    if (!preferred) return order;
    return [preferred, ...order.filter((t) => t !== preferred)];
  }

  private tableLookup(key: string, order: readonly AlgDBTable[]): { algs: string[]; table: AlgDBTable } | null {
    for (const table of order) {
      const algs = this.tables?.[table]?.[key];
      if (algs?.length) return { algs, table };
    }
    return null;
  }

  /** The key looked up across the rotation orbit (identity first) and the given table order. */
  private orbitLookup(canonicalKey: string, order: readonly AlgDBTable[]): Hit | null {
    for (const { map, tokens } of ROTATION_ORBIT) {
      const key = remapKey(canonicalKey, map);
      const direct = this.tableLookup(key, order);
      if (direct) return { key, algs: direct.algs, table: direct.table, tokens };
    }
    return null;
  }

  /**
   * Setup-conjugate fallback: for setup lengths 1-3, when the reduced stream starts with moves
   * its tail undoes in reverse, look the middle up.
   *
   * Two passes: every depth with a plain middle first, then every depth allowing the middle's
   * rotation orbit — a deeper PLAIN setup reads better than a shallower regripped one.
   *
   * Known limitation: a setup move that same-face-merges into the alg's own edge move vanishes
   * from the reduced stream, so such wraps are not detected.
   */
  private conjugateMatch(canonical: RawMoveKeyResult, order: readonly AlgDBTable[]): AlgDBMatch | null {
    const reduced = canonical.reduced;
    for (const allowOrbit of [false, true]) {
      for (let k = 1; k <= 3; k++) {
        if (reduced.length < 2 * k + 1) continue;
        let isSetup = true;
        for (let i = 0; i < k; i++) {
          const s = reduced[i]!;
          const u = reduced[reduced.length - 1 - i]!;
          if (s.face !== u.face || (s.amt + u.amt) % 4 !== 0) { isSetup = false; break; }
        }
        if (!isSetup) continue;
        const middle = reduced.slice(k, reduced.length - k);
        const middleKey = serializeKey(middle);
        if (!middleKey) continue;

        let hit: Hit | null = null;
        if (allowOrbit) hit = this.orbitLookup(middleKey, order);
        else {
          const direct = this.tableLookup(middleKey, order);
          if (direct) hit = { key: middleKey, algs: direct.algs, table: direct.table, tokens: [] };
        }
        if (!hit) continue;

        const resolved = this.resolveDisplay(hit.algs, caseKeyForRawKey(hit.key)).display;
        const core = hit.tokens.length ? regripDisplay(resolved, hit.tokens) : resolved;
        const setup = reduced.slice(0, k).map(moveToken);
        const undo = reduced.slice(reduced.length - k).map(moveToken);
        return {
          displayAlg: [...setup, core, ...undo].join(' '),
          table: hit.table,
          rawKey: hit.key,
          hadCorrections: canonical.hadCorrections,
          correctionIndices: canonical.correctionIndices,
          alternatives: [],
          caseKey: null,
          usedMainAlg: false,
          userAlgsInKey: [],
          isConjugate: true,
        };
      }
    }
    return null;
  }

  /**
   * Cyclic-shift fallback — the same alg started from a different point in its cycle.
   *
   * Writing the stream as `P·Q`, the rotated `Q·P` equals `P⁻¹·(P·Q)·P`, so a published `Q·P`
   * means the execution reads as `P <alg> P⁻¹`, which expands move-for-move back to what the
   * hands turned. The same shift also writes as `Y⁻¹ <alg> Y` around the suffix, and the
   * shorter wrapper wins.
   *
   * Wrappers are capped and tried shortest first: EVERY shift is a valid reading, so uncapped a
   * long stream always finds one, and "8 setup moves around a 3-move alg" reads worse than "not
   * recognized".
   */
  private cyclicConjugateMatch(canonical: RawMoveKeyResult, order: readonly AlgDBTable[]): AlgDBMatch | null {
    const reduced = canonical.reduced;
    const n = reduced.length;
    if (n < 2) return null;
    const shifts = Array.from({ length: n - 1 }, (_, i) => i + 1)
      .filter((k) => Math.min(k, n - k) <= MAX_CYCLIC_WRAP)
      // The shift itself breaks ties so the reading is deterministic.
      .sort((a, b) => (Math.min(a, n - a) - Math.min(b, n - b)) || (a - b));

    for (const allowOrbit of [false, true]) {
      for (const k of shifts) {
        const rotatedMoves = [...reduced.slice(k), ...reduced.slice(0, k)].map(moveToken);
        const rotated = canonicalRawMoveKey(rotatedMoves);
        // The unshifted key already missed, so a shift back onto it cannot hit.
        if (!rotated.key || rotated.key === canonical.key) continue;

        let hit: Hit | null = null;
        if (allowOrbit) hit = this.orbitLookup(rotated.key, order);
        else {
          const direct = this.tableLookup(rotated.key, order);
          if (direct) hit = { key: rotated.key, algs: direct.algs, table: direct.table, tokens: [] };
        }
        if (!hit) continue;

        const resolved = this.resolveDisplay(hit.algs, caseKeyForRawKey(hit.key)).display;
        const core = hit.tokens.length ? regripDisplay(resolved, hit.tokens) : resolved;
        let setup: string[];
        let undo: string[];
        if (k <= n - k) {
          setup = reduced.slice(0, k).map(moveToken);
          undo = reduced.slice(0, k).slice().reverse().map(invertedToken);
        } else {
          setup = reduced.slice(k).slice().reverse().map(invertedToken);
          undo = reduced.slice(k).map(moveToken);
        }
        return {
          displayAlg: [...setup, core, ...undo].join(' '),
          table: hit.table,
          rawKey: hit.key,
          hadCorrections: canonical.hadCorrections,
          correctionIndices: canonical.correctionIndices,
          alternatives: [],
          caseKey: null,
          usedMainAlg: false,
          userAlgsInKey: [],
          isConjugate: true,
        };
      }
    }
    return null;
  }

  /**
   * Picks the display alg for a key's list and reports which of the user's own algs share it.
   *
   * Order: an explicit pick wins, then the case's main alg, then a SINGLE matching alternative —
   * several matching with no main is genuinely ambiguous, so the first published alg shows and
   * the caller offers the picker.
   */
  private resolveDisplay(
    algs: readonly string[], caseKey: string | null, preferred?: string,
  ): { display: string; usedUserAlg: boolean; userAlgs: string[] } {
    if (!caseKey) return { display: algs[0] ?? '', usedUserAlg: false, userAlgs: [] };
    const mine = this.store.allAlgs(caseKey).filter((a) => algs.includes(a));
    if (preferred !== undefined && algs.includes(preferred)) {
      return { display: preferred, usedUserAlg: true, userAlgs: mine };
    }
    const main = this.store.mainAlg(caseKey);
    if (main !== null && algs.includes(main)) {
      return { display: main, usedUserAlg: true, userAlgs: mine };
    }
    if (mine.length === 1) return { display: mine[0]!, usedUserAlg: true, userAlgs: mine };
    return { display: algs[0] ?? '', usedUserAlg: false, userAlgs: mine };
  }

  /**
   * The O(1) join: canonicalise the executed moves and look the key up, preferred table first.
   * Falls through the rotation orbit, then the setup conjugate, then the cyclic shift.
   */
  match(
    moves: readonly string[], preferredTable: AlgDBTable | null = null, preferred?: string,
  ): AlgDBMatch | null {
    if (!this.tables) return null;
    const canonical = canonicalRawMoveKey(moves);
    if (!canonical.key) return null;
    const order = this.tableOrder(preferredTable);

    const hit = this.orbitLookup(canonical.key, order);
    if (hit) {
      const caseKey = caseKeyForRawKey(hit.key);
      const resolution = this.resolveDisplay(hit.algs, caseKey, preferred);
      return {
        displayAlg: hit.tokens.length
          ? regripDisplay(resolution.display, hit.tokens)
          : resolution.display,
        table: hit.table,
        rawKey: hit.key,
        hadCorrections: canonical.hadCorrections,
        correctionIndices: canonical.correctionIndices,
        alternatives: hit.algs,
        caseKey,
        usedMainAlg: resolution.usedUserAlg,
        userAlgsInKey: resolution.userAlgs,
        isConjugate: false,
      };
    }
    return this.conjugateMatch(canonical, order) ?? this.cyclicConjugateMatch(canonical, order);
  }

  /**
   * Every alg text an execution could be, written in the frame the hands turned — the learn-side
   * counterpart of `match`, walking the same four readings in the same order.
   *
   * Null = no reading at all, i.e. an alg the db genuinely does not have.
   */
  algCandidates(
    moves: readonly string[], preferredTable: AlgDBTable | null = null,
  ): string[] | null {
    if (!this.tables) return null;
    const canonical = canonicalRawMoveKey(moves);
    if (!canonical.key) return null;
    const order = this.tableOrder(preferredTable);

    const hit = this.orbitLookup(canonical.key, order);
    if (hit) {
      return hit.tokens.length
        ? hit.algs.map((a) => regripDisplay(a, hit.tokens))
        : hit.algs.slice();
    }
    const conj = this.conjugateMatch(canonical, order);
    if (conj) return [conj.displayAlg];
    const cyclic = this.cyclicConjugateMatch(canonical, order);
    if (cyclic) return [cyclic.displayAlg];
    return null;
  }

  /**
   * Auto-learn from a clean solve: every row whose executed key maps to exactly ONE published
   * alg on the IDENTITY orbit is unambiguous, so it becomes the case's main (or an alternative
   * when the case already has a different main). Rows carrying several published forms are left
   * for the reconstruction's picker — only the user knows which they did.
   */
  registerAlgUsage(rows: readonly { moves: string[]; isMistake: boolean }[]): void {
    if (!this.tables) return;
    for (const row of rows) {
      if (row.isMistake) continue;
      const canonical = canonicalRawMoveKey(row.moves);
      // A corrected mistake reduces to the alg's key, but the execution was not clean.
      if (!canonical.key || canonical.hadCorrections) continue;
      const hit = this.tableLookup(canonical.key, ALG_DB_TABLES);
      if (!hit || hit.algs.length !== 1) continue;
      this.store.recordUsage(hit.algs[0]!, caseKeyForRawKey(canonical.key));
    }
  }

  /**
   * Every db alg for a case state: executing a table entry's rawKey from solved produces exactly
   * the case state its alg solves, which is the same convention training's expected states use.
   * Preferred table first, then shorter algs first.
   */
  algsSolving(state: CubeState, preferred: AlgDBTable | null): CaseAlg[] {
    const hits = this.loadedStateIndex().get(stateKey(state)) ?? [];
    return hits.slice().sort((a, b) => {
      if ((a.table === preferred) !== (b.table === preferred)) return a.table === preferred ? -1 : 1;
      const la = a.display.split(' ').length;
      const lb = b.display.split(' ').length;
      if (la !== lb) return la - lb;
      return a.display < b.display ? -1 : a.display > b.display ? 1 : 0;
    });
  }

  private loadedStateIndex(): Map<string, CaseAlg[]> {
    if (this.stateIndex) return this.stateIndex;
    const index = new Map<string, CaseAlg[]>();
    for (const table of ALG_DB_TABLES) {
      const entries = this.tables?.[table];
      if (!entries) continue;
      for (const [rawKey, displays] of Object.entries(entries)) {
        const state = new CubeState();
        for (const move of movesFromRawKey(rawKey)) state.applyMoveString(move);
        const key = stateKey(state);
        const list = index.get(key) ?? [];
        for (const display of displays) list.push({ display, table });
        index.set(key, list);
      }
    }
    this.stateIndex = index;
    return index;
  }
}

let shared: AlgDatabase | null = null;

export function algDatabase(): AlgDatabase {
  return (shared ??= new AlgDatabase());
}

export function setAlgDatabaseForTesting(instance: AlgDatabase | null): void {
  shared = instance;
}
