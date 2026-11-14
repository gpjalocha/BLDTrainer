/**
 * Port of `BLDTrainer/Services/TimesStorage.swift` — per-case training times.
 *
 * Key structure `[category][buffer][pair]`. Pair keys are CANONICAL letters (never display
 * letters), so a lettering-scheme edit needs no data migration.
 *
 * `timestamps` and `fluency` were added later than the other per-attempt arrays, so on legacy
 * data they are SHORTER and align to the END of the history. Always go through the accessor
 * methods; never index those arrays directly.
 */

import { DebouncedWriter, defaultAsyncKV, type AsyncKV } from './kv';

const STORAGE_KEY = 'bld_times';

export interface TimingEntryData {
  reaction: number[];
  execTime: number[];
  totalTime: number[];
  tps: number[];
  /** Pacing evenness per attempt (0..1); null for an alg of fewer than 2 moves. End-aligned. */
  fluency: (number | null)[];
  /** Epoch milliseconds. End-aligned — legacy attempts have none. */
  timestamps: number[];
}

export function emptyTimingEntry(): TimingEntryData {
  return { reaction: [], execTime: [], totalTime: [], tps: [], fluency: [], timestamps: [] };
}

function mean(values: readonly number[]): number {
  if (!values.length) return 0;
  return values.reduce((a, b) => a + b, 0) / values.length;
}

/** Read-only statistics over one case's history. */
export class TimingEntry {
  constructor(readonly data: TimingEntryData) {}

  get count(): number { return this.data.totalTime.length; }
  get lastTotal(): number | undefined { return this.data.totalTime[this.count - 1]; }
  get lastReaction(): number | undefined { return this.data.reaction[this.data.reaction.length - 1]; }

  get avgTotal5(): number { return mean(this.data.totalTime.slice(-5)); }
  get avgReaction5(): number { return mean(this.data.reaction.slice(-5)); }
  get avgExec5(): number { return mean(this.data.execTime.slice(-5)); }
  get avgTPS5(): number { return mean(this.data.tps.slice(-5)); }

  /** Mean fluency over the last 5 attempts that have one; 0 = no data. */
  get avgFluency5(): number {
    const present = this.data.fluency.filter((f): f is number => f !== null);
    return mean(present.slice(-5));
  }

  /**
   * Mean of ALL attempts with the best and worst 5% dropped — `floor(n/20)` from each end, so
   * under 20 attempts it is a plain mean.
   */
  get avgTrimmed(): number {
    const sorted = this.data.totalTime.slice().sort((a, b) => a - b);
    if (!sorted.length) return 0;
    const trim = Math.floor(sorted.length / 20);
    return mean(sorted.slice(trim, sorted.length - trim));
  }

  /** Maps an attempt index onto an end-aligned array. */
  private endAligned<T>(array: readonly T[], index: number): T | undefined {
    const offset = index - (this.count - array.length);
    return offset >= 0 && offset < array.length ? array[offset] : undefined;
  }

  timestamp(attempt: number): number | undefined { return this.endAligned(this.data.timestamps, attempt); }
  fluency(attempt: number): number | null | undefined { return this.endAligned(this.data.fluency, attempt); }
  reaction(attempt: number): number | undefined { return this.endAligned(this.data.reaction, attempt); }
  exec(attempt: number): number | undefined { return this.endAligned(this.data.execTime, attempt); }
  tps(attempt: number): number | undefined { return this.endAligned(this.data.tps, attempt); }
}

/**
 * Appends one complete attempt, preserving the end-aligned invariant: a shorter (legacy) array
 * grows too, so it still covers exactly the most recent attempts. The timestamp is required —
 * an untimestamped append would make `timestamps` claim the new attempt while holding the
 * previous one's value.
 */
export function appendAttempt(
  entry: TimingEntryData,
  a: { reaction: number; exec: number; total: number; tps: number; fluency: number | null; timestamp: number },
): void {
  entry.totalTime.push(a.total);
  entry.reaction.push(a.reaction);
  entry.execTime.push(a.exec);
  entry.tps.push(a.tps);
  entry.fluency.push(a.fluency);
  entry.timestamps.push(a.timestamp);
}

/** Drops one attempt from every parallel array, mapping the end-aligned ones through their offset. */
export function removeAttempt(entry: TimingEntryData, index: number): void {
  if (index < 0 || index >= entry.totalTime.length) return;
  const n = entry.totalTime.length;
  const tsIndex = index - (n - entry.timestamps.length);
  const fluIndex = index - (n - entry.fluency.length);
  if (tsIndex >= 0 && tsIndex < entry.timestamps.length) entry.timestamps.splice(tsIndex, 1);
  if (fluIndex >= 0 && fluIndex < entry.fluency.length) entry.fluency.splice(fluIndex, 1);
  if (index < entry.reaction.length) entry.reaction.splice(index, 1);
  if (index < entry.execTime.length) entry.execTime.splice(index, 1);
  if (index < entry.tps.length) entry.tps.splice(index, 1);
  entry.totalTime.splice(index, 1);
}

/**
 * Re-sorts every parallel array chronologically — needed after an import appends attempts older
 * than ones already recorded.
 *
 * No-op unless every array is full length: on legacy data the end-aligned arrays carry no value
 * for the oldest attempts, and rebuilding them would have to invent one.
 */
export function sortAttemptsByTimestamp(entry: TimingEntryData): void {
  const n = entry.totalTime.length;
  if (entry.reaction.length !== n || entry.execTime.length !== n || entry.tps.length !== n
      || entry.fluency.length !== n || entry.timestamps.length !== n) return;
  const order = Array.from({ length: n }, (_, i) => i).sort((a, b) => {
    const ta = entry.timestamps[a]!, tb = entry.timestamps[b]!;
    return ta === tb ? a - b : ta - tb;
  });
  if (order.every((v, i) => v === i)) return;
  const pick = <T>(arr: T[]): T[] => order.map((i) => arr[i]!);
  entry.totalTime = pick(entry.totalTime);
  entry.reaction = pick(entry.reaction);
  entry.execTime = pick(entry.execTime);
  entry.tps = pick(entry.tps);
  entry.fluency = pick(entry.fluency);
  entry.timestamps = pick(entry.timestamps);
}

export type TimesData = Record<string, Record<string, Record<string, TimingEntryData>>>;

/** Normalises a decoded blob: missing arrays become empty, exactly as Swift's `decodeIfPresent`. */
function normalize(raw: unknown): TimesData {
  const out: TimesData = {};
  if (!raw || typeof raw !== 'object') return out;
  for (const [category, buffers] of Object.entries(raw as Record<string, unknown>)) {
    if (!buffers || typeof buffers !== 'object') continue;
    const catOut: Record<string, Record<string, TimingEntryData>> = {};
    for (const [buffer, pairs] of Object.entries(buffers as Record<string, unknown>)) {
      if (!pairs || typeof pairs !== 'object') continue;
      const bufOut: Record<string, TimingEntryData> = {};
      for (const [pair, entry] of Object.entries(pairs as Record<string, unknown>)) {
        const e = (entry ?? {}) as Partial<TimingEntryData>;
        bufOut[pair] = {
          reaction: e.reaction ?? [],
          execTime: e.execTime ?? [],
          totalTime: e.totalTime ?? [],
          tps: e.tps ?? [],
          fluency: e.fluency ?? [],
          timestamps: e.timestamps ?? [],
        };
      }
      catOut[buffer] = bufOut;
    }
    out[category] = catOut;
  }
  return out;
}

export class TimesStorage {
  data: TimesData = {};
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
      this.data = normalize(JSON.parse(raw));
    } catch {
      return; // a corrupt blob is left in place rather than silently overwritten
    }
    this.notify();
  }

  subscribe = (l: () => void): (() => void) => {
    this.listeners.add(l);
    return () => void this.listeners.delete(l);
  };

  getRevision = (): number => this.revision;

  private notify(): void {
    this.revision++;
    for (const l of this.listeners) l();
  }

  private save(): void {
    this.writer.write(JSON.stringify(this.data));
  }

  /** Writes any pending snapshot immediately (call before the app goes to the background). */
  flush(): Promise<void> { return this.writer.flush(); }

  /** The last write rejection, or null. Valid only after `flush()` has resolved. */
  get lastWriteError(): unknown { return this.writer.lastError; }

  record(
    category: string, buffer: string, pair: string,
    a: { reaction: number; execTime: number; totalTime: number; tps: number; fluency: number | null },
    now: number = Date.now(),
  ): void {
    const entry = ((this.data[category] ??= {})[buffer] ??= {})[pair] ??= emptyTimingEntry();
    entry.reaction.push(a.reaction);
    entry.execTime.push(a.execTime);
    entry.totalTime.push(a.totalTime);
    entry.tps.push(a.tps);
    entry.fluency.push(a.fluency);
    entry.timestamps.push(now);
    this.save();
    this.notify();
  }

  /** Deletes one attempt; removes the pair key entirely when its last attempt goes. */
  deleteAttempt(category: string, buffer: string, pair: string, index: number): void {
    const entry = this.data[category]?.[buffer]?.[pair];
    if (!entry || index < 0 || index >= entry.totalTime.length) return;
    removeAttempt(entry, index);
    if (entry.totalTime.length === 0) delete this.data[category]![buffer]![pair];
    this.save();
    this.notify();
  }

  entry(category: string, buffer: string, pair: string): TimingEntry {
    return new TimingEntry(this.data[category]?.[buffer]?.[pair] ?? emptyTimingEntry());
  }

  allPairs(category: string, buffer: string): string[] {
    return Object.keys(this.data[category]?.[buffer] ?? {}).sort();
  }

  /** Buffer keys with recorded data — parity's axis is "<buffer> <swap>" combinations. */
  buffers(category: string): string[] {
    return Object.keys(this.data[category] ?? {}).sort();
  }

  // MARK: - Outlier cleanup

  private outlierLocations(
    threshold: number, category?: string, buffer?: string,
  ): [string, string, string, number][] {
    const out: [string, string, string, number][] = [];
    for (const [cat, buffers] of Object.entries(this.data)) {
      if (category !== undefined && category !== cat) continue;
      for (const [buf, pairs] of Object.entries(buffers)) {
        if (buffer !== undefined && buffer !== buf) continue;
        for (const [pair, entry] of Object.entries(pairs)) {
          entry.totalTime.forEach((t, i) => {
            if (t > threshold) out.push([cat, buf, pair, i]);
          });
        }
      }
    }
    return out;
  }

  outlierCount(threshold: number, category?: string, buffer?: string): number {
    return this.outlierLocations(threshold, category, buffer).length;
  }

  /** Deletes every attempt slower than `threshold` seconds in scope; returns how many went. */
  removeOutliers(threshold: number, category?: string, buffer?: string): number {
    const locations = this.outlierLocations(threshold, category, buffer);
    if (!locations.length) return 0;
    // Group per pair and delete high indices first, so earlier removals can't shift the
    // indices still to be removed.
    const byPair = new Map<string, { cat: string; buf: string; pair: string; indices: number[] }>();
    for (const [cat, buf, pair, i] of locations) {
      const key = `${cat} ${buf} ${pair}`;
      const bucket = byPair.get(key) ?? { cat, buf, pair, indices: [] };
      bucket.indices.push(i);
      byPair.set(key, bucket);
    }
    for (const { cat, buf, pair, indices } of byPair.values()) {
      const entry = this.data[cat]?.[buf]?.[pair];
      if (!entry) continue;
      for (const i of indices.sort((a, b) => b - a)) removeAttempt(entry, i);
      if (entry.totalTime.length === 0) delete this.data[cat]![buf]![pair];
    }
    this.save();
    this.notify();
    return locations.length;
  }

  /** Replaces the whole dataset (backup import). */
  replaceAll(data: TimesData): void {
    this.data = data;
    this.save();
    this.notify();
  }
}

let sharedTimes: TimesStorage | null = null;

export function timesStorage(): TimesStorage {
  return (sharedTimes ??= new TimesStorage());
}

export function setTimesStorageForTesting(instance: TimesStorage | null): void {
  sharedTimes = instance;
}
