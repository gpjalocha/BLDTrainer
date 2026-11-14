/**
 * The Solve tab — the React counterpart of `Views/SolveView.swift`.
 *
 * Hold to arm, release to start, tap to stop. The hold has to stay still for 400 ms before it
 * promotes from yellow (holding) to green (armed); the movement tolerance is deliberately large
 * because pressing with a fingertip and then laying the finger down shifts the reported touch
 * centroid 20-40 px in one jump, and a tight tolerance made that settling cancel the hold.
 *
 * The space bar drives the same three steps, which is what a desktop cuber's hands expect from
 * a timer: hold space (yellow), keep holding (green), release to start, press again to stop.
 */

import {
  Fragment, useCallback, useEffect, useMemo, useRef, useState, useSyncExternalStore,
} from 'react';
import {
  SOLVE_STAT_KINDS, SOLVE_TYPE_LABELS, STAT_FIELD_TITLES, STAT_KIND_LABELS,
  statFieldHigherIsBetter,
  type SolveStatField, type SolveType, type StatTier,
} from '@bld/core';
import { MoveShortcut } from '@bld/core';
import type { SolveEntry } from '@bld/core';
import { useConnectionState } from '../store/cubeStore';
import { getSolveSession } from '../store/solveStore';
import { useSettings } from '../store/appStore';
import { statsNavContext } from '../store/statsNav';
import { SolveStatChart } from '../components/SolveStatCharts';
import { SolveTimesTable } from '../components/SolveTimesTable';
import { SolveReconstruction } from '../components/SolveReconstruction';

const ARM_HOLD_MS = 400;
/**
 * Deliberately generous: laying a finger down after the initial press moves the reported
 * centroid tens of pixels, and a tight tolerance read that as a drag and cancelled the hold.
 */
const ARM_HOLD_MOVE_TOLERANCE = 45;

/**
 * All six stat columns at once. iOS pages them three at a time because a phone cannot show six
 * columns of times legibly; a browser can, and the pager cost a tap to answer "how did my TPS
 * compare to my exec" — two numbers that were never on screen together.
 */
const STAT_FIELDS: SolveStatField[] = ['memo', 'exec', 'total', 'tps', 'execPerAlg', 'fluency'];

const SOLVE_TYPES: SolveType[] = ['normal', 'cornersOnly', 'edgesOnly'];

/** True while the keystroke belongs to something the user is typing into. */
function isEditingTarget(target: EventTarget | null): boolean {
  if (!(target instanceof HTMLElement)) return false;
  const tag = target.tagName;
  return tag === 'INPUT' || tag === 'TEXTAREA' || tag === 'SELECT' || target.isContentEditable;
}

/** How the value ranks against its own history — orange / yellow / green, red for a DNF. */
const TIER_CLASS: Record<StatTier, string> = {
  none: '', dnf: 'dnf', bottom: 'st-bottom', middle: 'st-middle', top: 'st-top',
};

/**
 * A stat title with an explicit break opportunity after each slash.
 *
 * Six headers do not fit a phone's width on one line, so they wrap — and left to itself the
 * browser breaks a slashed title at the last character that fits ("Exec/al" + "g"), because a
 * slash is not a break opportunity in normal word breaking. The `<wbr>` says where the break
 * belongs; nothing changes at widths where the title fits.
 */
function statTitle(title: string) {
  const parts = title.split('/');
  return parts.map((part, i) => (
    <Fragment key={i}>
      {i > 0 && <wbr />}
      {i < parts.length - 1 ? `${part}/` : part}
    </Fragment>
  ));
}

function fmt(v: number | null, field: SolveStatField): string {
  if (v === null) return '–';
  if (field === 'fluency') return (v * 100).toFixed(0);
  if (field === 'tps') return v.toFixed(2);
  return v.toFixed(2);
}

export function SolveView() {
  // App-lifetime singleton, not a ref: this component unmounts on every tab switch, and the
  // session's move subscription must outlive that. See `store/solveStore.ts`.
  const session = getSolveSession();
  useSyncExternalStore(session.subscribe, session.getRevision, session.getRevision);

  const connectionState = useConnectionState();
  const settings = useSettings();
  const [confirmDelete, setConfirmDelete] = useState(false);
  /** The solve whose reconstruction is open over the tab, from a tap on the times table. */
  const [openSolve, setOpenSolve] = useState<SolveEntry | null>(null);
  /** Which stat column's charts are open below the table; null = none. */
  const [selectedField, setSelectedField] = useState<SolveStatField | null>(null);
  const holdTimer = useRef<ReturnType<typeof setTimeout> | null>(null);
  const holdStart = useRef<{ x: number; y: number } | null>(null);

  useEffect(() => {
    session.handleTabDidAppear();
    return () => session.handleTabDidDisappear();
  }, [session]);

  /**
   * Tell the Stats tab what the user is looking at, so opening it lands on THIS solve type
   * rather than on whatever was selected there last. Written on appear and on every change,
   * exactly as the Swift view does — and kept in an effect of its own, because the tab
   * lifecycle above must NOT re-run on a type change (appearing re-anchors the cube ledger
   * against the target, which `setSolveType` has just replaced).
   */
  useEffect(() => {
    statsNavContext.set({ kind: 'solve', type: session.solveType });
  }, [session.solveType]);

  useEffect(() => {
    if (session.deleteLastSolveRequest) setConfirmDelete(true);
  }, [session.revision, session]);

  const cancelHold = useCallback(() => {
    if (holdTimer.current !== null) { clearTimeout(holdTimer.current); holdTimer.current = null; }
    holdStart.current = null;
  }, []);

  /** The shared half of the gesture: pointer and space bar both start a hold this way. */
  const startHold = useCallback(() => {
    session.beginHold();
    holdTimer.current = setTimeout(() => {
      holdTimer.current = null;
      session.armTimer();
    }, ARM_HOLD_MS);
  }, [session]);

  /** The shared release: start the timer if the hold made it to armed, otherwise abort. */
  const endHold = useCallback(() => {
    const wasArmed = session.phase === 'armed';
    cancelHold();
    if (wasArmed) session.releaseTimer();
    else session.disarmIfNeeded();
  }, [cancelHold, session]);

  const onPointerDown = (e: React.PointerEvent) => {
    if (session.phase === 'memoizing' || session.phase === 'solving') {
      session.stopTimer();
      return;
    }
    if (session.phase !== 'idle' || !session.isScrambledCorrectly) return;
    holdStart.current = { x: e.clientX, y: e.clientY };
    startHold();
  };

  const onPointerMove = (e: React.PointerEvent) => {
    const start = holdStart.current;
    if (!start) return;
    const dx = e.clientX - start.x;
    const dy = e.clientY - start.y;
    if (Math.hypot(dx, dy) > ARM_HOLD_MOVE_TOLERANCE) {
      cancelHold();
      session.disarmIfNeeded();
    }
  };

  const onPointerUp = () => endHold();

  /**
   * Space bar, on the window rather than the timer panel — a cuber's hands are on the cube, not
   * anywhere near a focused element, so requiring focus would mean the key silently did nothing.
   *
   * `spaceHeld` is what keeps auto-repeat from restarting the hold on every repeat tick, and it
   * is also why the key that STOPS the timer cannot immediately arm the next attempt: the
   * matching keyup only ever ends the press it started.
   */
  const spaceHeld = useRef(false);

  useEffect(() => {
    // A reconstruction opened from the times table covers the timer, and this listener is on
    // the WINDOW: without the guard, space there would be swallowed from the player's own
    // controls (`preventDefault` runs before any button sees it) and would arm a timer behind
    // a screen the user cannot see it on. iOS gets this for free — its hold gesture is
    // attached to the scramble page only, so the analysis page never sees one.
    if (openSolve) return;
    const onKeyDown = (e: KeyboardEvent) => {
      if (e.code !== 'Space' || isEditingTarget(e.target)) return;
      // Space would otherwise scroll the page, and re-trigger whatever button has focus.
      e.preventDefault();
      if (e.repeat || spaceHeld.current) return;
      spaceHeld.current = true;
      if (session.phase === 'memoizing' || session.phase === 'solving') {
        session.stopTimer();
        return;
      }
      if (session.phase !== 'idle' || !session.isScrambledCorrectly) return;
      startHold();
    };
    const onKeyUp = (e: KeyboardEvent) => {
      if (e.code !== 'Space') return;
      if (!spaceHeld.current) return;
      spaceHeld.current = false;
      e.preventDefault();
      endHold();
    };
    // A tab switch or a click into another window drops the keyup entirely; without this the
    // hold would be left latched and the next press ignored.
    const onBlur = () => {
      if (!spaceHeld.current) return;
      spaceHeld.current = false;
      cancelHold();
      session.disarmIfNeeded();
    };
    window.addEventListener('keydown', onKeyDown);
    window.addEventListener('keyup', onKeyUp);
    window.addEventListener('blur', onBlur);
    return () => {
      window.removeEventListener('keydown', onKeyDown);
      window.removeEventListener('keyup', onKeyUp);
      window.removeEventListener('blur', onBlur);
      onBlur();
    };
  }, [cancelHold, endHold, openSolve, session, startHold]);

  const running = session.phase === 'memoizing' || session.phase === 'solving';
  const holdClass = session.phase === 'holding' ? ' holding'
    : session.phase === 'armed' ? ' armed' : '';

  const statRows = useMemo(() => SOLVE_STAT_KINDS.map((kind) => ({
    kind,
    cells: STAT_FIELDS.map((field) => ({ field, cell: session.statDisplay(kind, field) })),
  })), [session, session.revision]);

  if (session.phase === 'result') {
    return (
      <div className="stack">
        <section className="panel session">
          <h2>{session.lastWasOffByOneFace ? '+2' : 'DNF'}</h2>
          <div className="result-time">
            {session.lastTotalTime.toFixed(2)}
            <span className="muted"> / {session.lastMemoTime.toFixed(2)}</span>
          </div>
          <p className="hint">
            {session.lastWasOffByOneFace
              ? 'One face turn away — execute it to continue.'
              : 'Solve the cube to continue.'}
          </p>
          {/* What the residual says went wrong, and where. Arrives a beat after the screen
              does — the localizer runs off the paint (see `analyzeDNFMistake`) — so the slot
              is conditional rather than reserved; nothing above it moves when it lands. */}
          {session.dnfMistakeHint && (
            <p className="mistake-hint">{session.dnfMistakeHint}</p>
          )}
          {!session.lastWasSuccess && (
            <button onClick={() => session.markLastSolveAsSolved()}>I've solved my cube</button>
          )}
        </section>
      </div>
    );
  }

  // A reconstruction opened from the times table takes over the tab, the way the Stats tab's
  // solve history hands its whole screen to one. The timer keeps its state — this component
  // stays mounted — so closing it comes back to the same scramble.
  if (openSolve) {
    return (
      <SolveReconstruction
        entry={openSolve}
        solveType={session.solveType}
        buffers={settings.buffers}
        orientation={settings.orientation}
        onClose={() => setOpenSolve(null)}
      />
    );
  }

  return (
    /**
     * Two columns above 1220px: the times table on the left, the timer and its stats on the
     * right; one column below that, with the table under the timer. The level is wider than
     * the app's normal content column (see `.wide-level`) because at 900px a six-column table
     * beside the timer would squeeze both.
     *
     * The rail is dropped entirely while the timer runs — a solve in progress is the only
     * thing on screen, exactly as the Swift app hides its tab bar for the same reason.
     */
    <div className={`solve-layout wide-level${running ? ' running' : ''}`}>
      {!running && (
        <aside className="solve-rail">
          <SolveTimesTable solveType={session.solveType} onOpenSolve={setOpenSolve} />
        </aside>
      )}

      <div className="stack solve-main">
        {connectionState.status !== 'connected' && (
          <p className="warn-banner">No cube connected — the timer needs one to detect your solve.</p>
        )}

        {!running && (
          <>
            {/* The three solve types as a segmented control rather than a dropdown: there are
                exactly three, they are switched constantly, and a <select> hid two of them
                behind a tap that also told the user nothing about what the choices were. */}
            <section className="panel">
              <div className="seg seg-wide">
                {SOLVE_TYPES.map((t) => (
                  <button
                    key={t}
                    className={session.solveType === t ? 'on' : ''}
                    aria-pressed={session.solveType === t}
                    onClick={() => session.setSolveType(t)}
                  >
                    {SOLVE_TYPE_LABELS[t]}
                  </button>
                ))}
              </div>
            </section>

            <section className="panel">
              <div className="stattable six">
                <div className="statrow head">
                  <span className="k" />
                  {STAT_FIELDS.map((f) => (
                    <button
                      key={f}
                      type="button"
                      className={`k statcol${selectedField === f ? ' on' : ''}`}
                      aria-pressed={selectedField === f}
                      onClick={() => setSelectedField(selectedField === f ? null : f)}
                    >
                      {statTitle(STAT_FIELD_TITLES[f])}
                    </button>
                  ))}
                </div>
                {statRows.map(({ kind, cells }) => (
                  <div className="statrow" key={kind}>
                    <span className="k">{STAT_KIND_LABELS[kind]}</span>
                    {cells.map(({ field, cell }) => (
                      <span key={field} className={`v ${TIER_CLASS[cell.tier]}`}>
                        {cell.currentIsDNF ? <span className="dnf">DNF</span> : fmt(cell.current, field)}
                        {cell.best !== null && (
                          <span className="best">
                            {statFieldHigherIsBetter(field) ? '↑' : '↓'}{fmt(cell.best, field)}
                          </span>
                        )}
                      </span>
                    ))}
                  </div>
                ))}
              </div>
            </section>

            {selectedField && (
              <section className="panel">
                <SolveStatChart
                  field={selectedField}
                  title={STAT_FIELD_TITLES[selectedField]}
                  series={session.recentSeries(selectedField)}
                  thresholds={session.tierThresholds}
                  onThresholdChange={(which, p) => session.updateTierThreshold(which, p)}
                  onThresholdDragEnd={() => session.persistTierThresholds()}
                />
              </section>
            )}
          </>
        )}

        <section
          className={`panel timerzone${holdClass}`}
          onPointerDown={onPointerDown}
          onPointerMove={onPointerMove}
          onPointerUp={onPointerUp}
          onPointerCancel={() => { cancelHold(); session.disarmIfNeeded(); }}
        >
          {running ? (
            <>
              <div className="timer">{session.elapsed.toFixed(2)}</div>
              {session.liveMemoTime !== null && (
                <div className="muted">memo {session.liveMemoTime.toFixed(2)}</div>
              )}
              <p className="hint">Tap anywhere, or press space, to stop.</p>
            </>
          ) : session.isGeneratingScramble ? (
            <p className="hint">Generating a scramble…</p>
          ) : (
            <>
              <div className="scramble">
                {session.scrambleDisplay.map((token, i) => (
                  <span key={i} className={`token ${session.tokenStates[i] ?? 'pending'}`}>{token}</span>
                ))}
              </div>
              {/* One fixed-height slot: a conditional line here shoved the scramble up by a line
                  the moment the user made their first wrong turn, exactly while reading it. */}
              <div className="scramble-hint">
                {session.needsSolvedCube
                  ? 'Cube is not solved — solve it before starting'
                  : session.correctionText
                    ? `Fix: ${session.correctionText}`
                    : session.isScrambledCorrectly
                      ? 'hold, or hold space, to start'
                      : ''}
              </div>
              {session.needsSolvedCube && (
                <button onClick={() => session.markCubeAsSolved()}>It&apos;s already solved</button>
              )}
            </>
          )}
        </section>

        {!running && session.hasLastSolve && (
          <section className="panel">
            <div className="row space-between">
              <span className={session.lastSolveIsDNF ? 'dnf' : ''}>{session.lastSolveLabel}</span>
              <div className="row">
                <button onClick={() => session.setLastSolveDNF(!session.lastSolveIsDNF)}>
                  {session.lastSolveIsDNF ? 'Clear DNF' : 'DNF'} · {MoveShortcut.uQuadLabel}
                </button>
                <button className="danger" onClick={() => setConfirmDelete(true)}>
                  Delete · {MoveShortcut.uPrimeQuadLabel}
                </button>
              </div>
            </div>
            {confirmDelete && (
              <div className="confirm">
                <p>Delete the last solve ({session.lastSolveLabel})?</p>
                <div className="row">
                  <button
                    className="danger"
                    onClick={() => { session.deleteLastSolve(); setConfirmDelete(false); }}
                  >
                    Delete
                  </button>
                  <button onClick={() => { session.clearDeleteLastSolveRequest(); setConfirmDelete(false); }}>
                    Cancel
                  </button>
                </div>
              </div>
            )}
          </section>
        )}
      </div>
    </div>
  );
}
