/**
 * Port of `BLDTrainer/Models/TrainingSessionViewModel.swift`.
 *
 * Drives the training phases `idle -> showingPair -> executing -> completed -> finished`.
 *
 * Key invariants carried over from the Swift original:
 * - The cube is re-anchored at the start of every pair, so the tracked state is always
 *   relative to a freshly solved cube and `expectedStates[i]` is NOT cumulative.
 * - Alg cancellation: executing pairs i and i+1 without resetting is detected by composing
 *   the expected states (`checkForCancelledStates`), and only for the free-buffer 3-cycle
 *   types — a fixed-buffer case-table type composing would just be a false skip.
 * - Slow pairs come round again for at most `maxRepeats` passes; whatever is still slow at the
 *   cutoff lands in `unfinishedPairs`.
 * - Every cube gesture is net-identity, so recognising one can never disturb the case being
 *   trained. `U U'` is matched ONLY while paused (during a session it is an ordinary mistake
 *   correction).
 *
 * Framework-agnostic: the cube arrives through `TrainingCubeSource` and observers subscribe
 * with `subscribe`, so this runs unchanged in a test, in React, or anywhere else.
 */

import { CubeState } from '../cube/CubeState';
import type { PieceType } from '../bld/stickerMap';
import { usesCaseTable } from '../bld/stickerMap';
import type { SolveOrder } from '../bld/letters';
import { displayRemap, memoWord as lookupMemoWord, type CaseLabel } from '../bld/letters';
import {
  expectedStates as generateExpectedStates, generateCorner2TwistCases, generateCorner3TwistCases,
  generateEdgeTwistCases, generateLTCTCases, generateParityCases, generatePairs, labelLetters,
  marathonPool, shuffled, type Rng,
} from '../bld/pairGenerator';
import { appSettings, type AppSettings } from '../settings/appSettings';
import { timesStorage, type TimesStorage } from '../storage/timesStorage';
import { fluency } from '../solve/derivedStats';
import { MoveShortcut, MoveShortcutDetector } from '../solve/moveShortcut';
import { stateKey } from '../algs/algDatabase';

// MARK: - Configuration

export type TrainingMode = 'single' | 'marathon';

/** How a case is presented during the session — nothing but the session screen changes. */
export type PairDisplay = 'both' | 'letters' | 'word';

export const PAIR_DISPLAY_LABELS: Readonly<Record<PairDisplay, string>> = {
  both: 'Both', letters: 'Letters', word: 'Word',
};

export function displayShowsLetters(d: PairDisplay): boolean { return d !== 'word'; }
export function displayShowsWord(d: PairDisplay): boolean { return d !== 'letters'; }

/**
 * How a session draws `caseCount` cases out of a bigger pool. Both non-random modes always
 * deliver the requested count: they rank the WHOLE pool (untrained cases included) and take the
 * head, so a barely-trained buffer fills up with untrained cases rather than yielding a short
 * session.
 */
export type CasePriority = 'none' | 'slowest' | 'lessTrained';

export const CASE_PRIORITY_LABELS: Readonly<Record<CasePriority, string>> = {
  none: 'None', slowest: 'Slowest', lessTrained: 'Less trained',
};

/**
 * Fraction of the draw filled at random rather than off the ranking. Drilling the literal top-N
 * slowest cases means the same cases every session until their averages move, and never seeing
 * the rest — a fifth kept random keeps the whole set in rotation.
 */
export function casePriorityRandomShare(p: CasePriority): number {
  return p === 'none' ? 1 : p === 'slowest' ? 0.2 : 0;
}

export const CASE_PRIORITY_HELP: Readonly<Record<CasePriority, string>> = {
  none: 'Cases are drawn uniformly at random.',
  slowest:
    '80% of the session is drawn from your slowest cases (by all-time trimmed average), the '
    + 'other 20% at random so the rest of the set still comes up. Untrained cases rank below '
    + 'every trained one.',
  lessTrained: 'The cases you have trained least often come first, never-trained ones included.',
};

/** How long learning mode waits for the first move before showing the alg, in seconds. */
export const LEARNING_REVEAL_DELAY = 3;

/**
 * How long learning mode waits after the most recent move before showing the alg, in seconds:
 * a user who started turning and got stuck mid-alg needs it as much as one who never started.
 * Longer than `LEARNING_REVEAL_DELAY` because a short pause to think between moves is normal
 * execution, not a request for help.
 */
export const LEARNING_STALL_DELAY = 5;

/** Sentinel for "train everything" — the menu's ALL option. */
export const ALL_CASES = Number.MAX_SAFE_INTEGER;

export interface TrainingConfig {
  pieceType: PieceType;
  buffer: string;
  firstTarget: string;
  mode: TrainingMode;
  /** How many cases to draw from the pool the type would otherwise train in full. */
  caseCount: number;
  casePriority: CasePriority;
  threshold: number;
  /** Repeat passes over still-slow pairs before the session force-finishes. */
  maxRepeats: number;
  ltctSubsets: ReadonlySet<string>;
  /** 3-twist / 2-twist: which U/D subsets. Order-free, so there is no "DU". */
  twistSubsets: ReadonlySet<string>;
  /** Parity only: the mental swap, and the solve order captured at session start. */
  paritySwap: string;
  parityOrder: SolveOrder;
  /** Learning mode: nothing is recorded and the main alg appears after a hesitation. */
  learningMode: boolean;
  display: PairDisplay;
  /** Train just these cases (the menu's alg table). Null = all. */
  selectedPairs: ReadonlySet<string> | null;
}

export function defaultTrainingConfig(): TrainingConfig {
  return {
    pieceType: 'corner',
    buffer: 'UFR',
    firstTarget: 'A',
    mode: 'single',
    caseCount: ALL_CASES,
    casePriority: 'none',
    threshold: 2,
    maxRepeats: 3,
    ltctSubsets: new Set(['UU', 'UD', 'DU', 'DD']),
    twistSubsets: new Set(['UU', 'UD', 'DD']),
    paritySwap: 'UF-UR',
    parityOrder: 'ceec',
    learningMode: false,
    display: 'both',
    selectedPairs: null,
  };
}

export function categoryFor(pieceType: PieceType): string {
  switch (pieceType) {
    case 'corner': return 'corners BLD';
    case 'edge': return 'edges BLD';
    case 'ltct': return 'LTCT';
    case 'corner3Twist': return 'corners BLD 3-twists';
    case 'corner2Twist': return 'corners BLD 2-twists';
    case 'edgeTwist': return 'edges BLD twists';
    case 'parity': return 'parity';
  }
}

/**
 * Buffer axis of the storage key. Parity cases differ per mental swap — the same letter under a
 * different swap is a different alg — so the swap is part of the key.
 */
export function storageBufferFor(config: TrainingConfig): string {
  return config.pieceType === 'parity' ? `${config.buffer} ${config.paritySwap}` : config.buffer;
}

// MARK: - Phases and events

export type TrainingPhase = 'idle' | 'showingPair' | 'executing' | 'completed' | 'finished';

export interface TrainingLogEntry {
  id: string;
  pair: string;
  memo: string;
  totalTime: number;
  reactionTime: number;
  tps: number;
  timestamp: number;
}

/** One case's completed execution, for the post-session alg auto-learn. */
export interface TrainingExecution {
  pair: string;
  state: CubeState;
  moves: string[];
}

/** The cube surface a session needs. `CubeConnection` satisfies this through a thin adapter. */
export interface TrainingCubeSource {
  readonly cubeState: CubeState;
  readonly moveCount: number;
  resetCubeState(): void;
  /** Returns an unsubscribe function. Timestamps are in seconds. */
  subscribeMoves(listener: (event: { moveString: string; timestamp: number }) => void): () => void;
}

/**
 * The collaborator that turns recorded executions into learned algs. Supplied by the app once
 * the alg database is available; a session runs perfectly well without one.
 */
export interface AlgLearner {
  learn(executions: TrainingExecution[], config: TrainingConfig): void;
  /** The case's main alg, for learning mode's reveal. Keyed by `stateKey`. */
  mainAlg(caseKey: string): string | null;
}

// The case-state identity comes from the alg layer, not from here: `UserAlgStore` keys main
// algs by it and those keys travel between devices in a backup file, so there must be exactly
// one definition and it must match the Swift app's byte for byte.
export { stateKey };

// MARK: - Session

export class TrainingSession {
  phase: TrainingPhase = 'idle';
  currentPairIndex = 0;
  pairs: string[] = [];
  expectedStates: CubeState[] = [];
  currentMemo = '';
  nextMemo = '';
  lastTotalTime = 0;
  lastReactionTime = 0;
  sessionLog: TrainingLogEntry[] = [];
  isActive = false;
  isPaused = false;
  /** Pairs still over the threshold when the session ended because `maxRepeats` ran out. */
  unfinishedPairs: string[] = [];
  /** Learning mode: the current case's main alg once revealed. Cleared at every new pair. */
  revealedAlg: string | null = null;
  /**
   * The latest completed case's verdict against `config.threshold`, driving the session
   * screen's green (at or under) / red (over) blink. `id` advances on every completion so two
   * greens in a row each blink.
   */
  completionFlash: { id: number; underThreshold: boolean } | null = null;

  revision = 0;
  private listeners = new Set<() => void>();

  private unsubscribeMoves: (() => void) | null = null;

  // Timing
  private startTime: number | null = null;
  private firstMoveTime: number | null = null;
  private moveCountAtStart = 0;
  /** Seconds from the pair's start to each executed move — the input `fluency` needs. */
  private moveTimes: number[] = [];
  /** The current pair's executed moves, in the user's solving orientation. */
  private pairMoves: string[] = [];
  /** One clean execution per case (latest wins), collected across the session's passes. */
  private executions = new Map<string, TrainingExecution>();
  private didLearnAlgs = false;

  // Repeat-pass tracking
  private slowPairIndices: number[] = [];
  private repeatPassCount = 0;

  private revealTimer: ReturnType<typeof setTimeout> | null = null;

  /** Cube-driven shortcuts (reset / pause / resume). Every pattern is net-identity. */
  private shortcuts = new MoveShortcutDetector();

  constructor(
    public config: TrainingConfig,
    private cube: TrainingCubeSource,
    private storage: TimesStorage = timesStorage(),
    private settings: AppSettings = appSettings(),
    private algLearner: AlgLearner | null = null,
    private rng: Rng = Math.random,
    /** Injectable clock in seconds, so tests need no wall time. */
    private now: () => number = () => Date.now() / 1000,
  ) {}

  subscribe = (l: () => void): (() => void) => {
    this.listeners.add(l);
    return () => void this.listeners.delete(l);
  };

  getRevision = (): number => this.revision;

  private notify(): void {
    this.revision++;
    for (const l of this.listeners) l();
  }

  // MARK: - Setup

  startSession(): void {
    this.generatePairs();
    if (!this.pairs.length) return;
    this.isActive = true;
    this.isPaused = false;
    this.phase = 'idle';
    this.currentPairIndex = 0;
    this.sessionLog = [];
    this.slowPairIndices = [];
    this.repeatPassCount = 0;
    this.unfinishedPairs = [];
    this.executions.clear();
    this.didLearnAlgs = false;
    this.advanceToNextPair();
  }

  /**
   * Ends the session early. The executions so far are still worth learning from — a session
   * abandoned at case 60 of 66 saw 60 real algs — so the same auto-learn pass runs.
   */
  stopSession(): void {
    this.isActive = false;
    this.isPaused = false;
    this.phase = 'idle';
    this.cancelReveal();
    this.unsubscribe();
    this.learnAlgsFromSession();
    this.notify();
  }

  private unsubscribe(): void {
    this.unsubscribeMoves?.();
    this.unsubscribeMoves = null;
  }

  private generatePairs(): void {
    const chosen = this.config.selectedPairs;
    const keep = <T extends { pair: string }>(list: T[]): T[] =>
      chosen ? list.filter((c) => chosen.has(c.pair)) : list;

    switch (this.config.pieceType) {
      case 'ltct':
        return this.setCases(this.drawCases(keep(generateLTCTCases(this.config.ltctSubsets)), (c) => c.pair));
      case 'corner3Twist':
        return this.setCases(this.drawCases(keep(generateCorner3TwistCases(this.config.twistSubsets)), (c) => c.pair));
      case 'corner2Twist':
        return this.setCases(this.drawCases(keep(generateCorner2TwistCases(this.config.twistSubsets)), (c) => c.pair));
      case 'edgeTwist':
        return this.setCases(this.drawCases(keep(generateEdgeTwistCases()), (c) => c.pair));
      case 'parity': {
        let cases = generateParityCases(
          this.config.parityOrder, this.config.buffer, this.config.paritySwap, this.settings.buffers);
        if (chosen) cases = cases.filter((c) => chosen.has(c.letter));
        const drawn = this.drawCases(cases, (c) => c.letter);
        this.pairs = drawn.map((c) => c.letter);
        this.expectedStates = drawn.map((c) => c.state);
        return;
      }
      default:
        break;
    }

    if (this.config.mode === 'single') {
      let generated = generatePairs(
        this.config.pieceType, this.config.buffer, this.config.firstTarget,
        this.settings.buffers, this.rng);
      // The menu's alg table: deselected rows and (with "Include inverse" off) the
      // target-leading inverse pairs are dropped here.
      if (chosen) generated = generated.filter((p) => chosen.has(p));
      this.pairs = this.drawCases(generated, (p) => p);
    } else {
      const pool = marathonPool(this.config.pieceType, this.config.buffer, this.settings.buffers);
      this.pairs = this.drawCases(pool, (p) => p);
    }
    this.expectedStates = generateExpectedStates(
      this.config.pieceType, this.config.buffer, this.pairs, this.settings.buffers);
  }

  /** Publishes a drawn case list; the case-table types carry their own states. */
  private setCases(cases: { pair: string; state: CubeState }[]): void {
    this.pairs = cases.map((c) => c.pair);
    this.expectedStates = cases.map((c) => c.state);
  }

  /**
   * Draws `caseCount` of `cases` per `casePriority`, shuffled.
   *
   * Ranking is over the WHOLE pool, so the requested count is always met. The picked set is
   * then shuffled: priority decides WHICH cases are trained, never the order they come up in
   * (a fixed slowest-first order would also leak the ranking to the user mid-session).
   */
  private drawCases<C>(cases: C[], pairOf: (c: C) => string): C[] {
    const count = this.config.caseCount;
    if (count <= 0 || count >= cases.length) return shuffled(cases, this.rng);

    const category = categoryFor(this.config.pieceType);
    const buffer = storageBufferFor(this.config);

    let key: ((c: C) => number) | null = null;
    if (this.config.casePriority === 'slowest') {
      // Untrained cases have no average; negating turns "slowest first" into an ascending key,
      // and the sentinel keeps them below every trained one.
      key = (c) => {
        const entry = this.storage.entry(category, buffer, pairOf(c));
        return entry.count === 0 ? 1 : -entry.avgTrimmed;
      };
    } else if (this.config.casePriority === 'lessTrained') {
      key = (c) => this.storage.entry(category, buffer, pairOf(c)).count;
    }

    if (!key) return shuffled(cases, this.rng).slice(0, count);
    return this.rankedDraw(cases, key, count, casePriorityRandomShare(this.config.casePriority));
  }

  /**
   * `count` cases: the head of the ranking by ascending `key`, with `randomShare` of the draw
   * reserved for cases picked at random from everything the ranking did NOT take.
   *
   * The random remainder is the point: a pure top-N draw serves the same cases every session
   * until their averages move, and the rest of the set is never seen. Ties break randomly (a
   * pre-shuffle plus an offset tiebreak), so an all-equal tier is a uniform random draw rather
   * than generation order.
   */
  private rankedDraw<C>(cases: C[], key: (c: C) => number, count: number, randomShare: number): C[] {
    const randomCount = Math.min(count, Math.floor(count * randomShare));
    const rankedCount = count - randomCount;
    const sorted = shuffled(cases, this.rng)
      .map((element, offset) => ({ offset, element, key: key(element) }))
      .sort((a, b) => (a.key === b.key ? a.offset - b.offset : a.key - b.key))
      .map((e) => e.element);
    // The random share comes strictly from what the ranking left over, so the two parts cannot
    // overlap and the session always holds exactly `count` distinct cases.
    const drawn = sorted.slice(0, rankedCount)
      .concat(shuffled(sorted.slice(rankedCount), this.rng).slice(0, randomCount));
    return shuffled(drawn, this.rng);
  }

  // MARK: - Pair progression

  private advanceToNextPair(): void {
    if (this.currentPairIndex >= this.pairs.length) {
      this.handleSessionEnd();
      return;
    }

    const pair = this.pairs[this.currentPairIndex]!;
    this.currentMemo = this.memoWord(pair);
    this.shortcuts.reset();
    this.nextMemo = this.currentPairIndex + 1 < this.pairs.length
      ? this.memoWord(this.pairs[this.currentPairIndex + 1]!)
      : '';

    this.cube.resetCubeState();
    this.startTime = this.now();
    this.firstMoveTime = null;
    this.moveTimes = [];
    this.pairMoves = [];
    this.moveCountAtStart = this.cube.moveCount;
    this.phase = 'showingPair';
    this.cancelReveal();
    this.scheduleRevealIfLearning(LEARNING_REVEAL_DELAY);

    // Listen immediately — no delay, so the very first move is never missed.
    this.subscribeToMoves();
    this.notify();
  }

  // MARK: - Learning mode

  /**
   * (Re)arms the "show me the alg" reveal: after `delay` seconds with no move, the case's main
   * alg appears. Armed with `LEARNING_REVEAL_DELAY` when the pair is shown and re-armed with
   * `LEARNING_STALL_DELAY` on every move, so it is an inactivity timer — the alg shows whenever
   * the user stops turning, before OR after their first move. (It used to be cancelled for good
   * by the first move, so a user who turned a few moves and then got stuck never saw it.) Once
   * shown, the alg stays for the rest of the pair.
   */
  private scheduleRevealIfLearning(delay: number): void {
    if (this.revealTimer !== null) clearTimeout(this.revealTimer);
    this.revealTimer = null;
    if (!this.config.learningMode || !this.algLearner) return;
    if (this.revealedAlg !== null || !this.isActive || this.isPaused) return;
    if (this.currentPairIndex >= this.expectedStates.length) return;
    const alg = this.algLearner.mainAlg(stateKey(this.expectedStates[this.currentPairIndex]!));
    if (!alg) return;
    const index = this.currentPairIndex;
    this.revealTimer = setTimeout(() => {
      this.revealTimer = null;
      if (!this.isActive || this.currentPairIndex !== index) return;
      this.revealedAlg = alg;
      this.notify();
    }, delay * 1000);
  }

  private cancelReveal(): void {
    if (this.revealTimer !== null) clearTimeout(this.revealTimer);
    this.revealTimer = null;
    this.revealedAlg = null;
  }

  private subscribeToMoves(): void {
    this.unsubscribe();
    this.unsubscribeMoves = this.cube.subscribeMoves((e) => this.handleMove(e));
  }

  private handleMove(event: { moveString: string; timestamp: number }): void {
    if (!this.isActive) return;
    this.shortcuts.register(event.moveString, event.timestamp);

    if (this.isPaused) {
      // Nothing else reads the stream while paused, which is exactly why the resume gesture
      // may be a bare `U U'` — during a session that pattern is an ordinary mistake correction
      // and would fire constantly.
      if (this.shortcuts.consume(MoveShortcut.uInverse)
          || this.shortcuts.consume(MoveShortcut.uPrimeInverse)) {
        this.resumeSession();
      }
      return;
    }
    // Every move — the shortcut gestures' included — restarts the reveal's inactivity clock
    // (`pauseSession` cancels it again for D4).
    this.scheduleRevealIfLearning(LEARNING_STALL_DELAY);
    if (this.shortcuts.consumeQuadEitherDirection('U')) { this.resetCurrentCase(); return; }
    if (this.shortcuts.consumeQuadEitherDirection('D')) { this.pauseSession(); return; }

    if (this.firstMoveTime === null) {
      this.firstMoveTime = event.timestamp;
      this.phase = 'executing';
    }
    if (this.startTime !== null) this.moveTimes.push(event.timestamp - this.startTime);
    this.pairMoves.push(event.moveString);

    this.checkExpectedState();
    this.notify();
  }

  private checkExpectedState(): void {
    if (this.currentPairIndex >= this.expectedStates.length) return;
    const expected = this.expectedStates[this.currentPairIndex]!;
    if (!this.cube.cubeState.equals(expected)) {
      this.checkForCancelledStates();
      return;
    }
    this.completePair();
  }

  private checkForCancelledStates(): void {
    // Chaining consecutive algs without resetting only makes sense for the free-buffer 3-cycle
    // types. The fixed-buffer case-table types each train one self-contained alg, so a
    // "cancelled" composition would just be a false skip.
    if (this.config.pieceType !== 'corner' && this.config.pieceType !== 'edge') return;
    if (this.currentPairIndex >= this.expectedStates.length) return;

    let accumulated = this.expectedStates[this.currentPairIndex]!;
    for (let k = this.currentPairIndex + 1; k < this.expectedStates.length; k++) {
      accumulated = accumulated.applying(this.expectedStates[k]!);
      // If the composition is solved (AC then CA), the user could "skip" both cases by doing
      // nothing at all — a solved cube must never count as completing them.
      if (accumulated.isSolved) continue;
      if (this.cube.cubeState.equals(accumulated)) {
        this.currentPairIndex = k + 1;
        this.advanceToNextPair();
        return;
      }
    }
  }

  private completePair(): void {
    const now = this.now();
    const start = this.startTime ?? now;
    const firstMove = this.firstMoveTime ?? now;
    const totalTime = now - start;
    const reactionTime = firstMove - start;
    const execTime = now - firstMove;
    const moves = this.cube.moveCount - this.moveCountAtStart;
    const tps = moves > 0 && execTime > 0 ? moves / execTime : 0;

    const pair = this.pairs[this.currentPairIndex]!;
    this.recordExecution(pair);

    // Learning mode is practice with the alg on hand — recording it would pollute the case's
    // history with times the user was shown through.
    if (!this.config.learningMode) {
      this.storage.record(categoryFor(this.config.pieceType), storageBufferFor(this.config), pair, {
        reaction: reactionTime,
        execTime,
        totalTime,
        tps,
        fluency: fluency(this.moveTimes),
      });
    }

    const tracksSlowPairs = this.config.mode === 'marathon' || usesCaseTable(this.config.pieceType);
    if (tracksSlowPairs && (totalTime > this.config.threshold || tps < 10)) {
      this.slowPairIndices.push(this.currentPairIndex);
    }

    this.lastTotalTime = totalTime;
    this.lastReactionTime = reactionTime;
    this.completionFlash = {
      id: (this.completionFlash?.id ?? 0) + 1,
      underThreshold: totalTime <= this.config.threshold,
    };
    this.phase = 'completed';

    this.sessionLog.push({
      id: `${this.sessionLog.length}-${pair}`,
      pair,
      memo: this.currentMemo,
      totalTime,
      reactionTime,
      tps,
      timestamp: now,
    });

    this.currentPairIndex++;
    this.unsubscribe();
    this.advanceToNextPair();
  }

  // MARK: - Reset / pause

  /**
   * Re-anchors the cube for the case in progress.
   *
   * The clock keeps running: the attempt really did take this long, and pretending otherwise
   * would quietly reward mistakes. What is dropped is the recorded move stream, which described
   * a cube state that no longer exists.
   */
  resetCurrentCase(): void {
    if (!this.isActive || this.isPaused) return;
    this.cube.resetCubeState();
    this.moveTimes = [];
    this.pairMoves = [];
    this.shortcuts.reset();
    this.notify();
  }

  /**
   * Pauses: the case is hidden and its attempt thrown away, so the user can look away without a
   * running clock deciding this is a case they are slow at. Resuming restarts the same case.
   */
  pauseSession(): void {
    if (!this.isActive || this.isPaused) return;
    this.isPaused = true;
    this.cancelReveal();
    this.startTime = null;
    this.firstMoveTime = null;
    this.moveTimes = [];
    this.pairMoves = [];
    this.shortcuts.reset();
    this.phase = 'showingPair';
    this.notify();
  }

  /**
   * Restarts the paused case from scratch.
   *
   * Deferred by one turn of the event loop because the resume gesture arrives INSIDE the move
   * listener that `advanceToNextPair` is about to tear down and rebuild — and `isPaused`
   * clearing with it means the paused screen stays up until the case is genuinely re-armed,
   * instead of flashing the old one for a frame.
   */
  resumeSession(): void {
    if (!this.isActive || !this.isPaused) return;
    this.shortcuts.reset();
    queueMicrotask(() => {
      if (!this.isActive || !this.isPaused) return;
      this.isPaused = false;
      this.advanceToNextPair();
    });
  }

  // MARK: - Alg auto-learn

  /**
   * Files the just-finished pair's moves as the case's execution.
   *
   * Only a stream that replays from solved back to the case's own expected state is kept: the
   * pair completes when the CUBE reaches that state, but the recorded stream can still disagree
   * — a mid-pair reset re-anchors the cube without clearing what was recorded, and a dropped
   * BLE notification loses a move outright. A main alg learned from such a stream would be
   * worse than none.
   */
  private recordExecution(pair: string): void {
    if (this.currentPairIndex >= this.expectedStates.length || !this.pairMoves.length) return;
    const expected = this.expectedStates[this.currentPairIndex]!;
    const replay = new CubeState();
    for (const move of this.pairMoves) replay.applyMoveString(move);
    if (!replay.equals(expected)) return;
    this.executions.set(stateKey(expected), {
      pair, state: expected, moves: this.pairMoves.slice(),
    });
  }

  /**
   * Hands this session's executions to the alg learner. Runs at most once per session: an early
   * "End" and the finished screen's dismiss both call `stopSession`, and re-asking questions the
   * user just answered would undo them.
   */
  private learnAlgsFromSession(): void {
    const batch = [...this.executions.values()];
    if (!batch.length || this.didLearnAlgs) return;
    this.didLearnAlgs = true;
    this.algLearner?.learn(batch, this.config);
  }

  private handleSessionEnd(): void {
    const tracksSlowPairs = this.config.mode === 'marathon' || usesCaseTable(this.config.pieceType);
    if (tracksSlowPairs && this.slowPairIndices.length && this.repeatPassCount < this.config.maxRepeats) {
      this.repeatPassCount++;
      const repeatPairs = this.slowPairIndices.map((i) => this.pairs[i]!);
      const repeatStates = this.slowPairIndices.map((i) => this.expectedStates[i]!);
      this.pairs = repeatPairs;
      this.expectedStates = repeatStates;
      this.slowPairIndices = [];
      this.currentPairIndex = 0;
      this.advanceToNextPair();
      return;
    }
    // Deduped: a marathon's random pair list can hold the same pair twice.
    const seen = new Set<string>();
    this.unfinishedPairs = this.slowPairIndices
      .map((i) => this.pairs[i]!)
      .filter((p) => (seen.has(p) ? false : (seen.add(p), true)));
    this.cancelReveal();
    this.unsubscribe();
    this.phase = 'finished';
    this.isActive = false;
    this.learnAlgsFromSession();
    this.notify();
  }

  // MARK: - Labels

  /** Canonical pair -> what the user reads, plus the pair the memo word is keyed by. */
  caseLabel(pair: string): CaseLabel {
    const parts = labelLetters(pair, this.config.pieceType);
    const tables = this.settings.letterTables;
    const shown = displayRemap(parts.pair, this.config.pieceType, this.config.parityOrder, tables);
    if (parts.extra === undefined) return { text: shown, memoPair: shown };
    const extra = displayRemap(parts.extra, this.config.pieceType, this.config.parityOrder, tables);
    return { text: `${shown} ${extra}`, memoPair: shown };
  }

  displayLabel(pair: string): string { return this.caseLabel(pair).text; }

  memoWord(pair: string): string {
    return lookupMemoWord(this.caseLabel(pair).memoPair, this.settings.memoWords);
  }

  get currentPairDisplay(): string {
    const pair = this.pairs[this.currentPairIndex];
    return pair === undefined ? '' : this.displayLabel(pair);
  }

  get progress(): number {
    return this.pairs.length ? this.currentPairIndex / this.pairs.length : 0;
  }
}
