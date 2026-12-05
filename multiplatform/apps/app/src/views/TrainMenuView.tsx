/**
 * The training menu — the React counterpart of `Views/TrainingMenuView.swift`.
 *
 * Configure a training type, buffer, mode and session size, pick which cases to train from a
 * per-case table, and start.
 *
 * Perf note carried over from the Swift app: the menu must NOT observe the cube connection.
 * Doing so re-ran the whole body (alg table included) on every BLE packet, even mid-session,
 * which was the documented "training is laggy" bug. Nothing here subscribes to moves.
 */

import { useEffect, useMemo, useState } from 'react';
import {
  ALL_CASES, CASE_PRIORITY_HELP, CASE_PRIORITY_LABELS, PAIR_DISPLAY_LABELS,
  categoryFor, displayRemap, generateCorner2TwistCases, generateCorner3TwistCases,
  generateEdgeTwistCases, generateLTCTCases, generateParityCases, generatePairs, labelLetters,
  letterMapFor, marathonPool, memoWord, parityBufferOptions, paritySwapOptions,
  storageBufferFor, usesCaseTable, caseStates, stateKey,
  type CasePriority, type CubeState, type PairDisplay, type PieceType, type TrainingConfig,
  type TrainingMode,
} from '@bld/core';
import { useSettings, useTimes, usePersistentState } from '../store/appStore';
import { statsNavContext } from '../store/statsNav';
import { useAlgDatabase, useUserAlgs } from '../store/algStore';
import { AlgStatusIcon, CaseAlgSheet } from '../components/CaseAlgSheet';

const PIECE_TYPES: { id: PieceType; label: string }[] = [
  { id: 'corner', label: 'Corners' },
  { id: 'edge', label: 'Edges' },
  { id: 'ltct', label: 'LTCT' },
  { id: 'parity', label: 'Parity' },
  { id: 'corner3Twist', label: '3-Twist' },
  { id: 'corner2Twist', label: '2-Twist' },
  { id: 'edgeTwist', label: 'E-Flip' },
];

const TWIST_SUBSETS = ['UU', 'UD', 'DD'];
const LTCT_SUBSETS = ['UU', 'UD', 'DU', 'DD'];

/** Row statistics, computed ONCE per render — never inside a sort comparator. */
interface AlgRow {
  pair: string;
  label: string;
  word: string;
  count: number;
  avgTrimmed: number;
  avg5: number;
  last: number | undefined;
  status: 'needsInput' | 'assigned' | 'unassigned';
}

type SortColumn = 'alg' | 'book' | 'count' | 'avg' | 'ao5' | 'last';

function tierClass(seconds: number): string {
  if (!seconds) return 'muted';
  if (seconds < 2) return 'tier-fast';
  if (seconds < 3) return 'tier-mid';
  return 'tier-slow';
}

function fmt(v: number | undefined): string {
  return v === undefined || v === 0 ? '–' : v.toFixed(2);
}

/**
 * Count options are DERIVED, not fixed: only the steps strictly below the pool make sense, plus
 * ALL. A DB-buffer marathon has 24 cases, so offering 50 and 100 there would be the same
 * session three times over.
 */
const THRESHOLD_OPTIONS = [1, 1.5, 2, 2.5, 3, 3.5];

/** A stored subset list, minus anything unknown; all subsets if nothing valid is left. */
function subsetSet(stored: readonly string[], all: readonly string[]): Set<string> {
  const valid = stored.filter((s) => all.includes(s));
  return new Set(valid.length ? valid : all);
}

function countOptions(total: number): { value: number; label: string }[] {
  const steps = [10, 20, 50, 100].filter((s) => s < total);
  return [...steps.map((s) => ({ value: s, label: String(s) })), { value: ALL_CASES, label: `ALL (${total})` }];
}

export function TrainMenuView({ onStart }: { onStart: (config: TrainingConfig) => void }) {
  const settings = useSettings();
  const times = useTimes();
  const algsReady = useAlgDatabase();
  const userAlgs = useUserAlgs();
  const [algSheetPair, setAlgSheetPair] = useState<string | null>(null);

  const [pieceType, setPieceType] = usePersistentState<PieceType>('trainType', 'corner');
  const [mode, setMode] = usePersistentState<TrainingMode>('trainMode', 'single');
  // Every menu choice persists (localStorage), so a restart lands on the session the user set
  // up last. Stored values the current settings can no longer offer (a removed buffer, a first
  // target that buffer doesn't have) fall back to the list head where they are read.
  const [storedCornerBuffer, setCornerBuffer] = usePersistentState('trainCornerBuffer', settings.cornerBuffers[0] ?? 'UFR');
  const [storedEdgeBuffer, setEdgeBuffer] = usePersistentState('trainEdgeBuffer', settings.edgeBuffers[0] ?? 'UF');
  const [storedFirstTarget, setFirstTarget] = usePersistentState('trainFirstTarget', 'A');
  const [includeInverse, setIncludeInverse] = usePersistentState('trainInverse', true);
  const [caseCount, setCaseCount] = usePersistentState('trainCount', ALL_CASES);
  const [casePriority, setCasePriority] = usePersistentState<CasePriority>('trainPriority', 'none');
  const [threshold, setThreshold] = usePersistentState('trainThreshold', 2);
  // A value saved from the old option list (4 s, 5 s) snaps to the nearest one still offered.
  const effectiveThreshold = THRESHOLD_OPTIONS.reduce((best, t) =>
    Math.abs(t - threshold) < Math.abs(best - threshold) ? t : best);
  const [maxRepeats, setMaxRepeats] = usePersistentState('trainMaxRepeats', 3);
  const [twistSubsetList, setTwistSubsetList] = usePersistentState<string[]>('trainTwistSubsets', [...TWIST_SUBSETS]);
  const [ltctSubsetList, setLtctSubsetList] = usePersistentState<string[]>('trainLtctSubsets', [...LTCT_SUBSETS]);
  // Sets don't survive JSON, so the subsets are stored as arrays and rebuilt here (memoized:
  // the case generators below key on these sets' identity).
  const twistSubsets = useMemo(() => subsetSet(twistSubsetList, TWIST_SUBSETS), [twistSubsetList]);
  const ltctSubsets = useMemo(() => subsetSet(ltctSubsetList, LTCT_SUBSETS), [ltctSubsetList]);
  const setTwistSubsets = (next: Set<string>) => setTwistSubsetList([...next]);
  const setLtctSubsets = (next: Set<string>) => setLtctSubsetList([...next]);
  const [paritySwap, setParitySwap] = usePersistentState('trainParitySwap', 'UF-UR');
  const [parityBuffer, setParityBuffer] = usePersistentState('trainParityBuffer', '');
  const [learningMode, setLearningMode] = usePersistentState('trainLearningMode', false);
  const [display, setDisplay] = usePersistentState<Record<string, PairDisplay>>('trainDisplays', {});
  const [deselected, setDeselected] = usePersistentState<Record<string, string[]>>('trainDeselected', {});
  const [sort, setSort] = useState<SortColumn>('alg');
  const [sortDesc, setSortDesc] = useState(false);

  const isEdgeish = pieceType === 'edge';
  const cornerBuffer = settings.cornerBuffers.includes(storedCornerBuffer)
    ? storedCornerBuffer : (settings.cornerBuffers[0] ?? 'UFR');
  const edgeBuffer = settings.edgeBuffers.includes(storedEdgeBuffer)
    ? storedEdgeBuffer : (settings.edgeBuffers[0] ?? 'UF');
  const solveOrder = settings.solveOrder;
  const parityBuffers = parityBufferOptions(solveOrder, settings.buffers);
  const effectiveParityBuffer = parityBuffers.includes(parityBuffer) ? parityBuffer : (parityBuffers[0] ?? '');
  const buffer = pieceType === 'parity'
    ? effectiveParityBuffer
    : pieceType === 'ltct' || pieceType === 'corner3Twist' || pieceType === 'corner2Twist' ? 'UFR'
      : pieceType === 'edgeTwist' ? 'UF'
        : isEdgeish ? edgeBuffer : cornerBuffer;

  const showsBuffer = pieceType === 'corner' || pieceType === 'edge';
  const showsMode = showsBuffer;

  const targetLetters = useMemo(() => {
    if (!showsBuffer) return [];
    return Object.keys(letterMapFor(buffer, pieceType, settings.buffers)).sort();
  }, [showsBuffer, buffer, pieceType, settings.buffers]);
  const firstTarget = targetLetters.includes(storedFirstTarget)
    ? storedFirstTarget : (targetLetters[0] ?? 'A');
  const hasTable = usesCaseTable(pieceType) || (showsBuffer && mode === 'single');
  const usesCount = usesCaseTable(pieceType) || (showsBuffer && mode === 'marathon');

  const swapOptions = paritySwapOptions(solveOrder);
  const effectiveSwap = swapOptions.includes(paritySwap) ? paritySwap : swapOptions[0]!;

  /** Every case this configuration could train, before the user's row selection. */
  const visiblePairs = useMemo<string[]>(() => {
    switch (pieceType) {
      case 'ltct':
        return generateLTCTCases(ltctSubsets).map((c) => c.pair);
      case 'corner3Twist':
        return generateCorner3TwistCases(twistSubsets).map((c) => c.pair);
      case 'corner2Twist':
        return generateCorner2TwistCases(twistSubsets).map((c) => c.pair);
      case 'edgeTwist':
        return generateEdgeTwistCases().map((c) => c.pair);
      case 'parity':
        return generateParityCases(solveOrder, effectiveParityBuffer, effectiveSwap, settings.buffers)
          .map((c) => c.letter);
      default:
        if (mode === 'marathon') return marathonPool(pieceType, buffer, settings.buffers);
        return generatePairs(pieceType, buffer, firstTarget, settings.buffers, () => 0.5)
          .filter((p) => includeInverse || p.startsWith(firstTarget))
          .sort();
    }
  }, [pieceType, ltctSubsets, twistSubsets, solveOrder, effectiveParityBuffer, effectiveSwap,
    settings.buffers, mode, buffer, firstTarget, includeInverse]);

  const selectionKey = `${pieceType}:${buffer}:${mode === 'single' ? firstTarget : ''}`;
  const deselectedSet = useMemo(
    () => new Set(deselected[selectionKey] ?? []), [deselected, selectionKey]);
  const selectedPairs = useMemo(
    () => visiblePairs.filter((p) => !deselectedSet.has(p)), [visiblePairs, deselectedSet]);

  const category = categoryFor(pieceType);
  const storageBuffer = storageBufferFor({
    pieceType, buffer, paritySwap: effectiveSwap,
  } as TrainingConfig);

  // Tell the Stats tab what the user is configuring here, so opening it lands on these cases
  // rather than on whatever was selected there last. Written on mount and on every change to
  // the pair the Stats tab keys on — the same two triggers the Swift menu uses.
  useEffect(() => {
    statsNavContext.set({ kind: 'training', category, buffer: storageBuffer });
  }, [category, storageBuffer]);

  /**
   * The case state behind every visible row, built in ONE pass: the case-table generators each
   * produce their whole list, so asking them per row would be quadratic.
   */
  const rowStates = useMemo<Record<string, CubeState>>(
    () => caseStates(category, storageBuffer, visiblePairs, settings.buffers),
    [category, storageBuffer, visiblePairs, settings.buffers],
  );

  /**
   * Row stats built once per render. `avgTrimmed` sorts the case's whole history, so it must
   * never run inside a comparator or once per rendered row.
   */
  const rows = useMemo<AlgRow[]>(() => visiblePairs.map((pair) => {
    const entry = times.entry(category, storageBuffer, pair);
    const parts = labelLetters(pair, pieceType);
    const shown = displayRemap(parts.pair, pieceType, solveOrder, settings.letterTables);
    const text = parts.extra
      ? `${shown} ${displayRemap(parts.extra, pieceType, solveOrder, settings.letterTables)}`
      : shown;
    const state = rowStates[pair];
    return {
      pair,
      label: text,
      word: memoWord(shown, settings.memoWords),
      count: entry.count,
      avgTrimmed: entry.avgTrimmed,
      avg5: entry.avgTotal5,
      last: entry.lastTotal,
      status: state ? userAlgs.status(stateKey(state)) : 'unassigned',
    };
  }), [visiblePairs, times, category, storageBuffer, pieceType, solveOrder,
    settings.letterTables, settings.memoWords, times.revision, rowStates,
    userAlgs, userAlgs.revision]);

  const sortedRows = useMemo(() => {
    const value = (r: AlgRow): number | null => {
      switch (sort) {
        // Lower rank = more actionable, and the comparator sorts descending, so negate.
        case 'book': return -(r.status === 'needsInput' ? 0 : r.status === 'unassigned' ? 1 : 2);
        case 'count': return r.count || null;
        case 'avg': return r.avgTrimmed || null;
        case 'ao5': return r.avg5 || null;
        case 'last': return r.last ?? null;
        default: return null;
      }
    };
    const out = rows.slice();
    if (sort === 'alg') {
      out.sort((a, b) => a.label.localeCompare(b.label));
    } else {
      // Untrained rows always sink to the bottom, whichever direction the sort runs.
      out.sort((a, b) => {
        const av = value(a), bv = value(b);
        if (av === null && bv === null) return a.label.localeCompare(b.label);
        if (av === null) return 1;
        if (bv === null) return -1;
        return bv - av;
      });
    }
    return sortDesc ? out.reverse() : out;
  }, [rows, sort, sortDesc]);

  const toggleSort = (column: SortColumn) => {
    if (sort === column) setSortDesc(!sortDesc);
    else { setSort(column); setSortDesc(false); }
  };

  const togglePair = (pair: string) => {
    const next = new Set(deselectedSet);
    if (next.has(pair)) next.delete(pair); else next.add(pair);
    setDeselected({ ...deselected, [selectionKey]: [...next] });
  };

  const setAllSelected = (selected: boolean) => {
    setDeselected({ ...deselected, [selectionKey]: selected ? [] : visiblePairs.slice() });
  };

  const toggleSubset = (set: Set<string>, apply: (s: Set<string>) => void, key: string) => {
    const next = new Set(set);
    if (next.has(key)) next.delete(key); else next.add(key);
    if (next.size) apply(next); // at least one subset must always stay selected
  };

  /** Selected cases with no main alg — everything whose book icon is not green. */
  const missingMainAlgs = useMemo(
    () => rows.filter((r) => !deselectedSet.has(r.pair) && r.status !== 'assigned').map((r) => r.pair),
    [rows, deselectedSet],
  );

  const total = hasTable ? selectedPairs.length : visiblePairs.length;
  const effectiveCount = caseCount >= total ? ALL_CASES : caseCount;

  const start = () => {
    onStart({
      pieceType,
      buffer,
      firstTarget,
      mode: showsMode ? mode : 'single',
      // Single-pair mode has no count row, so it must not silently inherit a count set
      // under another type.
      caseCount: usesCount ? effectiveCount : ALL_CASES,
      casePriority,
      threshold: effectiveThreshold,
      maxRepeats,
      ltctSubsets,
      twistSubsets,
      paritySwap: effectiveSwap,
      parityOrder: solveOrder,
      learningMode,
      display: display[pieceType] ?? 'both',
      selectedPairs: hasTable ? new Set(selectedPairs) : null,
    });
  };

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

  return (
    <div className="stack">
      {!algsReady && (
        <p className="hint">Loading the alg database…</p>
      )}
      <section className="panel">
        <h2>Training type</h2>
        <div className="chip-grid">
          {PIECE_TYPES.map((t) => (
            <button
              key={t.id}
              className={`chip${t.id === pieceType ? ' on' : ''}`}
              onClick={() => setPieceType(t.id)}
            >
              {t.label}
            </button>
          ))}
        </div>
      </section>

      {showsBuffer && (
        <section className="panel">
          <h2>Buffer</h2>
          <div className="row">
            <select
              value={buffer}
              onChange={(e) => (isEdgeish ? setEdgeBuffer(e.target.value) : setCornerBuffer(e.target.value))}
            >
              {(isEdgeish ? settings.edgeBuffers : settings.cornerBuffers).map((b) => (
                <option key={b} value={b}>{b}</option>
              ))}
            </select>
            <div className="seg">
              {(['single', 'marathon'] as TrainingMode[]).map((m) => (
                <button key={m} className={m === mode ? 'on' : ''} onClick={() => setMode(m)}>
                  {m === 'single' ? 'Single pair' : 'Marathon'}
                </button>
              ))}
            </div>
          </div>
          {mode === 'single' && (
            <div className="row" style={{ marginTop: 10 }}>
              <label className="field">
                First target
                <select value={firstTarget} onChange={(e) => setFirstTarget(e.target.value)}>
                  {targetLetters.map((l) => (
                    <option key={l} value={l}>
                      {displayRemap(l, pieceType, solveOrder, settings.letterTables)}
                    </option>
                  ))}
                </select>
              </label>
              <label className="check">
                <input
                  type="checkbox"
                  checked={includeInverse}
                  onChange={(e) => setIncludeInverse(e.target.checked)}
                />
                Include inverse
              </label>
            </div>
          )}
        </section>
      )}

      {pieceType === 'parity' && (
        <section className="panel">
          <h2>Parity case</h2>
          <div className="row">
            {parityBuffers.length > 1 && (
              <label className="field">
                Buffer
                <select value={effectiveParityBuffer} onChange={(e) => setParityBuffer(e.target.value)}>
                  {parityBuffers.map((b) => <option key={b} value={b}>{b}</option>)}
                </select>
              </label>
            )}
            <label className="field">
              Mental swap
              <select value={effectiveSwap} onChange={(e) => setParitySwap(e.target.value)}>
                {swapOptions.map((s) => <option key={s} value={s}>{s}</option>)}
              </select>
            </label>
          </div>
          <p className="hint">Solve order {solveOrder.toUpperCase()} — change it in Settings.</p>
        </section>
      )}

      {(pieceType === 'corner3Twist' || pieceType === 'corner2Twist') && (
        <section className="panel">
          <h2>Subsets</h2>
          <div className="row">
            {TWIST_SUBSETS.map((s) => (
              <button
                key={s}
                className={`chip${twistSubsets.has(s) ? ' on' : ''}`}
                onClick={() => toggleSubset(twistSubsets, setTwistSubsets, s)}
              >
                {s}
              </button>
            ))}
          </div>
        </section>
      )}

      {pieceType === 'ltct' && (
        <section className="panel">
          <h2>Subsets</h2>
          <div className="row">
            {LTCT_SUBSETS.map((s) => (
              <button
                key={s}
                className={`chip${ltctSubsets.has(s) ? ' on' : ''}`}
                onClick={() => toggleSubset(ltctSubsets, setLtctSubsets, s)}
              >
                {s}
              </button>
            ))}
          </div>
        </section>
      )}

      <section className="panel">
        <h2>Session</h2>
        {usesCount && (
          <label className="field">
            Cases
            <select
              value={String(caseCount >= total ? ALL_CASES : caseCount)}
              onChange={(e) => setCaseCount(Number(e.target.value))}
            >
              {countOptions(total).map((o) => (
                <option key={o.value} value={String(o.value)}>{o.label}</option>
              ))}
            </select>
          </label>
        )}
        {usesCount && (
          <label className="field">
            Prioritize
            <select value={casePriority} onChange={(e) => setCasePriority(e.target.value as CasePriority)}>
              {(Object.keys(CASE_PRIORITY_LABELS) as CasePriority[]).map((p) => (
                <option key={p} value={p}>{CASE_PRIORITY_LABELS[p]}</option>
              ))}
            </select>
          </label>
        )}
        {usesCount && casePriority !== 'none' && (
          <p className="hint">{CASE_PRIORITY_HELP[casePriority]}</p>
        )}
        <label className="field">
          Repeat threshold
          <select value={String(effectiveThreshold)} onChange={(e) => setThreshold(Number(e.target.value))}>
            {THRESHOLD_OPTIONS.map((t) => (
              <option key={t} value={String(t)}>{t.toFixed(1)} s</option>
            ))}
          </select>
        </label>
        <label className="field">
          Max repeats
          <select value={String(maxRepeats)} onChange={(e) => setMaxRepeats(Number(e.target.value))}>
            {[1, 2, 3, 4, 5].map((n) => <option key={n} value={String(n)}>{n}</option>)}
          </select>
        </label>
        <label className="field">
          Show
          <select
            value={display[pieceType] ?? 'both'}
            onChange={(e) => setDisplay({ ...display, [pieceType]: e.target.value as PairDisplay })}
          >
            {(Object.keys(PAIR_DISPLAY_LABELS) as PairDisplay[]).map((d) => (
              <option key={d} value={d}>{PAIR_DISPLAY_LABELS[d]}</option>
            ))}
          </select>
        </label>
        {hasTable && (
          <>
            <label className="check">
              <input
                type="checkbox"
                checked={learningMode}
                onChange={(e) => setLearningMode(e.target.checked)}
              />
              Learning mode — reveals your alg after 3 s without a move or 5 s after your last move, records nothing
            </label>
            {learningMode && missingMainAlgs.length > 0 && (
              <p className="hint warn-text">
                {missingMainAlgs.length} selected case(s) have no main alg yet, so nothing will be
                revealed for them. Pick one from the 📖 column, or deselect them.
              </p>
            )}
          </>
        )}
      </section>

      {hasTable && (
        <section className="panel">
          <div className="row space-between">
            <h2 style={{ margin: 0 }}>
              Cases — {selectedPairs.length}/{visiblePairs.length}
            </h2>
            <div className="row">
              <button className="link" onClick={() => setAllSelected(true)}>All</button>
              <button className="link" onClick={() => setAllSelected(false)}>None</button>
            </div>
          </div>
          <div className="algtable">
            <div className="algrow head">
              <button className="cell alg" onClick={() => toggleSort('alg')}>Alg</button>
              <button className="cell book" onClick={() => toggleSort('book')} title="Sort by what needs your input">📖</button>
              <button className="cell num" onClick={() => toggleSort('count')}>N</button>
              <button className="cell num" onClick={() => toggleSort('avg')}>avg</button>
              <button className="cell num" onClick={() => toggleSort('ao5')}>ao5</button>
              <button className="cell num" onClick={() => toggleSort('last')}>last</button>
            </div>
            {sortedRows.map((r) => (
              <div className="algrow" key={r.pair}>
                <button
                  className={`cell alg chip-inline${deselectedSet.has(r.pair) ? '' : ' on'}`}
                  onClick={() => togglePair(r.pair)}
                >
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
                <span className="cell num muted">{r.count || '–'}</span>
                <span className={`cell num ${tierClass(r.avgTrimmed)}`}>{fmt(r.avgTrimmed)}</span>
                <span className={`cell num ${tierClass(r.avg5)}`}>{fmt(r.avg5)}</span>
                <span className="cell num muted">{fmt(r.last)}</span>
              </div>
            ))}
          </div>
        </section>
      )}

      <div className="dock">
        <button className="primary" onClick={start} disabled={hasTable && selectedPairs.length === 0}>
          Start {hasTable ? `(${Math.min(effectiveCount, total)} cases)` : ''}
        </button>
      </div>
    </div>
  );
}
