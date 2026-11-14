/**
 * Applying a decoded backup to the live stores — the counterpart of `BackupTransfer.apply` in
 * `BLDTrainer/Services/BackupTransfer.swift`.
 *
 * Separate from `backupTransfer.ts` on purpose: that file's merge functions are PURE so they can
 * be tested without a store in sight, and this one is the half that necessarily touches all five
 * of them. It exists as a function rather than as view code because there are two callers with
 * very different shapes — the Settings tab's transfer sheet (either mode, sections ticked by
 * hand) and the onboarding guide's "import my configuration" fork (replace, everything the file
 * carries) — and the ordering traps below are not the kind of thing that survives being written
 * out twice.
 *
 * Stores are passed in rather than reached for, so a test can drive the whole thing over
 * memory-backed instances without disturbing the process-wide singletons.
 */

import {
  BACKUP_SECTIONS, emptyImportReport, mergedSolves, mergedTraining,
  type BackupImportMode, type BackupImportReport, type BackupSection, type DecodedBackup,
} from './backupTransfer';
import { timesStorage, type TimesStorage } from './timesStorage';
import { solveTimesStorage, type SolveTimesStorage } from './solveTimesStorage';
import { appSettings, type AppSettings } from '../settings/appSettings';
import { userAlgStore, type UserAlgStore } from '../algs/userAlgStore';
import { userCustomAlgStore, type UserCustomAlgStore } from '../algs/customAlgStore';
import { isCubeColor, isValidOrientationPair } from '../cube/CubeOrientation';
import type { SolveOrder } from '../bld/letters';

export interface BackupTargets {
  settings: AppSettings;
  times: TimesStorage;
  solves: SolveTimesStorage;
  algs: UserAlgStore;
  customAlgs: UserCustomAlgStore;
}

/** The process-wide stores — what both real callers pass. */
export function defaultBackupTargets(): BackupTargets {
  return {
    settings: appSettings(),
    times: timesStorage(),
    solves: solveTimesStorage(),
    algs: userAlgStore(),
    customAlgs: userCustomAlgStore(),
  };
}

export interface BackupApplyResult {
  report: BackupImportReport;
  /**
   * Set when the browser refused to keep what was written — quota, private mode, blocked site
   * data. The in-memory stores hold the import either way, so this is the difference between
   * "imported" and "imported until you reload", and a caller must say so.
   */
  writeError: unknown;
  /** Sections present in the file that the caller chose not to take. */
  skipped: BackupSection[];
}

/**
 * Applies `pending` to `targets` and waits for the write to land.
 *
 * Waiting is the point of the async: replacing the in-memory objects always "succeeds", so a
 * report written before the flush cheerfully claimed thousands of imported solves over a store
 * that kept none of them.
 */
export async function applyBackup(
  pending: DecodedBackup,
  sections: ReadonlySet<BackupSection>,
  mode: BackupImportMode,
  targets: BackupTargets = defaultBackupTargets(),
): Promise<BackupApplyResult> {
  const report = emptyImportReport();
  report.replaced = mode === 'replace';
  const replacing = mode === 'replace';

  if (sections.has('solves') && pending.solves) {
    if (replacing) {
      targets.solves.replaceAll(pending.solves);
      report.solvesAdded = pending.solveCount;
    } else {
      targets.solves.replaceAll(mergedSolves(targets.solves.data, pending.solves, report));
    }
  }

  if (sections.has('training') && pending.training) {
    if (replacing) {
      targets.times.replaceAll(pending.training);
      report.trainingAttemptsAdded = pending.trainingAttemptCount;
    } else {
      targets.times.replaceAll(mergedTraining(targets.times.data, pending.training, report));
    }
  }

  if (sections.has('algsAndSettings') && pending.algs) {
    const payload = pending.algs;
    report.algCasesUpdated = targets.algs.merge(
      payload.mainAlgs ?? {}, payload.altAlgs ?? {}, payload.pendingAlgs ?? {}, replacing);
    report.customAlgsAdded = targets.customAlgs.merge(payload.customAlgs ?? []);
    report.settingsApplied = applySettings(payload, targets.settings, replacing);
  }

  await Promise.all([targets.solves.flush(), targets.times.flush()]);

  return {
    report,
    writeError: targets.solves.lastWriteError ?? targets.times.lastWriteError,
    skipped: BACKUP_SECTIONS.filter((s) => pending.sections.has(s) && !sections.has(s)),
  };
}

/**
 * The scalar half of the `algsAndSettings` section. Returns whether anything landed.
 *
 * Every field is guarded because a backup written by an older build — or by the other app — can
 * legitimately omit any of them, and an absent field must leave the local value alone rather
 * than blanking it.
 */
function applySettings(
  payload: NonNullable<DecodedBackup['algs']>,
  settings: AppSettings,
  replacing: boolean,
): boolean {
  let applied = false;

  if (payload.solveOrder === 'ceec' || payload.solveOrder === 'ecce') {
    settings.solveOrder = payload.solveOrder as SolveOrder;
    applied = true;
  }

  // Top FIRST, then the front, and only when the pair is legal.
  //
  // The order is load-bearing because the guard below tests the incoming front against
  // `settings.topColor` — which must already be the imported one. Front-first would test it
  // against the OLD top and reject a front that is perfectly legal under the new one: importing
  // (red top, white front) onto a (white top, red front) device rejects white as "opposite the
  // top", and the top setter's auto-fix then leaves the front on green. The file said white.
  //
  // Both are CHECKED against the six colours rather than cast. The payload is a JSON file from
  // anywhere — another device, an older build, a hand-edited export — and an unrecognised
  // colour reaching `settings.topColor` throws out of `makeOrientation`, taking down the
  // import (and, once persisted, every later launch) rather than being ignored.
  if (isCubeColor(payload.topColor)) {
    settings.topColor = payload.topColor;
    applied = true;
  }
  if (isCubeColor(payload.frontColor)
      && isValidOrientationPair(settings.topColor, payload.frontColor)) {
    settings.frontColor = payload.frontColor;
    applied = true;
  }

  if (payload.edgeBuffers?.length) { settings.edgeBuffers = payload.edgeBuffers; applied = true; }
  if (payload.cornerBuffers?.length) {
    settings.cornerBuffers = payload.cornerBuffers;
    applied = true;
  }
  if (payload.cornerLetters && Object.keys(payload.cornerLetters).length) {
    settings.cornerLetters = payload.cornerLetters;
    applied = true;
  }
  if (payload.edgeLetters && Object.keys(payload.edgeLetters).length) {
    settings.edgeLetters = payload.edgeLetters;
    applied = true;
  }

  if (payload.memoWords && Object.keys(payload.memoWords).length) {
    if (replacing) settings.memoWords = payload.memoWords;
    else {
      // Key by key: the file fills in pairs this device has no word for, local wording wins
      // every conflict. Memo words are personal, and a merge that overwrote them would be
      // rewriting the user's own memory with someone else's.
      const merged = { ...settings.memoWords };
      for (const [pair, word] of Object.entries(payload.memoWords)) {
        if (merged[pair] === undefined) merged[pair] = word;
      }
      settings.memoWords = merged;
    }
    applied = true;
  }

  return applied;
}
