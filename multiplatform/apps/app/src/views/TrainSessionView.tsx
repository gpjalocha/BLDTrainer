/**
 * The live training screen — the React counterpart of `Views/TrainingSessionView.swift`.
 *
 * Subscribes to the `TrainingSession` itself (not to the cube), so the screen re-renders on
 * anything the session changes — including a learning-mode reveal that fires on a timer with no
 * move behind it. In the Swift app that gap was a real bug: the reveal's 3 s timer fired on
 * time but the alg only appeared on the user's NEXT turn, because the only thing re-rendering
 * the screen was the per-packet cube observation.
 */

import { useEffect, useMemo, useRef, useState, useSyncExternalStore } from 'react';
import {
  TrainingSession, displayShowsLetters, displayShowsWord, makeAlgLearner,
  type TrainingConfig, type TrainingCubeSource, type TrainingLearnOutcome,
} from '@bld/core';
import { MoveShortcut } from '@bld/core';
import { userAlgStore } from '@bld/core';
import { loadAlgDatabase } from '../store/algStore';

function fmt(seconds: number): string {
  return seconds.toFixed(2);
}

export function TrainSessionView({
  config, cube, onExit,
}: {
  config: TrainingConfig;
  cube: TrainingCubeSource;
  onExit: () => void;
}) {
  // What the post-session auto-learn found. Held here rather than on the session, which
  // deliberately knows nothing about the alg database.
  const [outcome, setOutcome] = useState<TrainingLearnOutcome | null>(null);
  const [playedFlashId, setPlayedFlashId] = useState(0);

  // One session per mount. A config change means the user went back to the menu and started
  // again, which remounts this component.
  const sessionRef = useRef<TrainingSession | null>(null);
  if (sessionRef.current === null) {
    sessionRef.current = new TrainingSession(config, cube, undefined, undefined,
      makeAlgLearner(setOutcome));
  }
  const session = sessionRef.current;

  useSyncExternalStore(session.subscribe, session.getRevision, session.getRevision);

  useEffect(() => {
    // Learning mode reveals the case's main alg, so the database has to be in memory before the
    // first hesitation rather than after it.
    void loadAlgDatabase();
    session.startSession();
    return () => session.stopSession();
  }, [session]);

  const pair = session.pairs[session.currentPairIndex];
  const label = pair === undefined ? '' : session.displayLabel(pair);
  const word = pair === undefined ? '' : session.memoWord(pair);
  const nextPair = session.pairs[session.currentPairIndex + 1];
  const nextLabel = nextPair === undefined ? '' : session.displayLabel(nextPair);

  const showLetters = displayShowsLetters(config.display);
  const showWord = displayShowsWord(config.display);
  // Word-only promotes the word into the big slot.
  const headline = showLetters ? label : word;
  const subline = showLetters && showWord && word !== label ? word : '';

  const sessionAverage = useMemo(() => {
    if (!session.sessionLog.length) return 0;
    return session.sessionLog.reduce((a, e) => a + e.totalTime, 0) / session.sessionLog.length;
  }, [session.sessionLog.length, session.revision]);

  // Keyed by the completion id so every finished case remounts it and replays the animation.
  // Dropped once played: the element moves between screens (session → paused → session), and a
  // remount there would otherwise replay a stale blink.
  const completion = session.completionFlash;
  const flash = completion && completion.id > playedFlashId && (
    <div
      key={completion.id}
      className={`completion-flash ${completion.underThreshold ? 'under' : 'over'}`}
      onAnimationEnd={() => setPlayedFlashId(completion.id)}
      aria-hidden="true"
    />
  );

  if (session.phase === 'finished') {
    return (
      <>
      {flash}
      <FinishedView
        session={session}
        average={sessionAverage}
        outcome={outcome}
        onAnswer={(caseKey, alg) => {
          const store = userAlgStore();
          store.recordUsage(alg, caseKey);
          store.clearChoice(caseKey);
          setOutcome((o) => (o ? { ...o, choices: o.choices.filter((c) => c.caseKey !== caseKey) } : o));
        }}
        onSkip={(caseKey) => {
          setOutcome((o) => (o ? { ...o, choices: o.choices.filter((c) => c.caseKey !== caseKey) } : o));
        }}
        onExit={onExit}
      />
      </>
    );
  }

  // Checked AHEAD of the phase switch: pausing leaves the phase pointing at the interrupted
  // case, and the whole point is that the case is off screen.
  if (session.isPaused) {
    return (
      <section className="panel session">
        <h2>Session paused</h2>
        <p className="hint">The case is hidden and this attempt was discarded.</p>
        <button className="primary" onClick={() => session.resumeSession()}>
          Resume · {MoveShortcut.uInverseLabel}
        </button>
        <button onClick={onExit}>End session</button>
      </section>
    );
  }

  return (
    <div className="stack">
      {flash}
      <section className="panel session">
        <div className="row space-between">
          <span className="muted">
            {session.currentPairIndex + 1} / {session.pairs.length}
            {config.learningMode ? ' · learning' : ''}
          </span>
          <span className="muted">
            {session.sessionLog.length ? `avg ${fmt(sessionAverage)}` : ''}
          </span>
        </div>

        <div className="progress"><div style={{ width: `${session.progress * 100}%` }} /></div>

        <div className="case">{headline}</div>
        {subline && <div className="case-word">{subline}</div>}

        {/* Fixed-height slot so the letters never jump when the alg appears. */}
        {config.learningMode && (
          <div className="reveal">{session.revealedAlg ?? ''}</div>
        )}

        {nextLabel && <div className="next">next · {nextLabel}</div>}

        {session.lastTotalTime > 0 && (
          <div className="muted last-time">
            last {fmt(session.lastTotalTime)} s · react {fmt(session.lastReactionTime)} s
          </div>
        )}
      </section>

      <div className="row">
        <button onClick={() => session.resetCurrentCase()}>
          Reset cube · {MoveShortcut.uQuadLabel}
        </button>
        <button onClick={() => session.pauseSession()}>
          Pause · {MoveShortcut.dQuadLabel}
        </button>
        <button className="danger" onClick={onExit}>End</button>
      </div>
    </div>
  );
}

function FinishedView({
  session, average, outcome, onAnswer, onSkip, onExit,
}: {
  session: TrainingSession;
  average: number;
  outcome: TrainingLearnOutcome | null;
  onAnswer: (caseKey: string, alg: string) => void;
  onSkip: (caseKey: string) => void;
  onExit: () => void;
}) {
  const times = session.sessionLog.map((e) => e.totalTime);
  const best = times.length ? Math.min(...times) : 0;
  const worst = times.length ? Math.max(...times) : 0;

  return (
    <div className="stack">
      <section className="panel">
        <h2>Session finished</h2>
        <div className="summary">
          <div><span className="k">Cases</span><span className="v">{session.sessionLog.length}</span></div>
          <div><span className="k">Average</span><span className="v">{fmt(average)}</span></div>
          <div><span className="k">Best</span><span className="v">{fmt(best)}</span></div>
          <div><span className="k">Worst</span><span className="v">{fmt(worst)}</span></div>
        </div>
        {session.config.learningMode && (
          <p className="hint">Learning mode — nothing was recorded.</p>
        )}
      </section>

      {outcome && (outcome.learnedMains.length > 0 || outcome.learnedAlternatives.length > 0) && (
        <section className="panel">
          <p className="hint ok">
            {outcome.learnedMains.length > 0
              && `Learned a main alg for ${outcome.learnedMains.length} case(s). `}
            {outcome.learnedAlternatives.length > 0
              && `Recorded ${outcome.learnedAlternatives.length} alternative alg(s).`}
          </p>
        </section>
      )}

      {outcome && outcome.choices.length > 0 && (
        <section className="panel">
          <h2>Which alg did you do?</h2>
          <p className="hint">
            These executions match several published algs — the moves are identical, so only you
            know which. Skipping is fine: the question waits in the 📖 column.
          </p>
          {outcome.choices.map((choice) => (
            <div className="confirm" key={choice.caseKey}>
              <p>{session.displayLabel(choice.pair)}</p>
              {choice.candidates.map((alg) => (
                <button
                  key={alg}
                  className="algrow-btn"
                  onClick={() => onAnswer(choice.caseKey, alg)}
                >
                  <span className="mono">{alg}</span>
                </button>
              ))}
              <button className="link" onClick={() => onSkip(choice.caseKey)}>Skip</button>
            </div>
          ))}
        </section>
      )}

      {outcome && outcome.unknown.length > 0 && (
        <section className="panel">
          <h2>No published alg</h2>
          <p className="hint">
            {outcome.unknown.length} case(s) were executed with an alg the database does not
            have: {outcome.unknown.map((u) => session.displayLabel(u.pair)).join(', ')}.
          </p>
        </section>
      )}

      {session.unfinishedPairs.length > 0 && (
        <section className="panel">
          <h2>Still over the threshold</h2>
          <div className="row">
            {session.unfinishedPairs.map((p) => (
              <span className="chip" key={p}>{session.displayLabel(p)}</span>
            ))}
          </div>
        </section>
      )}

      <div className="dock">
        <button className="primary" onClick={onExit}>Back to menu</button>
      </div>
    </div>
  );
}
