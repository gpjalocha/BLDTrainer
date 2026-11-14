/**
 * Port of `BLDTrainerTests/BackupTransferTests.swift`.
 *
 * The merge functions are pure, which is what lets these run without touching the shared stores.
 * The properties that matter: importing the same file twice adds nothing the second time, and
 * neither device loses what it recorded since the last exchange.
 *
 * The file round trip is also load-bearing beyond this app: the Swift build writes ISO-8601
 * dates, so a timestamp that does not survive encode/decode exactly makes the training merge
 * unable to match attempts at all.
 */

import { describe, expect, it } from 'vitest';
import {
  BackupFormatError, decodeBackup, emptyImportReport, encodeBackup, importReportLines,
  mergedSolves, mergedTraining, type BackupSection,
} from '../src/storage/backupTransfer';
import type { TimesData, TimingEntryData } from '../src/storage/timesStorage';
import type { SolveData, SolveEntry } from '../src/storage/solveTimesStorage';

function solve(id: string, date: number, total = 30): SolveEntry {
  return {
    id, scramble: "R U R' U'", memoTime: 10, solveTime: total - 10, totalTime: total,
    dnf: false, plusTwo: false, date, movesCompact: 'URur', moveDeltasMs: [10000, 200, 200, 200],
  };
}

function entry(attempts: { total: number; ts: number }[]): TimingEntryData {
  return {
    reaction: attempts.map(() => 0.5),
    execTime: attempts.map((a) => a.total - 0.5),
    totalTime: attempts.map((a) => a.total),
    tps: attempts.map(() => 5),
    fluency: attempts.map(() => 0.8),
    timestamps: attempts.map((a) => a.ts),
  };
}

const ALL_SECTIONS = new Set<BackupSection>(['solves', 'training', 'algsAndSettings']);

describe('solve merge', () => {
  it('unions by id and is idempotent', () => {
    const existing: SolveData = { normal: [solve('a', 1000), solve('b', 2000)] };
    const incoming: SolveData = { normal: [solve('b', 2000), solve('c', 3000)] };

    const report = emptyImportReport();
    const once = mergedSolves(existing, incoming, report);
    expect(once.normal!.map((e) => e.id)).toEqual(['a', 'b', 'c']);
    expect(report.solvesAdded).toBe(1);
    expect(report.solvesSkipped).toBe(1);

    const report2 = emptyImportReport();
    const twice = mergedSolves(once, incoming, report2);
    expect(twice.normal!.length).toBe(3);
    expect(report2.solvesAdded, 'a second import must add nothing').toBe(0);
  });

  it('re-sorts a touched type chronologically', () => {
    // Attempt numbers and the rolling stat windows read the array as chronological, so an
    // interleaved import has to land in date order, not append order.
    const existing: SolveData = { normal: [solve('a', 1000), solve('c', 3000)] };
    const incoming: SolveData = { normal: [solve('b', 2000)] };
    const merged = mergedSolves(existing, incoming, emptyImportReport());
    expect(merged.normal!.map((e) => e.id)).toEqual(['a', 'b', 'c']);
  });

  it('leaves an untouched type alone', () => {
    const existing: SolveData = { normal: [solve('a', 1000)], cornersOnly: [solve('x', 500)] };
    const merged = mergedSolves(existing, { normal: [solve('a', 1000)] }, emptyImportReport());
    expect(merged.cornersOnly!.map((e) => e.id)).toEqual(['x']);
  });
});

describe('training merge', () => {
  it('takes a case this device has never trained, whole', () => {
    const report = emptyImportReport();
    const merged = mergedTraining(
      {},
      { 'corners BLD': { UFR: { AJ: entry([{ total: 2, ts: 1000 }, { total: 3, ts: 2000 }]) } } },
      report,
    );
    expect(merged['corners BLD']!.UFR!.AJ!.totalTime).toEqual([2, 3]);
    expect(report.trainingCasesAdded).toBe(1);
    expect(report.trainingAttemptsAdded).toBe(2);
  });

  it('unions a shared case by timestamp and is idempotent', () => {
    const existing: TimesData = {
      'corners BLD': { UFR: { AJ: entry([{ total: 2, ts: 1000 }]) } },
    };
    const incoming: TimesData = {
      'corners BLD': { UFR: { AJ: entry([{ total: 2, ts: 1000 }, { total: 4, ts: 3000 }]) } },
    };
    const report = emptyImportReport();
    const once = mergedTraining(existing, incoming, report);
    expect(once['corners BLD']!.UFR!.AJ!.totalTime).toEqual([2, 4]);
    expect(report.trainingAttemptsAdded).toBe(1);

    const report2 = emptyImportReport();
    const twice = mergedTraining(once, incoming, report2);
    expect(twice['corners BLD']!.UFR!.AJ!.totalTime).toEqual([2, 4]);
    expect(report2.trainingAttemptsAdded).toBe(0);
  });

  it('interleaves an older imported attempt chronologically', () => {
    const existing: TimesData = {
      'corners BLD': { UFR: { AJ: entry([{ total: 3, ts: 3000 }]) } },
    };
    const incoming: TimesData = {
      'corners BLD': { UFR: { AJ: entry([{ total: 1, ts: 1000 }]) } },
    };
    const merged = mergedTraining(existing, incoming, emptyImportReport());
    const e = merged['corners BLD']!.UFR!.AJ!;
    expect(e.totalTime).toEqual([1, 3]);
    expect(e.timestamps).toEqual([1000, 3000]);
  });

  it('reports an untimestamped attempt in a shared case rather than duplicating it', () => {
    // The end-aligned arrays are how legacy data looks: fewer timestamps than attempts.
    const legacy: TimingEntryData = {
      reaction: [0.5, 0.5], execTime: [1, 2], totalTime: [1.5, 2.5],
      tps: [5, 5], fluency: [null, 0.8], timestamps: [4000],
    };
    const report = emptyImportReport();
    const merged = mergedTraining(
      { 'corners BLD': { UFR: { AJ: entry([{ total: 2, ts: 1000 }]) } } },
      { 'corners BLD': { UFR: { AJ: legacy } } },
      report,
    );
    // Only the timestamped one came across.
    expect(merged['corners BLD']!.UFR!.AJ!.totalTime).toEqual([2, 2.5]);
    expect(report.trainingAttemptsUnmatched).toBe(1);
    expect(report.trainingAttemptsAdded).toBe(1);
  });

  it('does not mutate the caller data', () => {
    const existing: TimesData = {
      'corners BLD': { UFR: { AJ: entry([{ total: 2, ts: 1000 }]) } },
    };
    mergedTraining(
      existing,
      { 'corners BLD': { UFR: { AJ: entry([{ total: 4, ts: 3000 }]) } } },
      emptyImportReport(),
    );
    expect(existing['corners BLD']!.UFR!.AJ!.totalTime).toEqual([2]);
  });
});

describe('file round trip', () => {
  const sources = {
    solves: { normal: [solve('a', 1_700_000_000_123)] } as SolveData,
    training: {
      'corners BLD': { UFR: { AJ: entry([{ total: 2.5, ts: 1_700_000_000_456 }]) } },
    } as TimesData,
    algs: {
      mainAlgs: { 'k1': "R U R' U'" },
      altAlgs: { 'k1': ["x' R U R' U' x"] },
      pendingAlgs: {},
      customAlgs: [],
      solveOrder: 'ceec',
      topColor: 'white',
      frontColor: 'red',
      edgeBuffers: ['UF'],
      cornerBuffers: ['UFR'],
      cornerLetters: { UBL: 'A' },
      edgeLetters: { UB: 'A' },
      memoWords: { AJ: 'ajar' },
    },
  };

  it('preserves timestamps exactly', () => {
    // Anything less and the training merge cannot match attempts at all.
    const file = encodeBackup(ALL_SECTIONS, sources);
    const decoded = decodeBackup(JSON.stringify(file));
    expect(decoded.solves!.normal![0]!.date).toBe(1_700_000_000_123);
    expect(decoded.training!['corners BLD']!.UFR!.AJ!.timestamps).toEqual([1_700_000_000_456]);
  });

  it('writes ISO-8601 dates, as the Swift app does', () => {
    const file = encodeBackup(ALL_SECTIONS, sources);
    expect(file.solves!.normal![0]!.date).toMatch(/^\d{4}-\d{2}-\d{2}T/);
    expect(file.training!['corners BLD']!.UFR!.AJ!.timestamps![0]).toMatch(/^\d{4}-\d{2}-\d{2}T/);
  });

  it('carries every section and its counts', () => {
    const decoded = decodeBackup(JSON.stringify(encodeBackup(ALL_SECTIONS, sources)));
    expect([...decoded.sections].sort()).toEqual(['algsAndSettings', 'solves', 'training']);
    expect(decoded.solveCount).toBe(1);
    expect(decoded.trainingAttemptCount).toBe(1);
    expect(decoded.trainingCaseCount).toBe(1);
    expect(decoded.algs!.mainAlgs!['k1']).toBe("R U R' U'");
  });

  it('omits sections the user did not pick', () => {
    const decoded = decodeBackup(
      JSON.stringify(encodeBackup(new Set<BackupSection>(['solves']), sources)));
    expect([...decoded.sections]).toEqual(['solves']);
    expect(decoded.training).toBeNull();
    expect(decoded.algs).toBeNull();
  });

  it('refuses a newer format rather than half-reading it', () => {
    const file = encodeBackup(ALL_SECTIONS, sources);
    const bumped = JSON.stringify({ ...file, format: 99 });
    expect(() => decodeBackup(bumped)).toThrow(BackupFormatError);
  });

  it('refuses a file that is not a backup', () => {
    expect(() => decodeBackup('not json at all')).toThrow(BackupFormatError);
    expect(() => decodeBackup('{"hello":1}')).toThrow(BackupFormatError);
  });
});

describe('import report', () => {
  it('says so when there is nothing new', () => {
    expect(importReportLines(emptyImportReport())).toEqual(['Nothing new to import.']);
  });

  it('mentions unmatched legacy attempts and how to take them', () => {
    const r = emptyImportReport();
    r.trainingAttemptsUnmatched = 3;
    expect(importReportLines(r).join(' ')).toContain('Replace');
  });
});
