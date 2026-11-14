/**
 * The Stats tab's "Solves" mode — the React counterpart of `Views/SolveHistoryView.swift`.
 *
 * A sortable table of recorded solves; tapping one opens its reconstruction. Rows are
 * precomputed once per render, and TPS comes from `movesCompact.length` (one character per
 * move) rather than by decoding the stream — never decode inside a comparator.
 *
 * Deleting is confirmed rather than immediate. Swift gets that for free from swipe-to-delete,
 * which is its own confirmation; a `×` in a dense table is one mis-tap away from losing a solve
 * that cannot be recovered.
 */

import { useEffect, useMemo, useState } from 'react';
import {
  SOLVE_TYPE_LABELS, appSettings,
  type SolveEntry, type SolveType,
} from '@bld/core';
import { useSolves } from '../store/appStore';
import { DataCleanupSheet } from './DataCleanupSheet';
import { SolveReconstruction } from './SolveReconstruction';

type SortColumn = 'attempt' | 'total' | 'memo' | 'exec' | 'tps';

interface Row {
  entry: SolveEntry;
  attempt: number;
  tps: number | null;
}

function fmt(v: number | null): string {
  return v === null ? '–' : v.toFixed(2);
}

export interface SolveHistoryListProps {
  /**
   * Which solve type to open on — supplied when the Stats tab was reached from the Solve tab,
   * so the history shows the type the user was just timing. Seeds the picker; it stays the
   * user's to change from there.
   */
  initialType?: SolveType;
  /**
   * Raised while a reconstruction is open. The reconstruction lays itself out on a wider
   * level than the rest of the app (`.wide-level`), and the category picker its host renders
   * above it would otherwise sit visibly narrower than the screen it introduces.
   */
  onViewingSolveChange?: (viewing: boolean) => void;
}

export function SolveHistoryList({
  initialType, onViewingSolveChange,
}: SolveHistoryListProps = {}) {
  const storage = useSolves();
  const settings = appSettings();
  const [type, setType] = useState<SolveType>(initialType ?? 'normal');
  const [sort, setSort] = useState<SortColumn>('attempt');
  const [sortDesc, setSortDesc] = useState(true);
  const [open, setOpen] = useState<string | null>(null);
  const [confirmDelete, setConfirmDelete] = useState<Row | null>(null);
  const [cleanup, setCleanup] = useState(false);

  const rows = useMemo<Row[]>(() => storage.entries(type).map((entry, i) => ({
    entry,
    attempt: i + 1,
    tps: entry.movesCompact && entry.solveTime > 0
      ? entry.movesCompact.length / entry.solveTime
      : null,
  })), [storage, storage.revision, type]);

  const sorted = useMemo(() => {
    const value = (r: Row): number | null => {
      switch (sort) {
        case 'attempt': return r.attempt;
        // A DNF has no sortable total — where the user stopped is not a time — so it sinks.
        case 'total': return r.entry.dnf ? null : r.entry.totalTime;
        case 'memo': return r.entry.memoTime;
        case 'exec': return r.entry.solveTime;
        default: return r.tps;
      }
    };
    const out = rows.slice();
    out.sort((a, b) => {
      const av = value(a);
      const bv = value(b);
      if (av === null && bv === null) return a.attempt - b.attempt;
      if (av === null) return 1;
      if (bv === null) return -1;
      return av - bv;
    });
    return sortDesc ? out.reverse() : out;
  }, [rows, sort, sortDesc]);

  const toggleSort = (c: SortColumn) => {
    if (sort === c) setSortDesc(!sortDesc);
    else { setSort(c); setSortDesc(c !== 'attempt'); }
  };

  const openEntry = open ? rows.find((r) => r.entry.id === open)?.entry : undefined;
  useEffect(() => { onViewingSolveChange?.(openEntry !== undefined); },
    [openEntry, onViewingSolveChange]);
  if (openEntry) {
    return (
      <SolveReconstruction
        entry={openEntry}
        solveType={type}
        buffers={settings.buffers}
        orientation={settings.orientation}
        onClose={() => setOpen(null)}
      />
    );
  }

  if (cleanup) {
    return <DataCleanupSheet target={{ kind: 'solves', type }} onClose={() => setCleanup(false)} />;
  }

  return (
    <div className="stack">
      <section className="panel">
        <div className="row space-between">
          <select value={type} onChange={(e) => setType(e.target.value as SolveType)}>
            {(['normal', 'cornersOnly', 'edgesOnly'] as SolveType[]).map((t) => (
              <option key={t} value={t}>{SOLVE_TYPE_LABELS[t]}</option>
            ))}
          </select>
          <button className="link" onClick={() => setCleanup(true)} disabled={rows.length === 0}>
            Clean up…
          </button>
        </div>
      </section>

      <section className="panel">
        {confirmDelete && (
          <div className="confirm">
            <p>
              Delete solve #{confirmDelete.attempt} (
              {confirmDelete.entry.dnf ? 'DNF' : `${fmt(confirmDelete.entry.totalTime)} s`},{' '}
              {new Date(confirmDelete.entry.date).toLocaleDateString()})?
            </p>
            <div className="row">
              <button
                className="danger"
                onClick={() => {
                  storage.delete(type, confirmDelete.entry.id);
                  if (open === confirmDelete.entry.id) setOpen(null);
                  setConfirmDelete(null);
                }}
              >
                Delete
              </button>
              <button onClick={() => setConfirmDelete(null)}>Cancel</button>
            </div>
          </div>
        )}
        {rows.length === 0 ? (
          <p className="hint">No solves recorded yet. The Solve tab fills this in.</p>
        ) : (
          <div className="algtable">
            <div className="algrow head solverow">
              {/* The five data columns live inside their own grid so the row can carry a
                  delete button that is NOT part of the tappable open-the-solve area. */}
              <div className="rowopen">
                <button className="cell alg" onClick={() => toggleSort('attempt')}>#</button>
                <button className="cell num" onClick={() => toggleSort('total')}>Total</button>
                <button className="cell num" onClick={() => toggleSort('memo')}>Memo</button>
                <button className="cell num" onClick={() => toggleSort('exec')}>Exec</button>
                <button className="cell num" onClick={() => toggleSort('tps')}>TPS</button>
              </div>
              <span />
            </div>
            {sorted.map((r) => (
              <div className="algrow solverow" key={r.entry.id}>
                <button className="rowopen tappable" onClick={() => setOpen(r.entry.id)}>
                  <span className="cell alg">
                    <span className="pair">{r.attempt}</span>
                    <span className="word">
                      {new Date(r.entry.date).toLocaleDateString()}
                    </span>
                  </span>
                  <span className={`cell num ${r.entry.dnf ? 'dnf' : r.entry.plusTwo ? 'tier-mid' : ''}`}>
                    {r.entry.dnf ? 'DNF' : fmt(r.entry.totalTime)}
                  </span>
                  <span className="cell num muted">{fmt(r.entry.memoTime)}</span>
                  <span className="cell num muted">{fmt(r.entry.solveTime)}</span>
                  <span className="cell num muted">{r.tps === null ? '–' : r.tps.toFixed(1)}</span>
                </button>
                <button
                  className="rm"
                  title="Delete this solve"
                  onClick={() => setConfirmDelete(r)}
                >
                  ×
                </button>
              </div>
            ))}
          </div>
        )}
      </section>
    </div>
  );
}
