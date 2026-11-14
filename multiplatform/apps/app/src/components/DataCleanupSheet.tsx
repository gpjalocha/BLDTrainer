/**
 * Bulk outlier removal — the React counterpart of `DataCleanupSheet` in `Views/StatsView.swift`.
 *
 * A seconds cutoff plus a scope, a live count of what would go, and a confirmation. The point is
 * the attempts that are not really attempts: a case left running while the phone was put down,
 * a solve abandoned halfway. One of those drags a case average for hundreds of attempts.
 *
 * The counts come from the same functions that do the deleting (`outlierCount`/`removeOutliers`,
 * `countSlower`/`removeSlower`), so the number shown and the number removed cannot disagree.
 *
 * DNF solves are never counted as slow ones — that rule lives in `countSlower` itself, because a
 * DNF's total is wherever the user stopped rather than a time, and sweeping them up would
 * silently rewrite the accuracy statistics.
 */

import { useMemo, useState } from 'react';
import { SOLVE_TYPE_LABELS, type SolveType } from '@bld/core';
import { useSolves, useTimes } from '../store/appStore';

/** Defaults differ by an order of magnitude because the two things being measured do. */
const DEFAULT_ALG_CUTOFF = 30;
const DEFAULT_SOLVE_CUTOFF = 180;

const ALG_CUTOFFS = [5, 10, 15, 20, 30, 60, 120];
const SOLVE_CUTOFFS = [60, 120, 180, 300, 600, 1200];

type TrainingScope = 'buffer' | 'category' | 'all';
type SolveScope = 'type' | 'all';

export type CleanupTarget =
  | { kind: 'training'; category: string; categoryLabel: string; buffer: string }
  | { kind: 'solves'; type: SolveType };

export function DataCleanupSheet({
  target, onClose,
}: {
  target: CleanupTarget;
  onClose: () => void;
}) {
  const times = useTimes();
  const solves = useSolves();
  const isTraining = target.kind === 'training';

  const [cutoff, setCutoff] = useState(isTraining ? DEFAULT_ALG_CUTOFF : DEFAULT_SOLVE_CUTOFF);
  const [trainingScope, setTrainingScope] = useState<TrainingScope>('buffer');
  const [solveScope, setSolveScope] = useState<SolveScope>('type');
  const [confirming, setConfirming] = useState(false);
  const [removed, setRemoved] = useState<number | null>(null);

  const count = useMemo(() => {
    if (target.kind === 'training') {
      const category = trainingScope === 'all' ? undefined : target.category;
      const buffer = trainingScope === 'buffer' ? target.buffer : undefined;
      return times.outlierCount(cutoff, category, buffer);
    }
    return solves.countSlower(cutoff, solveScope === 'type' ? target.type : undefined);
    // `revision` is what changes when a deletion lands, so the count re-reads after one.
  }, [target, times, times.revision, solves, solves.revision, cutoff, trainingScope, solveScope]);

  const scopeLabel = target.kind === 'training'
    ? trainingScope === 'buffer' ? `${target.categoryLabel} · ${target.buffer}`
      : trainingScope === 'category' ? `all ${target.categoryLabel} buffers`
        : 'all training data'
    : solveScope === 'type' ? SOLVE_TYPE_LABELS[target.type] : 'all solve types';

  const remove = () => {
    const n = target.kind === 'training'
      ? times.removeOutliers(
        cutoff,
        trainingScope === 'all' ? undefined : target.category,
        trainingScope === 'buffer' ? target.buffer : undefined,
      )
      : solves.removeSlower(cutoff, solveScope === 'type' ? target.type : undefined);
    setRemoved(n);
    setConfirming(false);
  };

  return (
    <div className="stack">
      <section className="panel">
        <div className="row space-between">
          <h2 style={{ margin: 0 }}>Clean up outliers</h2>
          <button className="link" onClick={onClose}>Done</button>
        </div>
        <p className="hint">
          {isTraining
            ? 'Deletes individual attempts slower than the cutoff. The case itself stays; only those attempts go, and a case whose last attempt goes disappears with it.'
            : 'Deletes whole solves slower than the cutoff. DNFs are never touched — a DNF total is where you stopped, not a time.'}
        </p>

        <label className="field">
          Slower than
          <select value={String(cutoff)} onChange={(e) => { setCutoff(Number(e.target.value)); setRemoved(null); }}>
            {(isTraining ? ALG_CUTOFFS : SOLVE_CUTOFFS).map((c) => (
              <option key={c} value={String(c)}>{c} s</option>
            ))}
          </select>
        </label>

        <label className="field">
          Scope
          {target.kind === 'training' ? (
            <select
              value={trainingScope}
              onChange={(e) => { setTrainingScope(e.target.value as TrainingScope); setRemoved(null); }}
            >
              <option value="buffer">This buffer ({target.buffer})</option>
              <option value="category">This category ({target.categoryLabel})</option>
              <option value="all">All training data</option>
            </select>
          ) : (
            <select
              value={solveScope}
              onChange={(e) => { setSolveScope(e.target.value as SolveScope); setRemoved(null); }}
            >
              <option value="type">{SOLVE_TYPE_LABELS[target.type]}</option>
              <option value="all">All solve types</option>
            </select>
          )}
        </label>

        <div className="summary" style={{ marginTop: 10 }}>
          <div>
            <span className="k">Would delete</span>
            <span className={`v ${count > 0 ? 'tier-slow' : 'muted'}`}>{count}</span>
          </div>
          <div>
            <span className="k">Scope</span>
            <span className="v small">{scopeLabel}</span>
          </div>
        </div>

        {removed !== null && (
          <p className="hint ok">
            Deleted {removed} {isTraining ? 'attempt' : 'solve'}{removed === 1 ? '' : 's'}.
          </p>
        )}

        {confirming ? (
          <div className="confirm">
            <p>
              Delete {count} {isTraining ? 'attempt' : 'solve'}{count === 1 ? '' : 's'} slower than{' '}
              {cutoff} s in {scopeLabel}? This cannot be undone.
            </p>
            <div className="row">
              <button className="danger" onClick={remove}>Delete {count}</button>
              <button onClick={() => setConfirming(false)}>Cancel</button>
            </div>
          </div>
        ) : (
          <button
            className="danger"
            disabled={count === 0}
            onClick={() => { setConfirming(true); setRemoved(null); }}
            style={{ marginTop: 10 }}
          >
            {count === 0 ? 'Nothing to delete' : `Delete ${count}…`}
          </button>
        )}
      </section>
    </div>
  );
}
