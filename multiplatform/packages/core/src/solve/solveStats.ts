/**
 * Port of the statistics half of `BLDTrainer/Models/SolveSessionViewModel.swift` — the idle
 * stats table's rows (last / mo3 / ao5 / ao12 / mo100) over each stat field.
 *
 * Split out of the session model because it is pure: entries and metrics in, numbers out.
 */

import type { SolveEntry } from '../storage/solveTimesStorage';
import type { DerivedSolveMetrics } from './derivedStats';
import { hasRawData } from './derivedStats';

export type SolveStatKind = 'time' | 'mo3' | 'ao5' | 'ao12' | 'mo100';

export const SOLVE_STAT_KINDS: readonly SolveStatKind[] = ['time', 'mo3', 'ao5', 'ao12', 'mo100'];

export const STAT_KIND_LABELS: Readonly<Record<SolveStatKind, string>> = {
  time: 'last', mo3: 'mo3', ao5: 'ao5', ao12: 'ao12', mo100: 'mo100',
};

export const STAT_KIND_WINDOW: Readonly<Record<SolveStatKind, number>> = {
  time: 1, mo3: 3, ao5: 5, ao12: 12, mo100: 100,
};

/** Trimmed averages drop best + worst; time, mo3 and mo100 do not. */
export function statKindIsTrimmed(kind: SolveStatKind): boolean {
  return kind === 'ao5' || kind === 'ao12';
}

/**
 * mo100's windows slide over the NON-DNF solves only — a DNF does not consume a slot, so every
 * value is a mean of exactly 100 successful solves.
 *
 * Two reasons: the strict "any DNF means DNF" convention would leave a 100-solve BLD window
 * permanently DNF, and averaging "whatever non-DNFs land in a 100-attempt window" produced
 * degenerate bests — a DNF-heavy stretch with a few fast successes read as an absurdly low mean.
 */
export function statKindIgnoresDNFs(kind: SolveStatKind): boolean {
  return kind === 'mo100';
}

export type SolveStatField = 'memo' | 'exec' | 'total' | 'tps' | 'execPerAlg' | 'fluency';

export const SOLVE_STAT_FIELDS: readonly SolveStatField[] =
  ['memo', 'exec', 'total', 'tps', 'execPerAlg', 'fluency'];

export const STAT_FIELD_TITLES: Readonly<Record<SolveStatField, string>> = {
  memo: 'Memo', exec: 'Exec', total: 'Total',
  tps: 'TPS', execPerAlg: 'Exec/alg', fluency: 'Fluency',
};

export function statFieldIsMoveDerived(field: SolveStatField): boolean {
  return field === 'tps' || field === 'execPerAlg' || field === 'fluency';
}

/**
 * TPS and fluency rank inverted — bigger is better — which flips "best" and the tier percentile.
 * Exec-per-alg stays lower-is-better, like the time fields.
 */
export function statFieldHigherIsBetter(field: SolveStatField): boolean {
  return field === 'tps' || field === 'fluency';
}

/**
 * One attempt's contribution to a series.
 *
 * `dnf` carries the value the attempt WOULD have had, which the progression chart draws in red;
 * `missing` is a not-yet-computed move-derived metric and must never read as a DNF.
 */
export type StatSample =
  | { kind: 'value'; value: number }
  | { kind: 'dnf'; value: number | null }
  | { kind: 'missing' };

export type WindowResult =
  | { kind: 'value'; value: number }
  | { kind: 'dnf' }
  | { kind: 'unavailable' };

function metricValue(metrics: DerivedSolveMetrics, field: SolveStatField): number | null {
  switch (field) {
    case 'tps': return metrics.tps;
    case 'execPerAlg': return metrics.execPerAlg;
    case 'fluency': return metrics.fluency;
    default: return null;
  }
}

function timeValue(entry: SolveEntry, field: SolveStatField): number | null {
  switch (field) {
    case 'memo': return entry.memoTime;
    case 'exec': return entry.solveTime;
    case 'total': return entry.totalTime;
    default: return null;
  }
}

/**
 * Chronological series of `field`.
 *
 * For move-derived fields, entries recorded before raw capture existed can never have a value
 * and are dropped from the series entirely — the windows then span the solves that do have data.
 */
export function computeStatSamples(
  entries: readonly SolveEntry[],
  field: SolveStatField,
  metrics: ReadonlyMap<string, DerivedSolveMetrics>,
): StatSample[] {
  if (!statFieldIsMoveDerived(field)) {
    return entries.map((e) => {
      const v = timeValue(e, field)!;
      return e.dnf ? { kind: 'dnf' as const, value: v } : { kind: 'value' as const, value: v };
    });
  }
  return entries.filter(hasRawData).map((e) => {
    const m = metrics.get(e.id);
    const v = m ? metricValue(m, field) : null;
    if (e.dnf) return { kind: 'dnf' as const, value: v };
    if (v === null) return { kind: 'missing' as const };
    return { kind: 'value' as const, value: v };
  });
}

/** The series a kind actually windows over — `mo100` drops DNFs entirely. */
export function samplesForKind(samples: readonly StatSample[], kind: SolveStatKind): StatSample[] {
  if (!statKindIgnoresDNFs(kind)) return samples.slice();
  return samples.filter((s) => s.kind !== 'dnf');
}

/**
 * Value of `kind` over exactly one window. `higherIsBetter` decides which end of a trimmed
 * average counts as "best" when a DNF already occupies the worst slot.
 */
export function windowValue(
  window: readonly StatSample[], kind: SolveStatKind, higherIsBetter: boolean,
): WindowResult {
  const values: number[] = [];
  let dnfCount = 0;
  for (const s of window) {
    if (s.kind === 'value') values.push(s.value);
    else if (s.kind === 'dnf') dnfCount++;
    else return { kind: 'unavailable' };
  }
  const mean = (xs: readonly number[]) => xs.reduce((a, b) => a + b, 0) / xs.length;

  if (!statKindIsTrimmed(kind)) {
    if (statKindIgnoresDNFs(kind)) {
      if (!values.length) return { kind: 'dnf' };
      return { kind: 'value', value: mean(values) };
    }
    if (dnfCount > 0) return { kind: 'dnf' };
    return { kind: 'value', value: mean(values) };
  }

  // ao5 / ao12: two or more DNFs make the whole average a DNF (standard WCA convention).
  if (dnfCount >= 2) return { kind: 'dnf' };
  const sorted = values.slice().sort((a, b) => a - b);
  // Drop the best (direction-dependent end); a single DNF already IS the dropped worst.
  if (higherIsBetter) sorted.pop(); else sorted.shift();
  if (dnfCount === 0) {
    if (higherIsBetter) sorted.shift(); else sorted.pop();
  }
  if (!sorted.length) return { kind: 'dnf' };
  return { kind: 'value', value: mean(sorted) };
}

/**
 * How the current value ranks against the history of the same stat — drives the cell's
 * highlight color. The boundaries are the user-adjustable tier percentiles, shared by every
 * stat and dragged as the grey divider lines on the density chart.
 */
export type StatTier = 'none' | 'dnf' | 'bottom' | 'middle' | 'top';

export interface TierThresholds {
  /** Fraction of history a value must beat to leave the bottom (orange) tier. */
  middle: number;
  /** Fraction it must beat to reach the top (green) tier. */
  top: number;
}

export const DEFAULT_TIER_THRESHOLDS: TierThresholds = { middle: 0.5, top: 0.8 };

/** Keeps the two thresholds a >=5-point gap apart and off the extremes. */
export function clampTierThresholds(middle: number, top: number): TierThresholds {
  const m = Math.min(Math.max(middle, 0.05), 0.93);
  return { middle: m, top: Math.min(Math.max(top, m + 0.05), 0.98) };
}

/** Moves one threshold, clamped against the other — what a divider drag reports. */
export function updatedTierThresholds(
  current: TierThresholds, which: 'middle' | 'top', percentile: number,
): TierThresholds {
  if (which === 'middle') {
    return { ...current, middle: Math.min(Math.max(percentile, 0.05), current.top - 0.05) };
  }
  return { ...current, top: Math.min(Math.max(percentile, current.middle + 0.05), 0.98) };
}

/**
 * Every rolling window value in the history of one (kind, field) — the population behind both
 * "best" and the tier percentile.
 *
 * Split out and exported because it is the expensive half (mo100 over a long history is
 * O(N x 100)) and it does NOT depend on the tier thresholds: dragging a divider recolors the
 * whole table, and recomputing this per frame per cell would make the drag crawl. The session
 * memoizes it; see `statWindowsCache`.
 */
export function statWindows(
  samples: readonly StatSample[], kind: SolveStatKind, field: SolveStatField,
): number[] {
  const higherIsBetter = statFieldHigherIsBetter(field);
  const series = samplesForKind(samples, kind);
  const size = STAT_KIND_WINDOW[kind];
  const out: number[] = [];
  for (let end = size; end <= series.length; end++) {
    const r = windowValue(series.slice(end - size, end), kind, higherIsBetter);
    if (r.kind === 'value') out.push(r.value);
  }
  return out;
}

export interface StatCell {
  /** The current window's value, or null when there is nothing to show. */
  current: number | null;
  currentIsDNF: boolean;
  /** The best window ever recorded for this kind + field. */
  best: number | null;
  /** Which highlight tier the current value falls in. */
  tier: StatTier;
  /** Fraction of history the current value beats, or null when it has no value. */
  percentile: number | null;
}

/**
 * The current and best values of one (kind, field) cell, plus its highlight tier.
 *
 * Pass `windows` to reuse a memoized population (see `statWindows`); it is recomputed when
 * omitted, which is what the tests and any one-off caller want.
 */
export function statCell(
  samples: readonly StatSample[], kind: SolveStatKind, field: SolveStatField,
  opts: { thresholds?: TierThresholds; windows?: readonly number[] } = {},
): StatCell {
  const thresholds = opts.thresholds ?? DEFAULT_TIER_THRESHOLDS;
  const higherIsBetter = statFieldHigherIsBetter(field);
  const series = samplesForKind(samples, kind);
  const size = STAT_KIND_WINDOW[kind];
  if (series.length < size) {
    return { current: null, currentIsDNF: false, best: null, tier: 'none', percentile: null };
  }

  const all = opts.windows ?? statWindows(samples, kind, field);
  const currentResult = windowValue(series.slice(series.length - size), kind, higherIsBetter);
  const best = all.length
    ? (higherIsBetter ? Math.max(...all) : Math.min(...all))
    : null;

  // `unavailable` and `dnf` are NOT the same cell. A window is unavailable when one of its
  // move-derived metrics has not been computed yet (see `StatSample.missing`) — the solve was
  // fine, the number simply is not in hand — and rendering that as a red DNF claims a failed
  // solve that never happened. It reads as the same em dash as a window that does not exist
  // yet; `best` is still reported, since `statWindows` only ever collects real values.
  if (currentResult.kind === 'unavailable') {
    return { current: null, currentIsDNF: false, best, tier: 'none', percentile: null };
  }
  if (currentResult.kind !== 'value') {
    return {
      current: null, currentIsDNF: true, best, tier: 'dnf', percentile: null,
    };
  }
  const v = currentResult.value;
  // Percentile = the fraction of history this value beats.
  let worse = 0;
  for (const w of all) if (higherIsBetter ? w < v : w > v) worse++;
  const percentile = all.length ? worse / all.length : 0;
  const tier: StatTier = percentile >= thresholds.top ? 'top'
    : percentile >= thresholds.middle ? 'middle' : 'bottom';
  return { current: v, currentIsDNF: false, best, tier, percentile };
}

export interface RecentStatSeries {
  /** Chronological non-DNF values on the DISPLAY scale (fluency x100). */
  values: number[];
  solveCount: number;
  dnfCount: number;
  /** Every attempt in the window, DNFs included — the progression chart paints those red. */
  points: { value: number; dnf: boolean }[];
  /** Fraction of the window's solves that were not DNF. */
  efficiency: number | null;
}

export function recentStatSeries(
  samples: readonly StatSample[], field: SolveStatField, limit = 100,
): RecentStatSeries {
  const recent = samples.slice(-limit);
  const display = (v: number) => (field === 'fluency' ? v * 100 : v);
  const values: number[] = [];
  const points: { value: number; dnf: boolean }[] = [];
  let dnfCount = 0;
  for (const s of recent) {
    if (s.kind === 'value') {
      values.push(display(s.value));
      points.push({ value: display(s.value), dnf: false });
    } else if (s.kind === 'dnf') {
      dnfCount++;
      if (s.value !== null) points.push({ value: display(s.value), dnf: true });
    }
  }
  return {
    values,
    solveCount: recent.length,
    dnfCount,
    points,
    efficiency: recent.length ? (recent.length - dnfCount) / recent.length : null,
  };
}

/**
 * One row of the times table — a single solve with the rolling averages that ENDED on it.
 *
 * This is the csTimer-shaped view of a session that the stats table above the scramble is not:
 * that table answers "how am I doing right now" with one window per row, this one answers
 * "what happened over the last N solves" with one solve per row. The averages are trailing, so
 * row i's `ao5` is the average of solves i-4..i and reads down the column as the session's
 * shape over time.
 *
 * `unavailable` means the window does not exist yet (fewer solves than it needs) — distinct
 * from `dnf`, which means it exists and the DNF convention voided it.
 */
export interface SolveTimesRow {
  id: string;
  /** 1-based attempt number in chronological order — the same numbering the history uses. */
  attempt: number;
  /** Epoch milliseconds. */
  date: number;
  dnf: boolean;
  plusTwo: boolean;
  /** The recorded total, DNF or not — `dnf` says how to render it. */
  total: number;
  memo: number;
  exec: number;
  mo3: WindowResult;
  ao5: WindowResult;
  ao12: WindowResult;
}

/** The kinds a times-table row carries, in column order. */
const ROW_KINDS: readonly SolveStatKind[] = ['mo3', 'ao5', 'ao12'];

/**
 * Per-solve rows with trailing mo3 / ao5 / ao12, oldest first.
 *
 * The averages go through the same `windowValue` the stats table uses, so the two can never
 * disagree about a DNF: the bottom row's ao5 here is by construction the ao5 cell up there.
 *
 * `limit` bounds how many rows are BUILT, not what the averages see — the sample pass still
 * runs over the whole history, so the oldest returned row's ao12 is the same number it would
 * be without a limit.
 */
export function solveTimesRows(
  entries: readonly SolveEntry[], limit?: number,
): SolveTimesRow[] {
  // Totals only — the memo and exec columns are raw per-solve values, not averaged.
  const samples: StatSample[] = entries.map((e) => (
    e.dnf ? { kind: 'dnf', value: e.totalTime } : { kind: 'value', value: e.totalTime }));

  const start = limit === undefined ? 0 : Math.max(0, entries.length - limit);
  return entries.slice(start).map((entry, offset) => {
    const i = start + offset;
    const windows = {} as Record<'mo3' | 'ao5' | 'ao12', WindowResult>;
    for (const kind of ROW_KINDS) {
      const size = STAT_KIND_WINDOW[kind];
      windows[kind as 'mo3' | 'ao5' | 'ao12'] = i + 1 < size
        ? { kind: 'unavailable' }
        : windowValue(samples.slice(i + 1 - size, i + 1), kind, false);
    }
    return {
      id: entry.id,
      attempt: i + 1,
      date: entry.date,
      dnf: entry.dnf,
      plusTwo: entry.plusTwo,
      total: entry.totalTime,
      memo: entry.memoTime,
      exec: entry.solveTime,
      ...windows,
    };
  });
}
