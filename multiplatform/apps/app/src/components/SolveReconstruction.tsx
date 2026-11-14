/**
 * The reconstruction screen — the React counterpart of `Views/SolveAnalysisView.swift`.
 *
 * Three parts, all driven off ONE resolved-row pass (`resolveRows`), so the card and the 3D
 * player can never disagree about what the hands did:
 *
 *  - the solution card: one line per analyzed alg, `<alg> // <case> <cumulative>/<segment>`;
 *  - the execution staircase: cumulative moves against time, stepped per move, banded per alg;
 *  - the player: the same rows replayed 1:1 at the solve's real pace.
 *
 * The staircase and the player are linked both ways: playback pushes its position out as
 * `playhead` (drawn as a cursor on the chart), and dragging the chart pushes `scrubTime` in
 * (which takes the cube over). Whichever is live also highlights the solution row.
 *
 * Seam cancellations are shown APPLIED — every line shows only what the hands actually turned —
 * and a row that carried a taken-back mistake shows the recognised alg with those moves put
 * back, in red, where they were executed. A row the analysis could not explain falls back to
 * its raw executed moves.
 *
 * A row whose key carries several published algs is TAPPABLE: the executed moves are identical
 * for all of them, so only the user knows which they performed. Picking one stores it on the
 * solve (`SolveEntry.algPicks`) and records it as an alg the user performs, which is what makes
 * the same case resolve silently next time.
 *
 * The analysis runs in a `useMemo` keyed on the entry: it is milliseconds for a clean solve but
 * deadline-capped at 1.5 s for a messy one, so it must never run per render. Row RESOLUTION is a
 * second, cheap memo — a pick must re-resolve the rows without re-running the analyzer.
 */

import { useCallback, useEffect, useMemo, useRef, useState } from 'react';
import {
  algDatabase, analyze, analyzeExcludingExtras, applyRenderSequence, buildNative, caseLabel,
  decodedAlgPicks, decodedMoves, decodedMoveTimes, executionGraphModel, hintText, localize,
  moveCountAt, nativeRows, resolveRows, solveTimesStorage, solvedRenderState, stageAt,
  userAlgStore,
  type AlgColor, type AnalyzedAlg, type BufferOrder, type CubeOrientation, type ResolvedRow,
  type SolveEntry, type SolveType,
} from '@bld/core';
import { CubeState } from '@bld/core';
import { useAlgDatabase, useUserAlgs } from '../store/algStore';
import { CubeReconstructionPlayer } from './CubeReconstructionPlayer';

const COLOR_CLASS: Record<AlgColor, string> = {
  blue: 'alg-edge',
  green: 'alg-corner',
  purple: 'alg-parity',
  orange: 'alg-twist',
  red: 'alg-mistake',
};

export interface SolveReconstructionProps {
  entry: SolveEntry;
  /** Which history list the entry belongs to — `algPicks` are stored back under it. */
  solveType: SolveType;
  buffers: BufferOrder;
  orientation: CubeOrientation;
  onClose: () => void;
}

interface Analysis {
  algs: AnalyzedAlg[];
  moves: string[];
  times: number[];
  blamed: Set<number>;
  mistakeHint: string | null;
  localizerSummary: string | null;
}

export function SolveReconstruction({
  entry, solveType, buffers, orientation, onClose,
}: SolveReconstructionProps) {
  // `useAlgDatabase` reports readiness and kicks off the one-time fetch; the analysis below
  // depends on it, so the memo is keyed on the flag rather than on the store object.
  const dbReady = useAlgDatabase();
  const userAlgs = useUserAlgs();
  // Playback position, and the scrub position when a finger is on the staircase. The two are
  // separate because they flow opposite ways: the player pushes `playhead` out, the staircase
  // pushes `scrubTime` in. Whichever is live drives the cube, the row highlight and the readout.
  const [playhead, setPlayhead] = useState(0);
  const [scrubTime, setScrubTime] = useState<number | null>(null);
  const activeTime = scrubTime ?? playhead;
  /** Which row's alg picker is open, if any. */
  const [picking, setPicking] = useState<number | null>(null);
  /**
   * Picks made in THIS session, layered over the ones already on the entry.
   *
   * Storage is the source of truth, but re-reading it per render would mean re-reading it ~60
   * times a second during playback. The overlay is cleared when the entry changes so a pick can
   * never leak onto a different solve.
   */
  const [pickEdits, setPickEdits] = useState<Record<number, string>>({});
  useEffect(() => { setPickEdits({}); setPicking(null); }, [entry.id]);

  const algPicks = useMemo<Record<number, string>>(
    () => {
      const merged: Record<number, string> = {};
      for (const [row, alg] of decodedAlgPicks(entry)) merged[row] = alg;
      return { ...merged, ...pickEdits };
    },
    [entry, pickEdits]);

  const analysis = useMemo<Analysis | null>(() => {
    const moves = decodedMoves(entry);
    const times = decodedMoveTimes(entry);
    if (!moves?.length || !times || moves.length !== times.length) return null;

    let blamed = new Set<number>();
    let mistakeHint: string | null = null;
    let localizerSummary: string | null = null;
    let algs: AnalyzedAlg[] | null = null;

    if (entry.dnf && entry.scramble) {
      // The residual is what the localizer and the detector both read: scramble, then every
      // executed move. Anything left over is the slip.
      const residual = new CubeState();
      residual.applyAlgorithm(entry.scramble);
      for (const m of moves) residual.applyMoveString(m);

      mistakeHint = hintText(residual);
      const loc = localize(moves, residual);
      if (loc) {
        localizerSummary = loc.summary;
        blamed = new Set(loc.highlightIndices);
        // The corrected reading parses like the successful solve it almost was.
        const corrected = analyzeExcludingExtras(moves, times, loc, entry.scramble, { buffers });
        if (corrected) {
          algs = corrected.algs;
          blamed = corrected.extraIndices; // the verified blame set refines the union
        }
      }
    }

    if (!algs) algs = analyze(moves, times, { buffers });
    return { algs, moves, times, blamed, mistakeHint, localizerSummary };
  }, [entry, buffers, dbReady]);

  /**
   * Row resolution, kept OUT of the analysis memo above: a pick changes which alg a row shows,
   * and re-running the analyzer for that would cost up to its 1.5 s deadline on a messy solve
   * for a result that cannot have changed. `userAlgs.revision` is in here because recording an
   * alg the user performs also changes what an unpicked row resolves to.
   */
  const resolved = useMemo<ResolvedRow[]>(() => {
    if (!analysis) return [];
    return resolveRows({
      analysis: analysis.algs,
      db: algDatabase(),
      extraMoveIndices: analysis.blamed,
      algPicks,
    });
  }, [analysis, algPicks, dbReady, userAlgs, userAlgs.revision]);

  const schedule = useMemo(() => {
    if (!analysis || !entry.scramble) return null;
    const rows = nativeRows(analysis.algs, resolved, analysis.times);
    const scramble = applyRenderSequence(
      solvedRenderState(), entry.scramble.split(' ').filter(Boolean));
    return buildNative({
      rows, scramble, memoTime: entry.memoTime, finishTime: entry.totalTime,
    });
  }, [analysis, resolved, entry]);

  if (!analysis) {
    return (
      <div className="stack">
        <section className="panel">
          <div className="row space-between">
            <h2 style={{ margin: 0 }}>Reconstruction</h2>
            <button className="link" onClick={onClose}>Done</button>
          </div>
          <p className="hint">
            This solve was recorded before the move stream was stored, so there is nothing to
            reconstruct.
          </p>
        </section>
      </div>
    );
  }

  const activeRow = analysis.algs.findIndex(
    (a) => activeTime >= a.startTime && activeTime <= a.endTime);

  /**
   * Stores the choice on the solve AND records it as an alg the user performs.
   *
   * Both halves matter: the first makes THIS reconstruction keep showing what they did, the
   * second is what stops the app asking again on the next solve of the same case.
   */
  const recordPick = (rowIndex: number, alg: string, caseKey: string | null): void => {
    solveTimesStorage().setAlgPick(solveType, entry.id, rowIndex, alg);
    if (caseKey !== null) userAlgStore().recordUsage(alg, caseKey);
    setPickEdits((prev) => ({ ...prev, [rowIndex]: alg }));
    setPicking(null);
  };

  if (picking !== null) {
    const row = resolved[picking];
    if (row?.match) {
      return (
        <AlgPicker
          alg={analysis.algs[picking]!}
          match={row.match}
          buffers={buffers}
          picked={algPicks[picking]}
          onPick={(alg) => recordPick(picking, alg, row.match!.caseKey)}
          onClose={() => setPicking(null)}
        />
      );
    }
  }

  return (
    <div className="stack recon-level wide-level">
      <section className="panel">
        <div className="row space-between">
          <h2 style={{ margin: 0 }}>Reconstruction</h2>
          <button className="link" onClick={onClose}>Done</button>
        </div>
        <div className="row">
          <span className={entry.dnf ? 'dnf' : ''}>
            {entry.dnf ? `DNF(${entry.totalTime.toFixed(2)}/${entry.memoTime.toFixed(2)})`
              : `${entry.totalTime.toFixed(2)} / ${entry.memoTime.toFixed(2)}`}
          </span>
          <span className="muted small">
            {analysis.moves.length} moves · {analysis.algs.length} algs
          </span>
        </div>
        {entry.scramble && <p className="mono small muted">{entry.scramble}</p>}
      </section>

      {(analysis.localizerSummary || analysis.mistakeHint) && (
        <section className="panel">
          <h2>Where it went wrong</h2>
          {analysis.localizerSummary && <p className="warn-text">{analysis.localizerSummary}</p>}
          {analysis.mistakeHint && (
            <p className="hint" style={{ whiteSpace: 'pre-line' }}>{analysis.mistakeHint}</p>
          )}
        </section>
      )}

      {/*
        * The three parts side by side: the cube on the left, the solution it is replaying in
        * the middle, the staircase of that same replay on the right. They are one working
        * area, not three sections to scroll past — the player's position highlights a solution
        * row and draws a cursor on the chart at the same instant, and none of that is visible
        * when two of the three are off screen. Stacked below the breakpoint, where there is no
        * room for it (see `.recon-columns`).
        *
        * `no-player` because a solve recorded before scrambles were stored has nothing to
        * replay, and the grid must not then hand the solution the player's narrow column.
        */}
      <div className={`recon-columns${schedule ? '' : ' no-player'}`}>
        {schedule && (
          <section className="panel recon-player">
            <h2>Playback</h2>
            <CubeReconstructionPlayer
              schedule={schedule}
              orientation={orientation}
              onTimeChange={setPlayhead}
              externalScrub={scrubTime}
            />
          </section>
        )}

        <section className="panel recon-solution">
          <h2>Solution</h2>
          <p className="mono small muted">// memo {entry.memoTime.toFixed(2)}</p>
          <div className="solution">
            {analysis.algs.map((alg, i) => (
              <SolutionLine
                key={i}
                alg={alg}
                row={resolved[i]!}
                prevEnd={i > 0 ? analysis.algs[i - 1]!.endTime : entry.memoTime}
                buffers={buffers}
                active={i === activeRow}
                picked={algPicks[i] !== undefined}
                onPick={() => setPicking(i)}
              />
            ))}
          </div>
        </section>

        <section className="panel recon-graph">
          <ExecutionGraph
            algs={analysis.algs}
            moveTimes={analysis.times}
            memoTime={entry.memoTime}
            finishTime={entry.totalTime}
            buffers={buffers}
            playhead={playhead}
            scrubTime={scrubTime}
            onScrub={setScrubTime}
          />
        </section>
      </div>
    </div>
  );
}

function SolutionLine({
  alg, row, prevEnd, buffers, active, picked, onPick,
}: {
  alg: AnalyzedAlg;
  row: ResolvedRow;
  prevEnd: number;
  buffers: BufferOrder;
  active: boolean;
  picked: boolean;
  onPick: () => void;
}) {
  const label = caseLabel(alg.type, buffers);
  const segment = alg.endTime - prevEnd;
  const times = alg.endTime > 0
    ? `${alg.endTime.toFixed(2)}/${segment > 0 ? segment.toFixed(2) : '0.00'}`
    : '';

  /**
   * Several published algs share this row's executed moves, so the reconstruction genuinely
   * cannot tell which one the hands did — only the user can. A conjugate hit is excluded: it
   * carries no alternatives and no case key, and restates the execution rather than naming a
   * case, so there is nothing to choose between.
   */
  const ambiguous = row.match !== null && !row.match.isConjugate
    && row.match.alternatives.length > 1;
  /**
   * Full-strength border only while the question is still open. One of the user's own algs
   * matching the key answers it implicitly; TWO means the moves cannot separate them (a
   * regripped variant of the same alg), so the row keeps asking.
   */
  const needsChoice = ambiguous && !picked && row.match!.userAlgsInKey.length !== 1;

  // A resolved row shows the recognised alg (seam cancels applied, taken-back moves in red);
  // anything else falls back to the executed moves, with the DNF-blamed ones marked.
  const body = row.pieces
    ? row.pieces.map((p, i) => (
      <span key={i} className={p.isCorrection ? 'move-correction' : ''}>
        {i > 0 ? ' ' : ''}{p.token}
      </span>
    ))
    : alg.moves.map((m, i) => (
      <span
        key={i}
        className={row.highlights.has(i) ? 'move-blamed'
          : row.corrections.has(i) ? 'move-correction' : ''}
      >
        {i > 0 ? ' ' : ''}{m}
      </span>
    ));

  const content = (
    <>
      <span className="mono">{body}</span>
      <span className={`comment ${COLOR_CLASS[label.color]}`}>
        {' // '}{label.text}
        {alg.canceledMoves && <span className="cancel"> ({alg.canceledMoves} cancels in)</span>}
        {row.pieces === null && row.match === null && alg.type.kind !== 'mistake'
          && <span className="alg-mistake"> not recognized</span>}
      </span>
      {times && <span className="muted small mono"> {times}</span>}
    </>
  );

  const className = `solution-line${active ? ' active' : ''}`;
  if (!ambiguous) return <div className={className}>{content}</div>;

  return (
    <button
      className={`${className} pickable${needsChoice ? ' asking' : ''}`}
      title={`${row.match!.alternatives.length} published algs share these moves — tap to say which you did`}
      onClick={onPick}
    >
      {content}
    </button>
  );
}

/**
 * "Which of these did you do?" for one reconstruction row.
 *
 * The list is every published alg sharing the row's executed moves, so each entry is a genuine
 * reading of what happened — the choice is cosmetic for the cube and decisive for the user's
 * alg set.
 */
function AlgPicker({
  alg, match, buffers, picked, onPick, onClose,
}: {
  alg: AnalyzedAlg;
  match: NonNullable<ResolvedRow['match']>;
  buffers: BufferOrder;
  picked: string | undefined;
  onPick: (alg: string) => void;
  onClose: () => void;
}) {
  const label = caseLabel(alg.type, buffers);
  return (
    <div className="stack">
      <section className="panel">
        <div className="row space-between">
          <h2 style={{ margin: 0 }}>Which alg did you do?</h2>
          <button className="link" onClick={onClose}>Cancel</button>
        </div>
        <p className={`comment ${COLOR_CLASS[label.color]}`}>{label.text}</p>
        <p className="hint">
          These all turn into the same {alg.moves.length} moves, so the reconstruction cannot
          tell them apart. Your answer is remembered for the case, not just this solve.
        </p>
        <p className="mono small muted">{alg.moves.join(' ')}</p>
        <div className="alglist">
          {match.alternatives.map((candidate) => (
            <button
              key={candidate}
              className={`algrow-btn${candidate === picked ? ' mine' : ''}`}
              onClick={() => onPick(candidate)}
            >
              <span className="mono grow">{candidate}</span>
              {candidate === picked && <span className="badge star">Picked</span>}
            </button>
          ))}
        </div>
      </section>
    </div>
  );
}

/**
 * The execution staircase: cumulative moves against time, banded per alg, with a scrub.
 *
 * Drawn as inline SVG rather than a chart library — it is a step function over at most ~90
 * points, the bands have to line up with the steps exactly, and it must repaint on every frame
 * of a scrub.
 *
 * The line is a STEP function with one vertex per executed move (`stepEnd`: the count holds
 * until the move happens, then jumps). This is the whole point of the chart — interpolating
 * across an alg's span instead averages its hesitations away and draws a smooth slope for an
 * execution that was really four fast turns and a pause.
 */
function ExecutionGraph({
  algs, moveTimes, memoTime, finishTime, buffers, playhead, scrubTime, onScrub,
}: {
  algs: readonly AnalyzedAlg[];
  moveTimes: readonly number[];
  memoTime: number;
  finishTime: number;
  buffers: BufferOrder;
  playhead: number;
  scrubTime: number | null;
  onScrub: (t: number | null) => void;
}) {
  const svgRef = useRef<SVGSVGElement | null>(null);
  const model = useMemo(
    () => executionGraphModel({ algs, moveTimes, memoTime, finishTime, buffers }),
    [algs, moveTimes, memoTime, finishTime, buffers]);

  const W = 320;
  const H = 190;
  const pad = { l: 26, r: 8, t: 8, b: 18 };
  const span = model.finishTime - model.memoTime;
  const x = (t: number) => pad.l + ((t - model.memoTime) / span) * (W - pad.l - pad.r);
  const y = (n: number) =>
    H - pad.b - (n / Math.max(model.totalMoves, 1)) * (H - pad.t - pad.b);

  /** `stepEnd`: hold the previous count to the new time, then jump. */
  const stepPath = (points: readonly { t: number; count: number }[]) => {
    if (points.length === 0) return '';
    let d = `M ${x(points[0]!.t)} ${y(points[0]!.count)}`;
    for (let i = 1; i < points.length; i += 1) {
      d += ` L ${x(points[i]!.t)} ${y(points[i - 1]!.count)}`;
      d += ` L ${x(points[i]!.t)} ${y(points[i]!.count)}`;
    }
    return d;
  };

  const xTicks = Array.from({ length: 5 }, (_, i) => model.memoTime + (span * i) / 4);
  const yTicks = Array.from(
    new Set(Array.from({ length: 4 }, (_, i) =>
      Math.round((model.totalMoves * i) / 3))));

  const timeAt = useCallback((clientX: number): number => {
    const rect = svgRef.current?.getBoundingClientRect();
    if (!rect || rect.width === 0) return model.memoTime;
    const svgX = ((clientX - rect.left) / rect.width) * W;
    const frac = (svgX - pad.l) / (W - pad.l - pad.r);
    return Math.min(Math.max(model.memoTime + frac * span, model.memoTime), model.finishTime);
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [model.memoTime, model.finishTime, span]);

  const readout = scrubTime ?? (playhead > 0 ? playhead : null);
  const stage = readout === null ? null : stageAt(algs, readout, buffers);

  return (
    <div className="stack tight">
      <div className="row space-between exec-readout">
        {stage && readout !== null ? (
          <>
            <span className={`dot ${stage.color ? COLOR_CLASS[stage.color] : 'muted'}`} />
            <span className={`small strong ${stage.color ? COLOR_CLASS[stage.color] : 'muted'}`}>
              {stage.label}
            </span>
            <span className="muted small mono push-right">
              {readout.toFixed(2)}s · {moveCountAt(moveTimes, readout)} moves
            </span>
          </>
        ) : (
          <>
            <span className="small strong">Execution</span>
            <span className="muted small push-right">drag to inspect</span>
          </>
        )}
      </div>

      <svg
        ref={svgRef}
        viewBox={`0 0 ${W} ${H}`}
        className="exec-graph"
        role="img"
        aria-label="Moves executed over time"
        onPointerDown={(e) => {
          e.currentTarget.setPointerCapture(e.pointerId);
          onScrub(timeAt(e.clientX));
        }}
        onPointerMove={(e) => {
          if (e.currentTarget.hasPointerCapture(e.pointerId)) onScrub(timeAt(e.clientX));
        }}
        onPointerUp={() => onScrub(null)}
        onPointerCancel={() => onScrub(null)}
      >
        {/* Stage bands first, so every line draws on top of them. */}
        {model.bands.map((b, i) => (
          <rect
            key={i}
            x={x(b.start)}
            y={pad.t}
            width={Math.max(x(b.end) - x(b.start), 0.5)}
            height={H - pad.t - pad.b}
            className={`band ${b.color ? COLOR_CLASS[b.color] : 'pause'}`
              + (b.tint === 'bright' ? ' bright' : '')}
          />
        ))}

        {/* Gridlines under the data. */}
        {xTicks.map((t, i) => (
          <line key={`gx${i}`} x1={x(t)} y1={pad.t} x2={x(t)} y2={H - pad.b} className="grid" />
        ))}
        {yTicks.map((n, i) => (
          <line key={`gy${i}`} x1={pad.l} y1={y(n)} x2={W - pad.r} y2={y(n)} className="grid" />
        ))}

        {/* Constant-TPS reference: where the staircase would run at a perfectly even pace. */}
        <line
          x1={x(model.memoTime)} y1={y(0)}
          x2={x(model.finishTime)} y2={y(model.totalMoves)}
          className="tps-ref"
        />

        {model.segments.map((seg, i) => (
          <path key={i} d={stepPath(seg.points)} className={`stair ${COLOR_CLASS[seg.color]}`} />
        ))}

        {/* Playback cursor — hidden while scrubbing, since the scrub line marks the finger. */}
        {scrubTime === null && playhead > model.memoTime && (
          <line
            x1={x(Math.min(playhead, model.finishTime))} y1={pad.t}
            x2={x(Math.min(playhead, model.finishTime))} y2={H - pad.b}
            className="playhead"
          />
        )}
        {scrubTime !== null && (
          <line x1={x(scrubTime)} y1={pad.t} x2={x(scrubTime)} y2={H - pad.b}
            className="scrubline" />
        )}

        <line x1={pad.l} y1={H - pad.b} x2={W - pad.r} y2={H - pad.b} className="axis" />
        <line x1={pad.l} y1={pad.t} x2={pad.l} y2={H - pad.b} className="axis" />
        {yTicks.map((n, i) => (
          <text key={`ly${i}`} x={pad.l - 3} y={y(n) + 3} textAnchor="end" className="axis-label">
            {n}
          </text>
        ))}
        {xTicks.map((t, i) => (
          <text
            key={`lx${i}`}
            x={x(t)}
            y={H - 5}
            textAnchor={i === 0 ? 'start' : i === xTicks.length - 1 ? 'end' : 'middle'}
            className="axis-label"
          >
            {t.toFixed(1)}
          </text>
        ))}
      </svg>
    </div>
  );
}
