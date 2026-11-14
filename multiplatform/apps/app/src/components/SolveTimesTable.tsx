/**
 * The times table — one row per solve, with the rolling averages that ended on it.
 *
 * The counterpart of the Swift app's swipe-left page on the Solve tab, and the complement of
 * the stats table above the scramble: that one shows a single window per row ("what is my ao5
 * right now"), this one shows a single SOLVE per row, so the averages read down the column as
 * the shape of the session ("was the ao5 climbing or was that one solve").
 *
 * Newest first, because the row the user wants is always the one they just did.
 *
 * A row opens that solve's reconstruction when the host supplies `onOpenSolve`. iOS keeps this
 * page read-only — there the reconstruction is one swipe the other way, so a tap would only be
 * a second route to a screen already at hand. In a browser there is no pager and the table sits
 * beside the timer, so the tap IS the route.
 *
 * The rows are computed in `@bld/core` (`solveTimesRows`) rather than here: the DNF conventions
 * behind mo3/ao5/ao12 are the same ones the stats table uses, and a second implementation of
 * them in a view is exactly how the two would drift apart.
 */

import { useMemo } from 'react';
import {
  solveTimesRows, type SolveEntry, type SolveTimesRow, type SolveType, type WindowResult,
} from '@bld/core';
import { useSolves } from '../store/appStore';

/** How many solves the table holds. Beyond this it is history, which the Stats tab owns.
    The averages are unaffected — see `solveTimesRows`. */
const LIMIT = 200;

function fmt(v: number): string {
  return v.toFixed(2);
}

/** A window that does not exist yet reads as an em dash; one the DNF convention voided as DNF. */
function windowCell(r: WindowResult) {
  if (r.kind === 'value') return <span className="cell num muted">{fmt(r.value)}</span>;
  if (r.kind === 'dnf') return <span className="cell num dnf">DNF</span>;
  return <span className="cell num muted">–</span>;
}

export interface SolveTimesTableProps {
  solveType: SolveType;
  /** Rendered above the table; omitted when the caller supplies its own panel heading. */
  title?: string;
  /** Supplied to make the rows tappable — the host shows that solve's reconstruction. */
  onOpenSolve?: (entry: SolveEntry) => void;
}

export function SolveTimesTable({ solveType, title = 'Times', onOpenSolve }: SolveTimesTableProps) {
  const storage = useSolves();
  const rows = useMemo<SolveTimesRow[]>(
    () => solveTimesRows(storage.entries(solveType), LIMIT).reverse(),
    [storage, storage.revision, solveType]);
  /**
   * A row carries the attempt's id, not the entry, and the LIMIT means the two lists can differ
   * in length — so the lookup is by id through a map built once, never by index.
   */
  const byID = useMemo(() => {
    const m = new Map<string, SolveEntry>();
    for (const e of storage.entries(solveType)) m.set(e.id, e);
    return m;
  }, [storage, storage.revision, solveType]);

  return (
    <section className="panel timestable-panel">
      <h2>{title}</h2>
      {rows.length === 0 ? (
        <p className="hint">No solves yet. They land here as you finish them.</p>
      ) : (
        <div className="algtable timestable">
          <div className="algrow head timesrow">
            <span className="cell alg">#</span>
            <span className="cell num">time</span>
            <span className="cell num">mo3</span>
            <span className="cell num">ao5</span>
            <span className="cell num">ao12</span>
            <span className="cell num">memo</span>
            <span className="cell num">exec</span>
          </div>
          {rows.map((r) => {
            const entry = onOpenSolve ? byID.get(r.id) : undefined;
            const cells = (
              <>
                <span className="cell alg"><span className="pair">{r.attempt}</span></span>
                {/* An orange total means a +2 is baked into it; red means the solve was a DNF. */}
                <span className={`cell num strong ${r.dnf ? 'dnf' : r.plusTwo ? 'tier-mid' : ''}`}>
                  {r.dnf ? 'DNF' : fmt(r.total)}
                </span>
                {windowCell(r.mo3)}
                {windowCell(r.ao5)}
                {windowCell(r.ao12)}
                <span className="cell num muted">{fmt(r.memo)}</span>
                <span className="cell num muted">{fmt(r.exec)}</span>
              </>
            );
            // A <button> only where there is something to open: a row for a solve the entry
            // list no longer holds would look tappable and do nothing.
            return entry ? (
              <button
                type="button"
                className="algrow timesrow tappable"
                key={r.id}
                title="Open this solve's reconstruction"
                onClick={() => onOpenSolve!(entry)}
              >
                {cells}
              </button>
            ) : (
              <div className="algrow timesrow" key={r.id}>{cells}</div>
            );
          })}
        </div>
      )}
    </section>
  );
}
