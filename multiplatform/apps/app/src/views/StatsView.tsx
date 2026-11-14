/**
 * The Stats tab — the React counterpart of `Views/StatsView.swift`.
 *
 * One content selector over the 7 training categories (solve history joins once the Solve tab
 * lands), a tier-distribution summary, and a sortable per-case table.
 *
 * Two perf rules carried over from the Swift view, both of which were real bugs there:
 * - This must NOT observe the cube connection. A several-hundred-row table re-rendering on
 *   every BLE packet is the documented training-menu lag, one tab over.
 * - Row values are precomputed once per render. `avgTrimmed` sorts the case's whole history, so
 *   it must never run inside a sort comparator.
 */

import { useMemo, useState } from 'react';
import {
  algStatusRank, caseStates, displayForCategory, memoWord, stateKey,
  type AlgStatus, type CubeState, type PieceType, type SolveType,
} from '@bld/core';
import { useSettings, useTimes } from '../store/appStore';
import { statsNavContext } from '../store/statsNav';
import { useUserAlgs } from '../store/algStore';
import { AlgStatusIcon, CaseAlgSheet } from '../components/CaseAlgSheet';
import { CaseDetail } from '../components/CaseDetail';
import { DataCleanupSheet } from '../components/DataCleanupSheet';
import { SolveHistoryList } from '../components/SolveHistoryList';

const CATEGORIES: { id: string; label: string; type: PieceType }[] = [
  { id: 'corners BLD', label: 'Corners', type: 'corner' },
  { id: 'edges BLD', label: 'Edges', type: 'edge' },
  { id: 'LTCT', label: 'LTCT', type: 'ltct' },
  { id: 'parity', label: 'Parity', type: 'parity' },
  { id: 'corners BLD 3-twists', label: '3-twists', type: 'corner3Twist' },
  { id: 'corners BLD 2-twists', label: '2-twists', type: 'corner2Twist' },
  { id: 'edges BLD twists', label: 'e-flips', type: 'edgeTwist' },
];

/** The solve-history mode, selected from the same dropdown as the training categories. */
const SOLVES = 'solves';

type SortColumn = 'alg' | 'book' | 'count' | 'ao5' | 'tps';

interface Row {
  pair: string;
  label: string;
  word: string;
  count: number;
  avgTrimmed: number;
  ao5: number;
  tps: number;
  status: AlgStatus;
}

function fmt(v: number): string { return v ? v.toFixed(2) : '–'; }

function tierClass(seconds: number): string {
  if (!seconds) return 'muted';
  if (seconds < 2) return 'tier-fast';
  if (seconds < 3) return 'tier-mid';
  return 'tier-slow';
}

export function StatsView() {
  const settings = useSettings();
  const times = useTimes();
  /**
   * Where the user was just looking, taken ONCE at mount (the Train and Solve tabs write it on
   * appear and on every change). A lazy initialiser rather than an effect on purpose: read in
   * an effect it would render the wrong section first and snap, and taken on every render it
   * would fight every selection made inside this tab.
   */
  const [nav] = useState(() => statsNavContext.take());
  const [category, setCategory] = useState(() => {
    if (nav?.kind === 'solve') return SOLVES;
    if (nav?.kind === 'training' && CATEGORIES.some((c) => c.id === nav.category)) {
      return nav.category;
    }
    return 'corners BLD';
  });
  const [bufferChoice, setBufferChoice] = useState<string | null>(
    nav?.kind === 'training' ? nav.buffer : null);
  /** Seeds the solve history's own type picker when Stats was opened from the Solve tab. */
  const initialSolveType: SolveType | undefined = nav?.kind === 'solve' ? nav.type : undefined;
  const [sort, setSort] = useState<SortColumn>('count');
  const [sortDesc, setSortDesc] = useState(false);
  const [detail, setDetail] = useState<string | null>(null);
  const [algSheetPair, setAlgSheetPair] = useState<string | null>(null);
  const [cleanup, setCleanup] = useState(false);
  /** True while the solves list has a reconstruction open — see the solves branch below. */
  const [viewingSolve, setViewingSolve] = useState(false);
  const userAlgs = useUserAlgs();

  /**
   * The buffer axis: the user's current buffer list UNION whatever keys the data holds. Data
   * trained under a since-removed or since-rotated buffer string stays reachable that way.
   */
  const buffers = useMemo(() => {
    const stored = times.buffers(category);
    const own = category === 'corners BLD' ? settings.cornerBuffers
      : category === 'edges BLD' ? settings.edgeBuffers
        : [];
    return [...new Set([...own, ...stored])];
  }, [times, times.revision, category, settings.cornerBuffers, settings.edgeBuffers]);

  const buffer = bufferChoice && buffers.includes(bufferChoice) ? bufferChoice : (buffers[0] ?? '');

  const pairs = useMemo(
    () => times.allPairs(category, buffer),
    [times, times.revision, category, buffer]);

  /**
   * The case state behind every row, built in ONE pass: the case-table generators each produce
   * their whole list, so asking them per row would be quadratic over a several-hundred-row table.
   */
  const rowStates = useMemo<Record<string, CubeState>>(
    () => caseStates(category, buffer, pairs, settings.buffers),
    [category, buffer, pairs, settings.buffers]);

  const rows = useMemo<Row[]>(() => pairs.map((pair) => {
    const entry = times.entry(category, buffer, pair);
    const shown = displayForCategory(category, buffer, pair, settings.letterTables);
    const state = rowStates[pair];
    return {
      pair,
      label: shown,
      word: memoWord(shown, settings.memoWords),
      count: entry.count,
      avgTrimmed: entry.avgTrimmed,
      ao5: entry.avgTotal5,
      tps: entry.avgTPS5,
      status: state ? userAlgs.status(stateKey(state)) : 'unassigned',
    };
  }), [pairs, times, times.revision, category, buffer, settings.letterTables, settings.memoWords,
    rowStates, userAlgs, userAlgs.revision]);

  const sorted = useMemo(() => {
    const value = (r: Row): number | null => {
      switch (sort) {
        // Lower rank is more actionable, and the comparator runs descending, so negate: sorting
        // by the book column is how the user finds the cases still waiting on an answer.
        case 'book': return -algStatusRank(r.status);
        case 'count': return r.count || null;
        case 'ao5': return r.ao5 || null;
        case 'tps': return r.tps || null;
        default: return null;
      }
    };
    const out = rows.slice();
    if (sort === 'alg') out.sort((a, b) => a.label.localeCompare(b.label));
    else {
      out.sort((a, b) => {
        const av = value(a), bv = value(b);
        // Rows with no value always sink, whichever direction the sort runs.
        if (av === null && bv === null) return a.label.localeCompare(b.label);
        if (av === null) return 1;
        if (bv === null) return -1;
        return bv - av;
      });
    }
    return sortDesc ? out.reverse() : out;
  }, [rows, sort, sortDesc]);

  /** The tier distribution, not an overall average — a mean across hundreds of cases says nothing. */
  const summary = useMemo(() => {
    let fast = 0, mid = 0, slow = 0;
    for (const r of rows) {
      if (!r.avgTrimmed) continue;
      if (r.avgTrimmed < 2) fast++;
      else if (r.avgTrimmed < 3) mid++;
      else slow++;
    }
    return { trained: rows.length, fast, mid, slow };
  }, [rows]);

  const toggleSort = (c: SortColumn) => {
    if (sort === c) setSortDesc(!sortDesc);
    else { setSort(c); setSortDesc(false); }
  };

  const pieceType = CATEGORIES.find((c) => c.id === category)?.type ?? 'corner';

  if (algSheetPair !== null) {
    const state = rowStates[algSheetPair];
    if (state) {
      return (
        <CaseAlgSheet
          caseState={state}
          pieceType={pieceType}
          label={rows.find((r) => r.pair === algSheetPair)?.label ?? algSheetPair}
          onClose={() => setAlgSheetPair(null)}
        />
      );
    }
  }

  if (cleanup && category !== SOLVES) {
    return (
      <DataCleanupSheet
        target={{
          kind: 'training',
          category,
          categoryLabel: CATEGORIES.find((c) => c.id === category)?.label ?? category,
          buffer,
        }}
        onClose={() => setCleanup(false)}
      />
    );
  }

  if (category === SOLVES) {
    return (
      <div className="stack">
        {/* A reconstruction is a screen of its own — wider than the rest of the app and with
            its own way back — so the category picker steps out of the way rather than sitting
            above it at a visibly different width. */}
        {!viewingSolve && (
          <section className="panel">
            <select value={category} onChange={(e) => { setCategory(e.target.value); setBufferChoice(null); }}>
              {CATEGORIES.map((c) => <option key={c.id} value={c.id}>{c.label}</option>)}
              <option value={SOLVES}>Solves</option>
            </select>
          </section>
        )}
        <SolveHistoryList initialType={initialSolveType} onViewingSolveChange={setViewingSolve} />
      </div>
    );
  }

  if (detail) {
    return (
      <CaseDetail
        category={category}
        buffer={buffer}
        pair={detail}
        onClose={() => setDetail(null)}
      />
    );
  }

  return (
    <div className="stack">
      <section className="panel">
        <div className="row space-between">
          <div className="row">
            <select value={category} onChange={(e) => { setCategory(e.target.value); setBufferChoice(null); }}>
              {CATEGORIES.map((c) => <option key={c.id} value={c.id}>{c.label}</option>)}
              <option value={SOLVES}>Solves</option>
            </select>
            {buffers.length > 1 && (
              <select value={buffer} onChange={(e) => setBufferChoice(e.target.value)}>
                {buffers.map((b) => <option key={b} value={b}>{b}</option>)}
              </select>
            )}
          </div>
          <button className="link" onClick={() => setCleanup(true)} disabled={rows.length === 0}>
            Clean up…
          </button>
        </div>
      </section>

      <section className="panel">
        <div className="summary">
          <div><span className="k">Trained</span><span className="v">{summary.trained}</span></div>
          <div><span className="k">&lt; 2s</span><span className="v tier-fast">{summary.fast}</span></div>
          <div><span className="k">2–3s</span><span className="v tier-mid">{summary.mid}</span></div>
          <div><span className="k">≥ 3s</span><span className="v tier-slow">{summary.slow}</span></div>
        </div>
      </section>

      <section className="panel">
        {rows.length === 0 ? (
          <p className="hint">Nothing recorded here yet. Train some cases and they show up.</p>
        ) : (
          <div className="algtable">
            <div className="algrow head statsrow">
              <button className="cell alg" onClick={() => toggleSort('alg')}>Alg</button>
              <button
                className="cell book"
                onClick={() => toggleSort('book')}
                title="Sort by what needs your input"
              >
                📖
              </button>
              <button className="cell num" onClick={() => toggleSort('count')}>N</button>
              <button className="cell num" onClick={() => toggleSort('ao5')}>ao5</button>
              <button className="cell num" onClick={() => toggleSort('tps')}>TPS</button>
            </div>
            {sorted.map((r) => (
              /* A div, not a button: the book cell is a button of its own, and a button inside
                 a button is invalid markup that browsers resolve by dropping the inner one. */
              <div className="algrow statsrow" key={r.pair}>
                <button className="cell alg rowopen" onClick={() => setDetail(r.pair)}>
                  <span className="pair">{r.label}</span>
                  {r.word !== r.label && <span className="word">{r.word}</span>}
                </button>
                <button
                  className="cell book"
                  title="Algs for this case"
                  onClick={() => setAlgSheetPair(r.pair)}
                >
                  <AlgStatusIcon status={r.status} />
                </button>
                <span className="cell num muted">{r.count}</span>
                <span className={`cell num ${tierClass(r.ao5)}`}>{fmt(r.ao5)}</span>
                <span className="cell num muted">{r.tps ? r.tps.toFixed(1) : '–'}</span>
              </div>
            ))}
          </div>
        )}
      </section>
    </div>
  );
}
