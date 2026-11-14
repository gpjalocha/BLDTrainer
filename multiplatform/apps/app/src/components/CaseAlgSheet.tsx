/**
 * Every published alg for one case, plus the user's own — the React counterpart of
 * `CaseAlgSheet` in `Views/TrainingMenuView.swift`.
 *
 * The user's algs are hoisted to the top: the main with an orange star, then the alternatives.
 * Tapping a row makes it the main; the Alt button toggles alternative status.
 *
 * A pending question gets its own section at the top. That is what the orange book icon means —
 * an execution matched several published algs and only the user knows which they performed —
 * so answering it is the first thing offered.
 */

import { useMemo } from 'react';
import {
  algDatabase, preferredTableForTraining, stateKey,
  type AlgDBTable, type CubeState, type PieceType,
} from '@bld/core';
import { useAlgDatabase, useUserAlgs } from '../store/algStore';

export function AlgStatusIcon({ status }: { status: 'needsInput' | 'assigned' | 'unassigned' }) {
  const cls = status === 'assigned' ? 'ok' : status === 'needsInput' ? 'needs' : 'none';
  return <span className={`bookicon ${cls}`} title={
    status === 'assigned' ? 'Main alg set'
      : status === 'needsInput' ? 'Waiting on you: which alg did you do?'
        : 'No main alg yet'
  }>📖</span>;
}

export function CaseAlgSheet({
  caseState, pieceType, label, onClose,
}: {
  caseState: CubeState;
  pieceType: PieceType;
  label: string;
  onClose: () => void;
}) {
  const ready = useAlgDatabase();
  const store = useUserAlgs();
  const key = stateKey(caseState);
  const preferred: AlgDBTable = preferredTableForTraining(pieceType);

  const published = useMemo(
    () => (ready ? algDatabase().algsSolving(caseState, preferred) : []),
    // The state object is rebuilt per render by the generators, so key off its identity string.
    [ready, key, preferred],
  );

  const main = store.mainAlg(key);
  const alternatives = store.alternatives(key);
  const pending = store.pendingCandidates(key);
  const mine = new Set(store.allAlgs(key));

  return (
    <div className="stack">
      <section className="panel">
        <div className="row space-between">
          <h2 style={{ margin: 0 }}>{label}</h2>
          <button className="link" onClick={onClose}>Done</button>
        </div>

        {!ready && <p className="hint">Loading the alg database…</p>}

        {pending && (
          <div className="confirm">
            <p>Which of these did you execute?</p>
            {pending.map((alg) => (
              <button
                key={alg}
                className="algrow-btn"
                onClick={() => { store.recordUsage(alg, key); store.clearChoice(key); }}
              >
                <span className="mono">{alg}</span>
              </button>
            ))}
            <button className="link" onClick={() => store.clearChoice(key)}>
              None of these
            </button>
          </div>
        )}
      </section>

      {(main !== null || alternatives.length > 0) && (
        <section className="panel">
          <h2>Your algs</h2>
          {main !== null && (
            <div className="algrow-btn static">
              <span className="badge star">Main</span>
              <span className="mono grow">{main}</span>
              <button className="link" onClick={() => store.setMainAlg(null, key)}>Clear</button>
            </div>
          )}
          {alternatives.map((alg) => (
            <div className="algrow-btn static" key={alg}>
              <span className="badge alt">Alt</span>
              <span className="mono grow">{alg}</span>
              <button className="link" onClick={() => store.setMainAlg(alg, key)}>Make main</button>
              <button className="link" onClick={() => store.removeAlternative(alg, key)}>×</button>
            </div>
          ))}
        </section>
      )}

      <section className="panel">
        <h2>Published ({published.length})</h2>
        {ready && published.length === 0 && (
          <p className="hint">
            The database has no alg for this case. You can still train it — the app learns your
            alg from an execution once it recognises one.
          </p>
        )}
        <div className="alglist">
          {published.map((entry) => (
            <div className={`algrow-btn${mine.has(entry.display) ? ' mine' : ''}`} key={`${entry.table}|${entry.display}`}>
              <button className="mono grow left" onClick={() => store.setMainAlg(entry.display, key)}>
                {entry.display}
              </button>
              <span className="muted small">{entry.table}</span>
              <button
                className="link"
                onClick={() => store.toggleAlternative(entry.display, key)}
              >
                {store.isAlternative(entry.display, key) ? '− Alt' : '+ Alt'}
              </button>
            </div>
          ))}
        </div>
      </section>
    </div>
  );
}
