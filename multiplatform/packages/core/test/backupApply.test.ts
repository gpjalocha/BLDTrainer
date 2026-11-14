/**
 * `applyBackup` — the half of the backup import that touches the live stores.
 *
 * It has two callers with different needs: the Settings tab's transfer sheet (either mode,
 * sections ticked by hand) and the onboarding guide's "import my configuration" fork (replace,
 * everything in the file). The properties below are the ones a second hand-written copy in
 * either view would have drifted away from.
 *
 * The stores are memory-backed instances passed in explicitly, so nothing here touches the
 * process-wide singletons.
 */

import { describe, expect, it } from 'vitest';
import { applyBackup, type BackupTargets } from '../src/storage/backupApply';
import {
  BACKUP_SECTIONS, decodeBackup, encodeBackup,
  type BackupAlgPayload, type BackupSection, type DecodedBackup,
} from '../src/storage/backupTransfer';
import { TimesStorage, type TimesData } from '../src/storage/timesStorage';
import { SolveTimesStorage, type SolveData, type SolveEntry } from '../src/storage/solveTimesStorage';
import { AppSettings } from '../src/settings/appSettings';
import { UserAlgStore } from '../src/algs/userAlgStore';
import { UserCustomAlgStore } from '../src/algs/customAlgStore';
import { AlgDatabase } from '../src/algs/algDatabase';
import { memoryKV } from '../src/settings/kv';
import { memoryAsyncKV, type AsyncKV } from '../src/storage/kv';

const ALL = new Set<BackupSection>(BACKUP_SECTIONS);

function targets(solveKV: AsyncKV = memoryAsyncKV()): BackupTargets {
  return {
    settings: new AppSettings(memoryKV()),
    times: new TimesStorage(memoryAsyncKV()),
    solves: new SolveTimesStorage(solveKV),
    algs: new UserAlgStore(memoryKV()),
    customAlgs: new UserCustomAlgStore(memoryKV(), new AlgDatabase()),
  };
}

function solve(id: string, date: number): SolveEntry {
  return {
    id, scramble: "R U R' U'", memoTime: 10, solveTime: 20, totalTime: 30,
    dnf: false, plusTwo: false, date, movesCompact: 'URur', moveDeltasMs: [10000, 200, 200, 200],
  };
}

function backup(algs: BackupAlgPayload, solves: SolveData = {}, training: TimesData = {}): DecodedBackup {
  return decodeBackup(JSON.stringify(encodeBackup(ALL, { solves, training, algs })));
}

describe('applyBackup — the onboarding fork (replace, every section)', () => {
  it('takes the settings a first-run device has no opinion about', async () => {
    const t = targets();
    const file = backup({
      solveOrder: 'ecce',
      edgeBuffers: ['UF'],
      cornerBuffers: ['UFR'],
      memoWords: { AB: 'abelard' },
    });

    const { report } = await applyBackup(file, ALL, 'replace', t);

    expect(report.settingsApplied).toBe(true);
    expect(t.settings.solveOrder).toBe('ecce');
    // The whole point of the guide: the shipped nine-buffer float order is REPLACED, not
    // merged with, so an imported one-buffer setup does not come out nine buffers long.
    expect(t.settings.edgeBuffers).toEqual(['UF']);
    expect(t.settings.cornerBuffers).toEqual(['UFR']);
    expect(t.settings.memoWords).toEqual({ AB: 'abelard' });
  });

  it('carries solves and training attempts across', async () => {
    const t = targets();
    const file = backup({}, { normal: [solve('a', 1_700_000_000_000)] }, {
      'corners BLD': { UFR: { AB: {
        reaction: [0.4], execTime: [1.6], totalTime: [2], tps: [5], fluency: [0.8],
        timestamps: [1_700_000_000_000],
      } } },
    });

    const { report } = await applyBackup(file, ALL, 'replace', t);

    expect(report.solvesAdded).toBe(1);
    expect(report.trainingAttemptsAdded).toBe(1);
    expect(t.solves.data.normal).toHaveLength(1);
    expect(t.times.data['corners BLD']!.UFR!.AB!.totalTime).toEqual([2]);
  });
});

describe('applyBackup — orientation', () => {
  it('lands a legal imported pair exactly, top before front', async () => {
    const t = targets();
    // The default is white top / red front, so the imported front (white) is the OLD top's
    // own colour: guarded against the old top it would be rejected, and the top setter's
    // auto-fix would leave the front on green.
    expect(t.settings.topColor).toBe('white');

    await applyBackup(backup({ topColor: 'red', frontColor: 'white' }), ALL, 'replace', t);

    expect(t.settings.topColor).toBe('red');
    expect(t.settings.frontColor).toBe('white');
  });

  it('ignores a colour that is not a colour, rather than throwing mid-import', async () => {
    const t = targets();

    // The payload is a JSON file from anywhere — another device, an older build, a hand-edited
    // export. An unrecognised colour used to reach `makeOrientation` and throw, which failed
    // the import part-way through with the solves already replaced.
    const { report } = await applyBackup(
      backup({ topColor: 'purple', frontColor: 'chartreuse', solveOrder: 'ecce' }),
      ALL, 'replace', t);

    expect(report.settingsApplied).toBe(true);
    expect(t.settings.solveOrder).toBe('ecce');
    expect(t.settings.topColor).toBe('white');
    expect(t.settings.frontColor).toBe('red');
  });

  it('never leaves an illegal orientation, whatever the file says', async () => {
    const t = targets();

    await applyBackup(backup({ topColor: 'green', frontColor: 'blue' }), ALL, 'replace', t);

    // Blue is green's opposite — not an orientation. The top still lands; the front falls back
    // to a valid one rather than being taken on trust.
    expect(t.settings.topColor).toBe('green');
    expect(['green', 'blue']).not.toContain(t.settings.frontColor);
  });
});

describe('applyBackup — fields a file omits', () => {
  it('leaves settings the payload does not mention alone', async () => {
    const t = targets();
    t.settings.edgeBuffers = ['UF', 'UB'];
    t.settings.solveOrder = 'ecce';

    // A backup written by an older build, or by the other app, can legitimately omit anything.
    const { report } = await applyBackup(backup({ memoWords: { AB: 'abelard' } }), ALL, 'replace', t);

    expect(report.settingsApplied).toBe(true);
    expect(t.settings.edgeBuffers).toEqual(['UF', 'UB']);
    expect(t.settings.solveOrder).toBe('ecce');
  });

  it('reports nothing applied for a payload with no settings at all', async () => {
    const t = targets();
    const { report } = await applyBackup(backup({}), ALL, 'replace', t);
    expect(report.settingsApplied).toBe(false);
  });
});

describe('applyBackup — merge mode', () => {
  it('fills in memo words the device lacks and keeps the local wording', async () => {
    const t = targets();
    t.settings.memoWords = { AB: 'mine' };

    await applyBackup(backup({ memoWords: { AB: 'theirs', AC: 'acorn' } }), ALL, 'merge', t);

    // Memo words are one person's private associations; a merge that overwrote them would be
    // rewriting the user's own memory with someone else's.
    expect(t.settings.memoWords).toEqual({ AB: 'mine', AC: 'acorn' });
  });

  it('is idempotent over solves — the same file twice adds nothing the second time', async () => {
    const t = targets();
    const file = backup({}, { normal: [solve('a', 1), solve('b', 2)] });

    const first = await applyBackup(file, ALL, 'merge', t);
    const second = await applyBackup(file, ALL, 'merge', t);

    expect(first.report.solvesAdded).toBe(2);
    expect(second.report.solvesAdded).toBe(0);
    expect(second.report.solvesSkipped).toBe(2);
    expect(t.solves.data.normal).toHaveLength(2);
  });
});

describe('applyBackup — reporting', () => {
  it('surfaces a refused write instead of reporting success over nothing', async () => {
    const refusing: AsyncKV = {
      get: async () => null,
      set: async () => { throw new Error('QuotaExceededError'); },
      remove: async () => undefined,
    };
    const t = targets(refusing);

    const { writeError } = await applyBackup(
      backup({}, { normal: [solve('a', 1)] }), ALL, 'replace', t);

    // The in-memory store holds the import either way, so without this the report cheerfully
    // claimed thousands of solves over a store that kept none of them.
    expect(String(writeError)).toContain('QuotaExceededError');
  });

  it('names sections that are in the file but were not taken', async () => {
    const t = targets();
    const file = backup({ solveOrder: 'ecce' }, { normal: [solve('a', 1)] });

    const { skipped } = await applyBackup(
      file, new Set<BackupSection>(['solves']), 'replace', t);

    expect(skipped).toEqual(['training', 'algsAndSettings']);
    expect(t.settings.solveOrder).toBe('ceec');
  });
});
