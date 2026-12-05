/**
 * The training session driven end to end against a fake cube.
 *
 * The fake replays real move strings through a `CubeState`, exactly as the BLE layer does, and
 * cases are executed by turning the cube along a solver-derived sequence that genuinely reaches
 * the case state. So these exercise the real completion path rather than a mocked shortcut —
 * which matters, because the auto-learn rule turns on whether the recorded stream replays.
 */

import { afterEach, beforeAll, describe, expect, it, vi } from 'vitest';
import { CubeState } from '../src/cube/CubeState';
import { AppSettings } from '../src/settings/appSettings';
import { memoryKV } from '../src/settings/kv';
import { TimesStorage } from '../src/storage/timesStorage';
import { memoryAsyncKV } from '../src/storage/kv';
import { warmUp } from '../src/solve/cubeSolver';
import { scrambleMoves } from '../src/solve/scrambleGenerator';
import {
  ALL_CASES, TrainingSession, defaultTrainingConfig, stateKey,
  type TrainingConfig, type TrainingCubeSource, type TrainingExecution,
} from '../src/training/trainingSession';

beforeAll(() => { warmUp(); }, 120_000);

/** A cube that applies move strings, mirroring what `CubeConnection` does with BLE events. */
class FakeCube implements TrainingCubeSource {
  cubeState = new CubeState();
  moveCount = 0;
  private listeners = new Set<(e: { moveString: string; timestamp: number }) => void>();
  clock = 0;

  resetCubeState(): void {
    this.cubeState = new CubeState();
    this.moveCount = 0;
  }

  subscribeMoves(listener: (e: { moveString: string; timestamp: number }) => void): () => void {
    this.listeners.add(listener);
    return () => void this.listeners.delete(listener);
  }

  /** Turn the cube, advancing the clock by `dt` seconds per move. */
  turn(moves: string | readonly string[], dt = 0.1): void {
    const list = typeof moves === 'string' ? moves.split(' ').filter(Boolean) : moves;
    for (const m of list) {
      this.clock += dt;
      this.cubeState.applyMoveString(m);
      this.moveCount++;
      for (const l of [...this.listeners]) l({ moveString: m, timestamp: this.clock });
    }
  }

  /**
   * Applies moves to the tracked state WITHOUT emitting events — a dropped BLE notification.
   * The cube ends up where the case wants it while the recorded stream disagrees.
   */
  applySilently(moves: string): void {
    for (const m of moves.split(' ').filter(Boolean)) {
      this.cubeState.applyMoveString(m);
      this.moveCount++;
    }
  }
}

function makeSession(overrides: Partial<TrainingConfig> = {}, learner?: {
  learn(e: TrainingExecution[], c: TrainingConfig): void;
  mainAlg(k: string): string | null;
}) {
  const cube = new FakeCube();
  const settings = new AppSettings(memoryKV());
  const storage = new TimesStorage(memoryAsyncKV());
  const config: TrainingConfig = { ...defaultTrainingConfig(), ...overrides };
  // Deterministic shuffle so a failure is reproducible.
  let s = 424242;
  const rng = () => { s ^= s << 13; s ^= s >>> 17; s ^= s << 5; return (s >>> 0) / 0x100000000; };
  const session = new TrainingSession(
    config, cube, storage, settings, learner ?? null, rng, () => cube.clock,
  );
  return { session, cube, storage, settings };
}

/** The moves that take a solved cube to `target` — how the user would actually execute the case. */
function movesFor(target: CubeState): string[] {
  return scrambleMoves(target);
}

/** Executes the session's current case for real, optionally pausing first (reaction time). */
function executeCurrentCase(
  session: TrainingSession, cube: FakeCube, reaction = 0.3, dt = 0.05,
): void {
  const target = session.expectedStates[session.currentPairIndex];
  if (!target) throw new Error('no current case');
  cube.clock += reaction;
  cube.turn(movesFor(target), dt);
}

describe('session setup', () => {
  it('generates a full LTCT session and reports progress', () => {
    const { session } = makeSession({ pieceType: 'ltct', caseCount: ALL_CASES });
    session.startSession();
    expect(session.isActive).toBe(true);
    expect(session.pairs.length).toBeGreaterThan(100);
    expect(session.expectedStates.length).toBe(session.pairs.length);
    expect(session.phase).toBe('showingPair');
    expect(session.progress).toBe(0);
  });

  it('honours caseCount', () => {
    const { session } = makeSession({ pieceType: 'corner2Twist', caseCount: 10 });
    session.startSession();
    expect(session.pairs.length).toBe(10);
    expect(new Set(session.pairs).size).toBe(10);
  });

  it('trains only the selected cases', () => {
    const { session } = makeSession({
      pieceType: 'edgeTwist',
      caseCount: ALL_CASES,
      selectedPairs: new Set(['XA', 'XB']),
    });
    session.startSession();
    expect(session.pairs.slice().sort()).toEqual(['XA', 'XB']);
  });

  it('does not start with an empty selection', () => {
    const { session } = makeSession({ pieceType: 'edgeTwist', selectedPairs: new Set() });
    session.startSession();
    expect(session.isActive).toBe(false);
  });
});

describe('executing a case', () => {
  it('completes a pair when the cube reaches the case state, and records the time', () => {
    const { session, cube, storage } = makeSession({
      pieceType: 'corner', mode: 'single', buffer: 'UFR', firstTarget: 'A', caseCount: ALL_CASES,
    });
    session.startSession();
    const pair = session.pairs[0]!;

    executeCurrentCase(session, cube);

    expect(session.currentPairIndex).toBe(1);
    const entry = storage.entry('corners BLD', 'UFR', pair);
    expect(entry.count).toBe(1);
    expect(entry.lastTotal).toBeGreaterThan(0);
    expect(entry.reaction(0)).toBeCloseTo(0.35, 2); // 0.3 pause + the first move's own 0.05
  });

  it('records nothing in learning mode', () => {
    const { session, cube, storage } = makeSession({
      pieceType: 'corner', mode: 'single', caseCount: ALL_CASES, learningMode: true,
    });
    session.startSession();
    const pair = session.pairs[0]!;
    executeCurrentCase(session, cube);
    expect(session.currentPairIndex).toBe(1);
    expect(storage.entry('corners BLD', 'UFR', pair).count).toBe(0);
  });

  it('files a genuinely executed case for auto-learn', () => {
    const learned: TrainingExecution[] = [];
    const { session, cube } = makeSession(
      { pieceType: 'corner', mode: 'single', caseCount: 3 },
      { learn: (e) => { learned.push(...e); }, mainAlg: () => null },
    );
    session.startSession();
    const first = session.pairs[0]!;
    const firstState = session.expectedStates[0]!;
    const executed = movesFor(firstState);

    executeCurrentCase(session, cube);
    expect(session.currentPairIndex).toBe(1);

    session.stopSession();
    expect(learned.length).toBeGreaterThan(0);
    const filed = learned.find((e) => e.pair === first);
    expect(filed, 'the executed case was not filed').toBeDefined();
    expect(filed!.moves).toEqual(executed);
    expect(stateKey(filed!.state)).toBe(stateKey(firstState));
  });

  it('does not file an execution whose stream does not replay to the case state', () => {
    const learned: TrainingExecution[] = [];
    const { session, cube } = makeSession(
      { pieceType: 'corner', mode: 'single', caseCount: ALL_CASES },
      { learn: (e) => { learned.push(...e); }, mainAlg: () => null },
    );
    session.startSession();
    const target = session.expectedStates[0]!;
    const moves = movesFor(target);

    // One move in the middle is lost on the wire: the cube still ends on the case state (so
    // the pair completes on the final move's event), but the recorded stream is a move short.
    const drop = Math.floor(moves.length / 2);
    cube.turn(moves.slice(0, drop));
    cube.applySilently(moves[drop]!);
    cube.turn(moves.slice(drop + 1));
    expect(session.currentPairIndex).toBe(1);

    session.stopSession();
    expect(learned).toEqual([]);
  });

  it('detects a cancelled composition and skips both cases', () => {
    const { session, cube } = makeSession({
      pieceType: 'corner', mode: 'single', caseCount: ALL_CASES,
    });
    session.startSession();
    const a = session.expectedStates[0]!;
    const b = session.expectedStates[1]!;
    const composed = a.applying(b);
    expect(composed.isSolved).toBe(false);

    // Execute both algs back to back without resetting in between.
    cube.turn(movesFor(composed));
    expect(session.currentPairIndex).toBe(2);
  });
});

describe('learning-mode reveal', () => {
  const learner = { learn: () => {}, mainAlg: () => "R U R' U'" };
  const start = () => {
    vi.useFakeTimers();
    const made = makeSession(
      { pieceType: 'corner', mode: 'single', caseCount: ALL_CASES, learningMode: true }, learner,
    );
    made.session.startSession();
    return made;
  };
  afterEach(() => { vi.useRealTimers(); });

  it('reveals the alg 3 s after the case appears with no move', () => {
    const { session } = start();
    vi.advanceTimersByTime(2900);
    expect(session.revealedAlg).toBeNull();
    vi.advanceTimersByTime(200);
    expect(session.revealedAlg).toBe("R U R' U'");
  });

  it('reveals the alg 5 s after the last move when the user stalls mid-alg', () => {
    const { session, cube } = start();
    vi.advanceTimersByTime(1000);
    cube.turn('R');
    vi.advanceTimersByTime(4000);
    cube.turn('U'); // restarts the clock
    vi.advanceTimersByTime(4900);
    expect(session.revealedAlg).toBeNull();
    vi.advanceTimersByTime(200);
    expect(session.revealedAlg).toBe("R U R' U'");
  });

  it('keeps a revealed alg on screen when the user starts turning', () => {
    const { session, cube } = start();
    vi.advanceTimersByTime(3100);
    cube.turn('R');
    expect(session.revealedAlg).toBe("R U R' U'");
  });

  it('never reveals while paused', () => {
    const { session, cube } = start();
    cube.turn('D D D D');
    expect(session.isPaused).toBe(true);
    vi.advanceTimersByTime(10_000);
    expect(session.revealedAlg).toBeNull();
  });
});

describe('cube gestures', () => {
  it('U4 re-anchors the cube', () => {
    const { session, cube } = makeSession({ pieceType: 'corner', mode: 'single', caseCount: ALL_CASES });
    session.startSession();
    cube.turn("R U R'");
    expect(cube.cubeState.isSolved).toBe(false);
    cube.turn('U U U U');
    expect(cube.cubeState.isSolved).toBe(true);
    expect(session.isPaused).toBe(false);
    expect(session.isActive).toBe(true);
  });

  it('D4 pauses, and U U- resumes the same case', async () => {
    const { session, cube } = makeSession({ pieceType: 'corner', mode: 'single', caseCount: ALL_CASES });
    session.startSession();
    const pairBefore = session.pairs[session.currentPairIndex];

    cube.turn('D D D D');
    expect(session.isPaused).toBe(true);

    cube.turn("U U'");
    await Promise.resolve(); // resume defers by a microtask
    expect(session.isPaused).toBe(false);
    expect(session.pairs[session.currentPairIndex]).toBe(pairBefore);
  });

  it('does not treat U U- as resume during a running session', () => {
    const { session, cube } = makeSession({ pieceType: 'corner', mode: 'single', caseCount: ALL_CASES });
    session.startSession();
    cube.turn("U U'");
    expect(session.isPaused).toBe(false);
    expect(session.isActive).toBe(true);
  });
});

describe('repeat passes', () => {
  it('re-runs slow pairs and finally reports the unfinished ones', () => {
    const { session, cube } = makeSession({
      pieceType: 'edgeTwist',
      caseCount: 2,
      threshold: 0.01, // everything counts as slow
      maxRepeats: 1,
    });
    session.startSession();
    const trained = new Set(session.pairs);

    // Complete every case slowly, through the first pass and the one repeat pass.
    for (let guard = 0; guard < 20 && session.isActive; guard++) {
      executeCurrentCase(session, cube, 5, 0.05);
    }

    expect(session.phase).toBe('finished');
    expect(session.unfinishedPairs.length).toBeGreaterThan(0);
    for (const p of session.unfinishedPairs) expect(trained.has(p)).toBe(true);
    // Deduped for the finished screen's list identity.
    expect(new Set(session.unfinishedPairs).size).toBe(session.unfinishedPairs.length);
  }, 60_000);

  it('finishes without repeats when every case is fast', () => {
    const { session, cube } = makeSession({
      pieceType: 'edgeTwist', caseCount: 2, threshold: 1000, maxRepeats: 3,
    });
    session.startSession();
    const total = session.pairs.length;
    for (let i = 0; i < total; i++) executeCurrentCase(session, cube, 0.01, 0.001);
    expect(session.phase).toBe('finished');
    expect(session.unfinishedPairs).toEqual([]);
    expect(session.sessionLog.length).toBe(total);
  }, 60_000);
});

describe('labels', () => {
  it('adds the LTCT third letter and rewrites a buffer 2-twist', () => {
    const { session } = makeSession({ pieceType: 'ltct' });
    expect(session.caseLabel('AJ').text).toBe('AJ B');
    expect(session.caseLabel('AJ').memoPair).toBe('AJ');

    const { session: twist } = makeSession({ pieceType: 'corner2Twist' });
    expect(twist.caseLabel('XJ').text).toBe('JB');
  });

  it('remaps through the user display scheme without touching the memo key', () => {
    const cube = new FakeCube();
    const settings = new AppSettings(memoryKV());
    // Rename the sticker canonical "A" points at (UBL) to "Q".
    settings.cornerLetters = { ...settings.cornerLetters, UBL: 'Q' };
    const session = new TrainingSession(
      { ...defaultTrainingConfig(), pieceType: 'corner' },
      cube, new TimesStorage(memoryAsyncKV()), settings,
    );
    expect(session.displayLabel('AJ')).toBe('QJ');
    // The memo dictionary is keyed by DISPLAY letters, so the word follows the new spelling.
    settings.memoWords = { QJ: 'quilt' };
    expect(session.memoWord('AJ')).toBe('quilt');
  });
});
