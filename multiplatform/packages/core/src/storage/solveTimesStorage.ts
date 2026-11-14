/**
 * Port of `BLDTrainer/Services/SolveTimesStorage.swift` — full-cube solve history.
 *
 * Entries carry the raw move stream in compact form (one character per move, integer-ms
 * deltas), which is what makes reconstruction, the mistake localizer and every move-derived
 * statistic possible without storing a verbose array per solve.
 */

import { DebouncedWriter, defaultAsyncKV, type AsyncKV } from './kv';

const STORAGE_KEY = 'solve_times';

export type SolveType = 'normal' | 'cornersOnly' | 'edgesOnly';
export const SOLVE_TYPES: readonly SolveType[] = ['normal', 'cornersOnly', 'edgesOnly'];

/**
 * Codec for the compact raw-move representation. The hardware only ever emits the 12 quarter
 * turns, so each move is one character — "URFDLB" clockwise, "urfdlb" counter-clockwise.
 */
export const SolveMoveCodec = {
  moveToChar: {
    U: 'U', "U'": 'u', R: 'R', "R'": 'r', F: 'F', "F'": 'f',
    D: 'D', "D'": 'd', L: 'L', "L'": 'l', B: 'B', "B'": 'b',
  } as Readonly<Record<string, string>>,

  charToMove: {
    U: 'U', u: "U'", R: 'R', r: "R'", F: 'F', f: "F'",
    D: 'D', d: "D'", L: 'L', l: "L'", B: 'B', b: "B'",
  } as Readonly<Record<string, string>>,

  /** Returns null if any move isn't one of the 12 quarter turns (caller keeps the verbose form). */
  encodeMoves(moves: readonly string[]): string | null {
    let out = '';
    for (const m of moves) {
      const c = SolveMoveCodec.moveToChar[m];
      if (c === undefined) return null;
      out += c;
    }
    return out;
  },

  decodeMoves(s: string): string[] {
    const out: string[] = [];
    for (const ch of s) {
      const m = SolveMoveCodec.charToMove[ch];
      if (m !== undefined) out.push(m);
    }
    return out;
  },

  /**
   * deltas[0] = ms from timer start to the first move; deltas[i] = ms since the previous move.
   * Rounding happens on the ABSOLUTE values, so error never accumulates across deltas.
   */
  encodeDeltasMs(times: readonly number[]): number[] {
    const deltas: number[] = [];
    let prev = 0;
    for (const t of times) {
      const ms = Math.round(t * 1000);
      deltas.push(ms - prev);
      prev = ms;
    }
    return deltas;
  },

  decodeDeltasMs(deltas: readonly number[]): number[] {
    const out: number[] = [];
    let acc = 0;
    for (const d of deltas) {
      acc += d;
      out.push(acc / 1000);
    }
    return out;
  },
};

export interface SolveEntry {
  id: string;
  scramble: string;
  memoTime: number;
  solveTime: number;
  totalTime: number;
  /** Mutable so a mis-recorded solve can be turned into a DNF after the fact. */
  dnf: boolean;
  plusTwo: boolean;
  /** Epoch milliseconds. */
  date: number;
  /** Compact raw-move stream; absent on entries recorded before raw capture existed. */
  movesCompact?: string;
  moveDeltasMs?: number[];
  /**
   * Reconstruction row index (as a string) -> the alg text the user says they executed.
   * Only rows explicitly picked are stored, so the field is absent on most solves.
   */
  algPicks?: Record<string, string>;
}

/** The raw move stream, whichever representation the entry carries. */
export function decodedMoves(entry: SolveEntry): string[] | null {
  return entry.movesCompact !== undefined ? SolveMoveCodec.decodeMoves(entry.movesCompact) : null;
}

/** Per-move seconds from timer start. */
export function decodedMoveTimes(entry: SolveEntry): number[] | null {
  return entry.moveDeltasMs !== undefined ? SolveMoveCodec.decodeDeltasMs(entry.moveDeltasMs) : null;
}

/** Row index -> picked alg, in the form the analysis view consumes. */
export function decodedAlgPicks(entry: SolveEntry): Map<number, string> {
  const out = new Map<number, string>();
  for (const [k, v] of Object.entries(entry.algPicks ?? {})) {
    const i = Number.parseInt(k, 10);
    if (Number.isInteger(i)) out.set(i, v);
  }
  return out;
}

export type SolveData = Record<string, SolveEntry[]>;

function randomUUID(): string {
  if (typeof crypto !== 'undefined' && typeof crypto.randomUUID === 'function') return crypto.randomUUID();
  // Deterministic-length fallback for environments without WebCrypto (old WebViews, Node < 19).
  const hex = () => Math.floor(Math.random() * 0x10000).toString(16).padStart(4, '0');
  return `${hex()}${hex()}-${hex()}-4${hex().slice(1)}-a${hex().slice(1)}-${hex()}${hex()}${hex()}`;
}

export class SolveTimesStorage {
  data: SolveData = {};
  revision = 0;
  private listeners = new Set<() => void>();
  private writer: DebouncedWriter;

  constructor(private kv: AsyncKV = defaultAsyncKV()) {
    this.writer = new DebouncedWriter(STORAGE_KEY, kv);
  }

  async load(): Promise<void> {
    const raw = await this.kv.get(STORAGE_KEY);
    if (raw === null) return;
    try {
      const parsed = JSON.parse(raw) as SolveData;
      if (parsed && typeof parsed === 'object') this.data = parsed;
    } catch {
      return;
    }
    this.notify();
  }

  subscribe = (l: () => void): (() => void) => {
    this.listeners.add(l);
    return () => void this.listeners.delete(l);
  };

  getRevision = (): number => this.revision;

  /**
   * Fires BEFORE the mutation lands, matching Swift's `objectWillChange`. The stats caches in
   * the Solve tab invalidate off this and must not be re-populated from a half-written model.
   */
  private notify(): void {
    this.revision++;
    for (const l of this.listeners) l();
  }

  private save(): void {
    this.writer.write(JSON.stringify(this.data));
  }

  flush(): Promise<void> { return this.writer.flush(); }

  /** The last write rejection, or null. Valid only after `flush()` has resolved. */
  get lastWriteError(): unknown { return this.writer.lastError; }

  entries(type: SolveType): readonly SolveEntry[] {
    return this.data[type] ?? [];
  }

  record(type: SolveType, entry: Omit<SolveEntry, 'id'> & { id?: string }): SolveEntry {
    const full: SolveEntry = { ...entry, id: entry.id ?? randomUUID() };
    (this.data[type] ??= []).push(full);
    this.save();
    this.notify();
    return full;
  }

  /** Applies an in-place edit to one entry (DNF toggle, +2, an alg pick). */
  update(type: SolveType, id: string, mutate: (entry: SolveEntry) => void): void {
    const list = this.data[type];
    const entry = list?.find((e) => e.id === id);
    if (!entry) return;
    mutate(entry);
    this.save();
    this.notify();
  }

  setAlgPick(type: SolveType, id: string, row: number, alg: string): void {
    this.update(type, id, (entry) => {
      (entry.algPicks ??= {})[String(row)] = alg;
    });
  }

  delete(type: SolveType, id: string): void {
    const list = this.data[type];
    if (!list) return;
    const i = list.findIndex((e) => e.id === id);
    if (i < 0) return;
    list.splice(i, 1);
    this.save();
    this.notify();
  }

  deleteLast(type: SolveType): void {
    const list = this.data[type];
    if (!list?.length) return;
    list.pop();
    this.save();
    this.notify();
  }

  clear(type: SolveType): void {
    delete this.data[type];
    this.save();
    this.notify();
  }

  /**
   * How many solves in scope are slower than `threshold` seconds. DNFs are never counted: a
   * DNF's total is wherever the user stopped, and deleting one would silently rewrite the
   * accuracy statistics.
   */
  countSlower(threshold: number, type?: SolveType): number {
    let n = 0;
    for (const [key, list] of Object.entries(this.data)) {
      if (type !== undefined && key !== type) continue;
      for (const e of list) if (!e.dnf && e.totalTime > threshold) n++;
    }
    return n;
  }

  removeSlower(threshold: number, type?: SolveType): number {
    let removed = 0;
    for (const [key, list] of Object.entries(this.data)) {
      if (type !== undefined && key !== type) continue;
      const kept = list.filter((e) => e.dnf || e.totalTime <= threshold);
      removed += list.length - kept.length;
      this.data[key] = kept;
    }
    if (removed) {
      this.save();
      this.notify();
    }
    return removed;
  }

  replaceAll(data: SolveData): void {
    this.data = data;
    this.save();
    this.notify();
  }
}

let sharedSolves: SolveTimesStorage | null = null;

export function solveTimesStorage(): SolveTimesStorage {
  return (sharedSolves ??= new SolveTimesStorage());
}

export function setSolveTimesStorageForTesting(instance: SolveTimesStorage | null): void {
  sharedSolves = instance;
}
