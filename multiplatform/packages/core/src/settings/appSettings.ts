/**
 * Port of `BLDTrainer/Services/AppSettings.swift`.
 *
 * App-wide user settings: solve order, solving orientation, buffer lists, lettering scheme and
 * the letter-pair memo words. Swift used an `ObservableObject` singleton backed by
 * `UserDefaults`; this is the same singleton shape over a `SyncKV`, with a subscribe/notify
 * pair React binds to through `useSyncExternalStore`.
 *
 * The derived tables (`orientation`, `letterTables`) are rebuilt synchronously on every write,
 * exactly as the Swift `didSet`s did, so a reader never sees a stale table.
 */

import {
  BufferOrder, CORNER_STICKERS, CORNER_STICKER_TO_LETTER, DEFAULT_CORNER_BUFFERS,
  DEFAULT_EDGE_BUFFERS, EDGE_STICKERS, EDGE_STICKER_TO_LETTER, type StickerRef,
} from '../bld/stickerMap';
import { makeLetterTables, type LetterTables, type SolveOrder } from '../bld/letters';
import {
  DEFAULT_ORIENTATION, FRONT_COLOR_ORDER, isCubeColor, isValidOrientationPair, makeOrientation,
  nextValidFront, type CubeColor, type CubeOrientation,
} from '../cube/CubeOrientation';
import { defaultKV, type SyncKV } from './kv';

const KEYS = {
  solveOrder: 'appSolveOrder',
  topColor: 'appTopColor',
  frontColor: 'appFrontColor',
  edgeBuffers: 'appEdgeBuffers',
  cornerBuffers: 'appCornerBuffers',
  cornerLetters: 'appCornerLetters',
  edgeLetters: 'appEdgeLetters',
  memoWords: 'appMemoWords',
  onboarded: 'appHasCompletedOnboarding',
} as const;

/** The keys that only exist once this app has stored settings on the device. */
const SETTINGS_KEYS: readonly string[] = [
  KEYS.solveOrder, KEYS.topColor, KEYS.frontColor, KEYS.edgeBuffers,
  KEYS.cornerBuffers, KEYS.cornerLetters, KEYS.edgeLetters, KEYS.memoWords,
];

/** Button order in the Settings orientation rows. */
export const TOP_COLOR_ORDER: readonly CubeColor[] =
  ['white', 'yellow', 'red', 'green', 'orange', 'blue'];
export { FRONT_COLOR_ORDER };

/**
 * Keeps only valid sticker names with one buffer per physical piece (first occurrence wins);
 * missing/empty falls back to the defaults, so at least one buffer always exists.
 */
function sanitizedBuffers(
  stored: unknown, stickerMap: Readonly<Record<string, StickerRef>>, fallback: readonly string[],
): string[] {
  if (!Array.isArray(stored)) return fallback.slice();
  const seen = new Set<number>();
  const cleaned: string[] = [];
  for (const name of stored) {
    if (typeof name !== 'string') continue;
    const piece = stickerMap[name]?.piece;
    if (piece === undefined || seen.has(piece)) continue;
    seen.add(piece);
    cleaned.push(name);
  }
  return cleaned.length ? cleaned : fallback.slice();
}

function readJSON<T>(kv: SyncKV, key: string, fallback: T): T {
  const raw = kv.get(key);
  if (raw === null) return fallback;
  try {
    return JSON.parse(raw) as T;
  } catch {
    return fallback;
  }
}

function readStringRecord(kv: SyncKV, key: string, fallback: Record<string, string>): Record<string, string> {
  const value = readJSON<unknown>(kv, key, null);
  if (value === null || typeof value !== 'object' || Array.isArray(value)) return { ...fallback };
  const out: Record<string, string> = {};
  for (const [k, v] of Object.entries(value as Record<string, unknown>)) {
    if (typeof v === 'string') out[k] = v;
  }
  return out;
}

export class AppSettings {
  private listeners = new Set<() => void>();

  private _solveOrder: SolveOrder;
  private _topColor: CubeColor;
  private _frontColor: CubeColor;
  private _edgeBuffers: string[];
  private _cornerBuffers: string[];
  private _cornerLetters: Record<string, string>;
  private _edgeLetters: Record<string, string>;
  private _memoWords: Record<string, string>;
  private _hasCompletedOnboarding: boolean;

  private _orientation: CubeOrientation = DEFAULT_ORIENTATION;
  private _letterTables: LetterTables;
  private _bufferOrder: BufferOrder;

  /**
   * Bumped on every mutation. `useSyncExternalStore` needs a cheap, stable snapshot value, and
   * the settings object itself is mutated in place — a counter is the snapshot.
   */
  revision = 0;

  constructor(private kv: SyncKV = defaultKV()) {
    const storedOrder = kv.get(KEYS.solveOrder);
    this._solveOrder = storedOrder === 'ecce' ? 'ecce' : 'ceec';

    // Checked, not cast. Every other read below already filters what it finds — the solve
    // order falls back unless it is exactly 'ecce', `sanitizedBuffers` filters against the
    // sticker tables, `readStringRecord` drops non-string values — and these two were the
    // exception. A stored string that is not one of the six colours took the whole app down
    // from here (see `isCubeColor`), and being in localStorage it did so on every reload.
    const stored = kv.get(KEYS.topColor);
    const top: CubeColor = isCubeColor(stored) ? stored : 'white';
    const storedFront = kv.get(KEYS.frontColor);
    let front: CubeColor = isCubeColor(storedFront) ? storedFront : 'red';
    if (!isValidOrientationPair(top, front)) front = nextValidFront(top, front);
    this._topColor = top;
    this._frontColor = front;

    this._edgeBuffers = sanitizedBuffers(
      readJSON<unknown>(kv, KEYS.edgeBuffers, null), EDGE_STICKERS, DEFAULT_EDGE_BUFFERS);
    this._cornerBuffers = sanitizedBuffers(
      readJSON<unknown>(kv, KEYS.cornerBuffers, null), CORNER_STICKERS, DEFAULT_CORNER_BUFFERS);

    this._cornerLetters = readStringRecord(kv, KEYS.cornerLetters, CORNER_STICKER_TO_LETTER);
    this._edgeLetters = readStringRecord(kv, KEYS.edgeLetters, EDGE_STICKER_TO_LETTER);
    // No fallback dictionary: an install that never stored words has none.
    this._memoWords = readStringRecord(kv, KEYS.memoWords, {});

    // The onboarding flag postdates the settings it covers, so an install that already stored
    // ANY of them configured itself before the guide existed — don't hand it a tutorial for
    // choices it has already made. Only a genuinely empty install starts at false.
    const storedFlag = kv.get(KEYS.onboarded);
    this._hasCompletedOnboarding = storedFlag !== null
      ? storedFlag === 'true'
      : SETTINGS_KEYS.some((k) => kv.get(k) !== null);

    this._letterTables = makeLetterTables(this._cornerLetters, this._edgeLetters);
    this._bufferOrder = new BufferOrder(this._edgeBuffers, this._cornerBuffers);
    this.rebuildOrientation();
  }

  // MARK: - Observation

  subscribe = (listener: () => void): (() => void) => {
    this.listeners.add(listener);
    return () => void this.listeners.delete(listener);
  };

  getRevision = (): number => this.revision;

  private notify(): void {
    this.revision++;
    for (const l of this.listeners) l();
  }

  // MARK: - Derived

  get orientation(): CubeOrientation { return this._orientation; }
  get letterTables(): LetterTables { return this._letterTables; }
  /** Buffer helpers over the current lists — the app-wide `BLDBuffers` equivalent. */
  get buffers(): BufferOrder { return this._bufferOrder; }

  private rebuildOrientation(): void {
    this._orientation = makeOrientation(this._topColor, this._frontColor) ?? DEFAULT_ORIENTATION;
  }

  // MARK: - Solve order

  get solveOrder(): SolveOrder { return this._solveOrder; }
  set solveOrder(value: SolveOrder) {
    this._solveOrder = value;
    this.kv.set(KEYS.solveOrder, value);
    this.notify();
  }

  // MARK: - Orientation

  get topColor(): CubeColor { return this._topColor; }
  /**
   * Setting the top colour auto-fixes an invalidated front (same or opposite colour): the
   * front advances to the next valid entry after its current value.
   */
  set topColor(value: CubeColor) {
    this._topColor = value;
    this.kv.set(KEYS.topColor, value);
    if (!isValidOrientationPair(value, this._frontColor)) {
      this._frontColor = nextValidFront(value, this._frontColor);
      this.kv.set(KEYS.frontColor, this._frontColor);
    }
    this.rebuildOrientation();
    this.notify();
  }

  get frontColor(): CubeColor { return this._frontColor; }
  /** Must never be the top colour or its opposite — check `isValidOrientationPair` first. */
  set frontColor(value: CubeColor) {
    this._frontColor = value;
    this.kv.set(KEYS.frontColor, value);
    this.rebuildOrientation();
    this.notify();
  }

  // MARK: - Buffers

  get edgeBuffers(): readonly string[] { return this._edgeBuffers; }
  set edgeBuffers(value: readonly string[]) {
    this._edgeBuffers = value.slice();
    this.kv.set(KEYS.edgeBuffers, JSON.stringify(this._edgeBuffers));
    this._bufferOrder = new BufferOrder(this._edgeBuffers, this._cornerBuffers);
    this.notify();
  }

  get cornerBuffers(): readonly string[] { return this._cornerBuffers; }
  set cornerBuffers(value: readonly string[]) {
    this._cornerBuffers = value.slice();
    this.kv.set(KEYS.cornerBuffers, JSON.stringify(this._cornerBuffers));
    this._bufferOrder = new BufferOrder(this._edgeBuffers, this._cornerBuffers);
    this.notify();
  }

  // MARK: - Lettering scheme (display layer only)

  get cornerLetters(): Readonly<Record<string, string>> { return this._cornerLetters; }
  set cornerLetters(value: Record<string, string>) {
    this._cornerLetters = { ...value };
    this.kv.set(KEYS.cornerLetters, JSON.stringify(this._cornerLetters));
    this._letterTables = makeLetterTables(this._cornerLetters, this._edgeLetters);
    this.notify();
  }

  get edgeLetters(): Readonly<Record<string, string>> { return this._edgeLetters; }
  set edgeLetters(value: Record<string, string>) {
    this._edgeLetters = { ...value };
    this.kv.set(KEYS.edgeLetters, JSON.stringify(this._edgeLetters));
    this._letterTables = makeLetterTables(this._cornerLetters, this._edgeLetters);
    this.notify();
  }

  resetLetterSchemeToDefault(): void {
    this._cornerLetters = { ...CORNER_STICKER_TO_LETTER };
    this._edgeLetters = { ...EDGE_STICKER_TO_LETTER };
    this.kv.set(KEYS.cornerLetters, JSON.stringify(this._cornerLetters));
    this.kv.set(KEYS.edgeLetters, JSON.stringify(this._edgeLetters));
    this._letterTables = makeLetterTables(this._cornerLetters, this._edgeLetters);
    this.notify();
  }

  /** Replaces the display scheme wholesale (a published preset). Recorded times are untouched. */
  applyLetterScheme(scheme: { corners: Record<string, string>; edges: Record<string, string> }): void {
    this._cornerLetters = { ...scheme.corners };
    this._edgeLetters = { ...scheme.edges };
    this.kv.set(KEYS.cornerLetters, JSON.stringify(this._cornerLetters));
    this.kv.set(KEYS.edgeLetters, JSON.stringify(this._edgeLetters));
    this._letterTables = makeLetterTables(this._cornerLetters, this._edgeLetters);
    this.notify();
  }

  // MARK: - Memo words

  get memoWords(): Readonly<Record<string, string>> { return this._memoWords; }
  set memoWords(value: Record<string, string>) {
    this._memoWords = { ...value };
    this.kv.set(KEYS.memoWords, JSON.stringify(this._memoWords));
    this.notify();
  }

  setMemoWord(pair: string, word: string): void {
    const next = { ...this._memoWords };
    if (word.trim() === '') delete next[pair]; else next[pair] = word;
    this.memoWords = next;
  }

  /** Drops every word. There is nothing to "reset to" — the shipped state is empty. */
  clearMemoWords(): void {
    this.memoWords = {};
  }

  // MARK: - First-run setup

  get hasCompletedOnboarding(): boolean { return this._hasCompletedOnboarding; }
  set hasCompletedOnboarding(value: boolean) {
    this._hasCompletedOnboarding = value;
    this.kv.set(KEYS.onboarded, String(value));
    this.notify();
  }
}

let sharedSettings: AppSettings | null = null;

/** The app-wide instance — the `AppSettings.shared` equivalent. */
export function appSettings(): AppSettings {
  return (sharedSettings ??= new AppSettings());
}

/** Test seam: replaces the shared instance (pass a memory-backed KV). */
export function setAppSettingsForTesting(instance: AppSettings | null): void {
  sharedSettings = instance;
}
