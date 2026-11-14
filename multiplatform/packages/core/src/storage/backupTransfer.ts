/**
 * Port of `BLDTrainer/Services/BackupTransfer.swift` — everything the app records, in one JSON
 * file that crosses between devices AND between the Swift app and this one.
 *
 * That cross-app compatibility is the whole reason this file is fussy about representation.
 * Swift encodes the backup with `.iso8601` dates, while both apps store epoch milliseconds
 * internally, so dates are converted at the file boundary in both directions. Training times are
 * keyed by CANONICAL letters, so importing another device's history is safe even when the two
 * use different lettering schemes.
 *
 * `mergedSolves` / `mergedTraining` are PURE (dictionary in, dictionary out) precisely so they
 * can be tested without touching the shared stores.
 */

import {
  appendAttempt, emptyTimingEntry, sortAttemptsByTimestamp, type TimesData, type TimingEntryData,
} from './timesStorage';
import type { SolveData, SolveEntry } from './solveTimesStorage';
import type { CustomAlgEntry } from '../algs/customAlgStore';

export type BackupSection = 'solves' | 'training' | 'algsAndSettings';

export const BACKUP_SECTIONS: readonly BackupSection[] = ['solves', 'training', 'algsAndSettings'];

export const BACKUP_SECTION_TITLES: Readonly<Record<BackupSection, string>> = {
  solves: 'Solves',
  training: 'Training times',
  algsAndSettings: 'Algs & settings',
};

export const BACKUP_SECTION_DETAILS: Readonly<Record<BackupSection, string>> = {
  solves:
    'Full solves of every type (normal, corners only, edges only) with their raw move streams, '
    + 'so reconstructions come across too.',
  training:
    'Every recorded alg attempt: corners, edges, LTCT, parity, 3-twists, 2-twists, e-flips.',
  algsAndSettings:
    'Your main algs and custom algs, plus lettering scheme, memo words, buffers, solving '
    + 'orientation and solving order.',
};

export type BackupImportMode = 'merge' | 'replace';

/** Bump when the payload shape changes incompatibly; decoding refuses newer formats. */
export const BACKUP_FORMAT = 1;

export interface BackupAlgPayload {
  mainAlgs?: Record<string, string>;
  /** Optional so a file written before alternatives existed still decodes. */
  altAlgs?: Record<string, string[]>;
  pendingAlgs?: Record<string, string[]>;
  customAlgs?: CustomAlgEntry[];
  solveOrder?: string;
  topColor?: string;
  frontColor?: string;
  edgeBuffers?: string[];
  cornerBuffers?: string[];
  cornerLetters?: Record<string, string>;
  edgeLetters?: Record<string, string>;
  memoWords?: Record<string, string>;
}

/**
 * The on-the-wire shape, with ISO-8601 dates — byte-compatible with the Swift app's file.
 * Sections the user did not pick are absent, so a file always describes exactly what it carries.
 */
export interface BackupFileJSON {
  format: number;
  appVersion?: string;
  exportedAt: string;
  solves?: Record<string, (Omit<SolveEntry, 'date'> & { date: string })[]>;
  training?: Record<string, Record<string, Record<string, TimingEntryJSON>>>;
  algs?: BackupAlgPayload;
}

interface TimingEntryJSON {
  reaction?: number[];
  execTime?: number[];
  totalTime?: number[];
  tps?: number[];
  fluency?: (number | null)[];
  /** ISO-8601, end-aligned — legacy attempts have none. */
  timestamps?: string[];
}

export interface BackupImportReport {
  solvesAdded: number;
  solvesSkipped: number;
  trainingAttemptsAdded: number;
  trainingCasesAdded: number;
  /**
   * Attempts recorded before per-attempt timestamps existed, in a case this device already has.
   * They cannot be matched against local attempts, so a merge leaves them out rather than
   * risking duplicates — Replace takes them. Never a loss on the source device.
   */
  trainingAttemptsUnmatched: number;
  algCasesUpdated: number;
  customAlgsAdded: number;
  settingsApplied: boolean;
  replaced: boolean;
}

export function emptyImportReport(): BackupImportReport {
  return {
    solvesAdded: 0, solvesSkipped: 0, trainingAttemptsAdded: 0, trainingCasesAdded: 0,
    trainingAttemptsUnmatched: 0, algCasesUpdated: 0, customAlgsAdded: 0,
    settingsApplied: false, replaced: false,
  };
}

export function importReportLines(r: BackupImportReport): string[] {
  const out: string[] = [];
  if (r.replaced) {
    if (r.solvesAdded > 0 || r.solvesSkipped > 0) out.push(`Solves replaced: ${r.solvesAdded}`);
    if (r.trainingAttemptsAdded > 0) out.push(`Training attempts replaced: ${r.trainingAttemptsAdded}`);
  } else {
    if (r.solvesAdded > 0) out.push(`Solves added: ${r.solvesAdded}`);
    if (r.solvesSkipped > 0) out.push(`Solves already here: ${r.solvesSkipped}`);
    if (r.trainingAttemptsAdded > 0) {
      out.push(`Training attempts added: ${r.trainingAttemptsAdded}`
        + (r.trainingCasesAdded > 0 ? ` (${r.trainingCasesAdded} new cases)` : ''));
    }
    if (r.trainingAttemptsUnmatched > 0) {
      out.push(`Skipped ${r.trainingAttemptsUnmatched} old attempts with no timestamp — `
        + 'use Replace to take them.');
    }
  }
  if (r.algCasesUpdated > 0) out.push(`Alg cases updated: ${r.algCasesUpdated}`);
  if (r.customAlgsAdded > 0) out.push(`Custom algs added: ${r.customAlgsAdded}`);
  if (r.settingsApplied) out.push('Settings applied.');
  if (!out.length) out.push('Nothing new to import.');
  return out;
}

export class BackupFormatError extends Error {}

// MARK: - Date conversion at the file boundary

function toISO(ms: number): string {
  return new Date(ms).toISOString();
}

function fromISO(iso: string): number | null {
  const ms = Date.parse(iso);
  return Number.isNaN(ms) ? null : ms;
}

// MARK: - Encode

export interface BackupSources {
  solves: SolveData;
  training: TimesData;
  algs: BackupAlgPayload;
}

export function encodeBackup(
  sections: ReadonlySet<BackupSection>, sources: BackupSources, appVersion?: string,
): BackupFileJSON {
  const file: BackupFileJSON = {
    format: BACKUP_FORMAT,
    appVersion,
    exportedAt: toISO(Date.now()),
  };
  if (sections.has('solves')) {
    file.solves = {};
    for (const [type, entries] of Object.entries(sources.solves)) {
      file.solves[type] = entries.map((e) => ({ ...e, date: toISO(e.date) }));
    }
  }
  if (sections.has('training')) {
    file.training = {};
    for (const [category, buffers] of Object.entries(sources.training)) {
      const catOut: Record<string, Record<string, TimingEntryJSON>> = {};
      for (const [buffer, pairs] of Object.entries(buffers)) {
        const bufOut: Record<string, TimingEntryJSON> = {};
        for (const [pair, entry] of Object.entries(pairs)) {
          bufOut[pair] = { ...entry, timestamps: entry.timestamps.map(toISO) };
        }
        catOut[buffer] = bufOut;
      }
      file.training[category] = catOut;
    }
  }
  if (sections.has('algsAndSettings')) file.algs = sources.algs;
  return file;
}

/** A stable, human-scannable filename carrying the date, so exports do not collide. */
export function backupFileName(at: number = Date.now()): string {
  const d = new Date(at);
  const p = (n: number) => String(n).padStart(2, '0');
  return `BLDTrainer-${d.getFullYear()}-${p(d.getMonth() + 1)}-${p(d.getDate())}`
    + `-${p(d.getHours())}${p(d.getMinutes())}.json`;
}

// MARK: - Decode

export interface DecodedBackup {
  file: BackupFileJSON;
  solves: SolveData | null;
  training: TimesData | null;
  algs: BackupAlgPayload | null;
  sections: Set<BackupSection>;
  solveCount: number;
  trainingAttemptCount: number;
  trainingCaseCount: number;
}

export function decodeBackup(text: string): DecodedBackup {
  let file: BackupFileJSON;
  try {
    file = JSON.parse(text) as BackupFileJSON;
  } catch {
    throw new BackupFormatError("This file isn't a BLDTrainer backup (or it's damaged).");
  }
  if (!file || typeof file !== 'object' || typeof file.format !== 'number') {
    throw new BackupFormatError("This file isn't a BLDTrainer backup (or it's damaged).");
  }
  if (file.format > BACKUP_FORMAT) {
    throw new BackupFormatError(
      `This backup was made by a newer version of BLDTrainer (format ${file.format}). `
      + 'Update the app first.');
  }

  let solves: SolveData | null = null;
  if (file.solves) {
    solves = {};
    for (const [type, entries] of Object.entries(file.solves)) {
      solves[type] = entries.map((e) => ({ ...e, date: fromISO(e.date) ?? 0 }));
    }
  }

  let training: TimesData | null = null;
  if (file.training) {
    training = {};
    for (const [category, buffers] of Object.entries(file.training)) {
      const catOut: Record<string, Record<string, TimingEntryData>> = {};
      for (const [buffer, pairs] of Object.entries(buffers)) {
        const bufOut: Record<string, TimingEntryData> = {};
        for (const [pair, entry] of Object.entries(pairs)) {
          bufOut[pair] = {
            reaction: entry.reaction ?? [],
            execTime: entry.execTime ?? [],
            totalTime: entry.totalTime ?? [],
            tps: entry.tps ?? [],
            fluency: entry.fluency ?? [],
            // A timestamp that will not parse is dropped rather than turned into 1970 — the
            // merge treats a missing one as "unmatched", which is the honest outcome.
            timestamps: (entry.timestamps ?? [])
              .map(fromISO).filter((v): v is number => v !== null),
          };
        }
        catOut[buffer] = bufOut;
      }
      training[category] = catOut;
    }
  }

  const sections = new Set<BackupSection>();
  if (solves) sections.add('solves');
  if (training) sections.add('training');
  if (file.algs) sections.add('algsAndSettings');

  const solveCount = Object.values(solves ?? {}).reduce((n, l) => n + l.length, 0);
  let trainingAttemptCount = 0;
  let trainingCaseCount = 0;
  for (const buffers of Object.values(training ?? {})) {
    for (const pairs of Object.values(buffers)) {
      for (const entry of Object.values(pairs)) {
        trainingAttemptCount += entry.totalTime.length;
        trainingCaseCount++;
      }
    }
  }

  return {
    file, solves, training, algs: file.algs ?? null, sections,
    solveCount, trainingAttemptCount, trainingCaseCount,
  };
}

// MARK: - Merge (pure)

/**
 * Solves carry a stable id, so merging is an exact union by it — re-importing the same file
 * twice can never duplicate a solve. Touched types are re-sorted by date, because attempt
 * numbers and the rolling stat windows read the array as chronological.
 */
export function mergedSolves(
  existing: SolveData, incoming: SolveData, report: BackupImportReport,
): SolveData {
  const out: SolveData = { ...existing };
  for (const [type, entries] of Object.entries(incoming)) {
    const merged = (out[type] ?? []).slice();
    const known = new Set(merged.map((e) => e.id));
    let appended = false;
    for (const entry of entries) {
      if (known.has(entry.id)) {
        report.solvesSkipped++;
      } else {
        merged.push(entry);
        known.add(entry.id);
        report.solvesAdded++;
        appended = true;
      }
    }
    if (appended) {
      merged.sort((a, b) => a.date - b.date);
      out[type] = merged;
    }
  }
  return out;
}

/** Attempt timestamps are matched at millisecond resolution, as in the Swift original. */
function millisecondKey(ms: number): number {
  return Math.round(ms);
}

/**
 * Per-case union of attempt histories.
 *
 * A case this device has never trained is taken WHOLE (pre-timestamp attempts included); in a
 * case it already has, attempts are matched by timestamp, so re-importing adds nothing and
 * attempts recorded on either device since the last exchange all survive. Untimestamped attempts
 * in a shared case cannot be matched and are counted as unmatched rather than duplicated.
 */
export function mergedTraining(
  existing: TimesData, incoming: TimesData, report: BackupImportReport,
): TimesData {
  // Deep-ish copy: entries are mutated below, so the caller's data must not be.
  const out: TimesData = {};
  for (const [category, buffers] of Object.entries(existing)) {
    const catOut: Record<string, Record<string, TimingEntryData>> = {};
    for (const [buffer, pairs] of Object.entries(buffers)) {
      const bufOut: Record<string, TimingEntryData> = {};
      for (const [pair, entry] of Object.entries(pairs)) {
        bufOut[pair] = {
          reaction: entry.reaction.slice(),
          execTime: entry.execTime.slice(),
          totalTime: entry.totalTime.slice(),
          tps: entry.tps.slice(),
          fluency: entry.fluency.slice(),
          timestamps: entry.timestamps.slice(),
        };
      }
      catOut[buffer] = bufOut;
    }
    out[category] = catOut;
  }

  const endAligned = <T>(array: readonly T[], total: number, index: number): T | undefined => {
    const offset = index - (total - array.length);
    return offset >= 0 && offset < array.length ? array[offset] : undefined;
  };

  for (const [category, buffers] of Object.entries(incoming)) {
    for (const [buffer, pairs] of Object.entries(buffers)) {
      for (const [pair, incomingEntry] of Object.entries(pairs)) {
        const entry = out[category]?.[buffer]?.[pair];
        if (!entry) {
          ((out[category] ??= {})[buffer] ??= {})[pair] = {
            reaction: incomingEntry.reaction.slice(),
            execTime: incomingEntry.execTime.slice(),
            totalTime: incomingEntry.totalTime.slice(),
            tps: incomingEntry.tps.slice(),
            fluency: incomingEntry.fluency.slice(),
            timestamps: incomingEntry.timestamps.slice(),
          };
          report.trainingAttemptsAdded += incomingEntry.totalTime.length;
          report.trainingCasesAdded++;
          continue;
        }

        const known = new Set(entry.timestamps.map(millisecondKey));
        const total = incomingEntry.totalTime.length;
        let added = 0;
        for (let i = 0; i < total; i++) {
          const ts = endAligned(incomingEntry.timestamps, total, i);
          if (ts === undefined) {
            report.trainingAttemptsUnmatched++;
            continue;
          }
          const key = millisecondKey(ts);
          if (known.has(key)) continue;
          known.add(key);
          appendAttempt(entry, {
            reaction: endAligned(incomingEntry.reaction, total, i) ?? 0,
            exec: endAligned(incomingEntry.execTime, total, i) ?? 0,
            total: incomingEntry.totalTime[i]!,
            tps: endAligned(incomingEntry.tps, total, i) ?? 0,
            fluency: endAligned(incomingEntry.fluency, total, i) ?? null,
            timestamp: ts,
          });
          added++;
        }
        if (added > 0) {
          sortAttemptsByTimestamp(entry);
          report.trainingAttemptsAdded += added;
        }
      }
    }
  }
  return out;
}

/** Re-exported so a caller building a fresh case does not need the storage module. */
export { emptyTimingEntry };
