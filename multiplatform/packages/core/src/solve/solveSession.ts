/**
 * Port of `BLDTrainer/Models/SolveSessionViewModel.swift` — the full-cube BLD timer.
 *
 * ## The ordering invariants (every one of these was a real, shipped bug)
 *
 * 1. The move listener is subscribed ONCE, at construction, and never torn down. Re-subscribing
 *    it on tab appear put it BEHIND the DNF watcher, so the final fixing move advanced the phase
 *    to idle first and was then registered against the fresh scramble as a bogus "Fix:".
 * 2. The DNF watcher checks solved on its OWN shadow state, advanced one event at a time — never
 *    on the live cube state. The live state is mutated at packet-decode time while events arrive
 *    a tick later, so during a multi-move burst the live state looks solved one event early.
 * 3. `nextScramble` must NOT assign `physicalState = solved`. The ledger is event-derived and
 *    the live state can be ahead of the not-yet-delivered events, so the early assignment plus
 *    the still-queued event double-counted that move — leaving the ledger permanently one move
 *    off solved. Only genuine user assertions may re-anchor it by fiat.
 * 4. Backstop for the whole family: `recomputeScrambleProgress` drops the registered moves
 *    wholesale whenever the ledger reads solved. A solved cube can never owe a "Fix:".
 *
 * Framework-agnostic, like the training session: the cube and the scramble generator both
 * arrive as interfaces.
 */

import { CubeState } from '../cube/CubeState';
import type { SolveEntry, SolveType } from '../storage/solveTimesStorage';
import { SolveMoveCodec, solveTimesStorage, type SolveTimesStorage } from '../storage/solveTimesStorage';
import { MoveShortcut, MoveShortcutDetector } from './moveShortcut';
import {
  evaluateScrambleProgress, reducedMoves, type ScrambleTokenState,
} from './scrambleProgress';
import { computeCheapMetrics, type DerivedSolveMetrics } from './derivedStats';
import { hintText } from '../reconstruction/solveMistakeDetector';
import { localize } from '../reconstruction/solveMistakeLocalizer';
import {
  clampTierThresholds, computeStatSamples, recentStatSeries, statCell, statWindows,
  updatedTierThresholds, type RecentStatSeries, type SolveStatField, type SolveStatKind,
  type StatCell, type StatSample, type TierThresholds,
} from './solveStats';

export type SolvePhase = 'idle' | 'holding' | 'armed' | 'memoizing' | 'solving' | 'result';

/** The cube surface a solve session needs. */
export interface SolveCubeSource {
  readonly cubeState: CubeState;
  resetCubeState(): void;
  restoreCubeState(state: CubeState): void;
  subscribeMoves(listener: (event: { moveString: string; timestamp: number }) => void): () => void;
  /**
   * Raised when the USER declares the physical cube solved — stronger than a `resetCubeState`
   * re-anchor, which happens routinely with the cube unsolved (training resets per pair) and
   * must not reach this. Note `completeSolvedCubeRecovery` responds by calling
   * `resetCubeState`, so a source that conflated the two would re-enter without bound.
   */
  subscribeSolvedAssertions(listener: () => void): () => void;
}

export interface GeneratedScramble {
  target: CubeState;
  moves: string[];
}

/** Produces scrambles off the UI thread (a Worker in the browser). */
export interface ScrambleProvider {
  generate(type: SolveType): Promise<GeneratedScramble>;
}

/** Small synchronous store for the persisted scramble pool. */
export interface PoolStore {
  get(key: string): string | null;
  set(key: string, value: string): void;
}

const POOL_KEY = 'solveScramblePool';
// Tier-color percentile thresholds, restored from the last drag of the density chart's
// dividers. Same store as the pool — both are tiny scalars that must be readable
// synchronously at construction, which is what UserDefaults gives the Swift original.
const TIER_MIDDLE_KEY = 'solveTierMiddlePercentile';
const TIER_TOP_KEY = 'solveTierTopPercentile';
const POOL_TARGET_SIZE = 2;

export class SolveSession {
  phase: SolvePhase = 'idle';
  solveType: SolveType = 'normal';
  scrambleDisplay: string[] = [];
  tokenStates: ScrambleTokenState[] = [];
  correctionText: string | null = null;
  elapsed = 0;

  lastMemoTime = 0;
  lastSolveTime = 0;
  lastTotalTime = 0;
  lastWasSuccess = true;
  lastWasOffByOneFace = false;
  /** The live memo split, shown while the timer runs. */
  liveMemoTime: number | null = null;

  isGeneratingScramble = false;
  needsSolvedCube = false;
  /**
   * What went wrong on the DNF now showing on the result screen — "Possible mistake: extra F'
   * at move 43 of 118." — or null when nothing could be pinned down.
   *
   * Result-screen only: `nextScramble` clears it, because the moment the user resolves the cube
   * the hint is about a solve that is no longer on screen. The reconstruction re-derives its own
   * (and its yellow highlights) from the stored entry, so nothing here has to outlive the screen.
   */
  dnfMistakeHint: string | null = null;
  /** Raised by the `U'4` gesture; the view answers with its delete confirmation. */
  deleteLastSolveRequest = false;

  revision = 0;
  private listeners = new Set<() => void>();

  private targetState = new CubeState();
  private lastScrambleText = '';

  private startTime: number | null = null;
  private firstMoveTime: number | null = null;
  private solveMoves: string[] = [];
  private solveTimes: number[] = [];

  /** Fully reduced, so self-corrected mistakes leave no residue to desync the matcher. */
  private registeredQuarterMoves: string[] = [];

  /**
   * The app's own ledger of the physical cube, advanced on EVERY move in every phase and on
   * every tab, anchored at the last known-solved moment. Deliberately immune to the
   * `resetCubeState()` calls other tabs make.
   */
  private physicalState = new CubeState();
  private cubeMovedWhileAway = false;
  private isSolveTabVisible = false;

  private scramblePool = new Map<SolveType, GeneratedScramble[]>();
  private scrambleRequestID = 0;
  private refillQueue: SolveType[] = [];
  private refillInFlight: SolveType | null = null;

  private shortcuts = new MoveShortcutDetector();
  private unsubscribeMoves: (() => void) | null = null;
  private unsubscribeAssertions: (() => void) | null = null;
  private dnfWatch: (() => void) | null = null;
  private ticker: ReturnType<typeof setInterval> | null = null;

  private lastRecordedEntryID: string | null = null;
  derivedMetrics = new Map<string, DerivedSolveMetrics>();

  private statSamplesCache = new Map<SolveStatField, StatSample[]>();
  /**
   * Every rolling window of one (kind, field), memoized.
   *
   * This is the expensive half of a stat cell (mo100 over a long history is O(N x 100)) and it
   * is threshold-independent, so a divider drag — which recolors all 30 cells per frame — must
   * never recompute it. Invalidated exactly where `statSamplesCache` is.
   */
  private statWindowsCache = new Map<string, number[]>();

  /**
   * User-adjustable percentile thresholds behind the tier colors, shared by every stat.
   * Live (each change bumps the revision) so the table recolors while a divider is dragged;
   * written to the store only when the drag ends.
   */
  tierThresholds: TierThresholds = { middle: 0.5, top: 0.8 };

  constructor(
    private cube: SolveCubeSource,
    private scrambles: ScrambleProvider,
    private storage: SolveTimesStorage = solveTimesStorage(),
    private poolStore: PoolStore | null = null,
    private now: () => number = () => Date.now() / 1000,
  ) {
    // The scramble below assumes the cube starts solved — the tracked baseline must agree, or
    // residual moves from before this session existed would corrupt every comparison against
    // the target.
    this.cube.resetCubeState();
    this.subscribeScrambleProgressTracking();
    this.unsubscribeAssertions = this.cube.subscribeSolvedAssertions(() => {
      if (this.phase === 'idle') this.completeSolvedCubeRecovery();
      // The DNF watcher listens for MOVES, so it can only ever see a cube solved in front of
      // it. After a disconnect mid-recovery the moves that resolved the cube reached nobody,
      // and the result screen sat forever. The assertion says exactly what it was waiting for.
      else if (this.phase === 'result') this.completeResultRecoveryOnAssertion();
      // Mid-attempt a reset cannot mean "solved".
    });
    // Invalidate the stat caches BEFORE the mutation lands, matching Swift's objectWillChange:
    // an async hop would land after the post-mutation render, leaving stale cells on screen.
    this.storage.subscribe(() => this.invalidateStatCaches());

    this.tierThresholds = this.loadTierThresholds();
    this.scramblePool = this.loadPersistedPool();
    void this.requestScramble(this.solveType);
    for (const t of ['normal', 'cornersOnly', 'edgesOnly'] as SolveType[]) this.refillPool(t);
  }

  dispose(): void {
    this.unsubscribeMoves?.();
    this.unsubscribeAssertions?.();
    this.dnfWatch?.();
    if (this.ticker !== null) clearInterval(this.ticker);
  }

  subscribe = (l: () => void): (() => void) => {
    this.listeners.add(l);
    return () => void this.listeners.delete(l);
  };

  getRevision = (): number => this.revision;

  private notify(): void {
    this.revision++;
    for (const l of this.listeners) l();
  }

  // MARK: - Move tracking

  /**
   * Subscribed exactly once and never torn down — see invariant 1 in the file comment.
   */
  private subscribeScrambleProgressTracking(): void {
    this.unsubscribeMoves = this.cube.subscribeMoves((event) => {
      // The ledger tracks every move unconditionally: it must stay true to the real cube
      // across phases and tab switches.
      this.physicalState.applyMoveString(event.moveString);

      // A cube turn while held or armed invalidates the hold — the scramble is no longer on the
      // cube. This also self-heals a hold gesture that died without an end event, which would
      // otherwise leave the phase in `armed` while the user solves the cube.
      if (this.phase === 'holding' || this.phase === 'armed') this.phase = 'idle';

      // Timed moves are recorded in THIS listener rather than a second subscription: both would
      // be on the same event source, and a second subscription is exactly the re-ordering hazard
      // invariant 1 is about. The ledger above has already advanced, which is the only thing
      // that has to happen first.
      if (this.phase === 'memoizing' || this.phase === 'solving') {
        this.handleSolveMove(event);
        this.notify();
        return;
      }
      if (this.phase !== 'idle') { this.notify(); return; }

      // Deliberately does NOT consume the event: both gestures are four quarter turns of one
      // face, so letting them register as usual is what makes them cancel out. Swallowing the
      // last turn would strand the first three as a bogus "Fix: U'".
      if (this.isSolveTabVisible) this.handleShortcutGesture(event);

      if (this.needsSolvedCube) {
        if (this.physicalState.isSolved) this.completeSolvedCubeRecovery();
        this.notify();
        return;
      }
      if (!this.isSolveTabVisible) {
        this.cubeMovedWhileAway = true;
        return;
      }
      if (this.physicalState.isSolved) {
        // Back at the scramble's starting point: whatever detour got here nets to nothing.
        // Sequences like 6x(R U R' U') never reduce syntactically — without this they linger
        // as a bogus "Fix:" on a literally solved cube.
        if (this.registeredQuarterMoves.length) {
          this.registeredQuarterMoves = [];
          this.recomputeScrambleProgress();
        }
        this.notify();
        return;
      }
      this.registerScrambleMove(event.moveString);
      this.notify();
    });
  }

  private handleShortcutGesture(event: { moveString: string; timestamp: number }): void {
    this.shortcuts.register(event.moveString, event.timestamp);
    if (!this.hasLastSolve) return;
    if (this.shortcuts.consume(MoveShortcut.uQuad)) {
      this.setLastSolveDNF(!this.lastSolveIsDNF);
    } else if (this.shortcuts.consume(MoveShortcut.uPrimeQuad)) {
      this.deleteLastSolveRequest = true;
    }
  }

  private registerScrambleMove(move: string): void {
    // Keep the WHOLE array minimal, not just adjacent-inverse-cancelled — this is what stops
    // mistake/correction detours from accumulating as residue that nets to the right state but
    // desyncs the matcher.
    this.registeredQuarterMoves = reducedMoves([...this.registeredQuarterMoves, move]);
    this.recomputeScrambleProgress();
  }

  private recomputeScrambleProgress(): void {
    // Invariant 4: a solved cube can never owe a correction. Every path that can put a "Fix:"
    // on screen funnels through here.
    if (this.physicalState.isSolved && this.registeredQuarterMoves.length) {
      this.registeredQuarterMoves = [];
    }
    const progress = evaluateScrambleProgress(this.scrambleDisplay, this.registeredQuarterMoves);
    this.tokenStates = progress.tokenStates;
    this.correctionText = progress.correctionMoves.length
      ? progress.correctionMoves.join(' ')
      : null;
  }

  /** The ledger reads solved again after a warning — re-anchor and present the scramble afresh. */
  private completeSolvedCubeRecovery(): void {
    this.needsSolvedCube = false;
    this.cubeMovedWhileAway = false;
    this.physicalState = new CubeState();
    this.cube.resetCubeState();
    this.registeredQuarterMoves = [];
    this.recomputeScrambleProgress();
    this.notify();
  }

  private completeResultRecoveryOnAssertion(): void {
    this.dnfWatch?.();
    this.dnfWatch = null;
    this.physicalState = new CubeState();
    void this.nextScramble();
  }

  /** Escape hatch for a desynced ledger: the user asserts the physical cube is solved. */
  markCubeAsSolved(): void {
    if (!this.needsSolvedCube) return;
    this.completeSolvedCubeRecovery();
  }

  // MARK: - Tab visibility

  handleTabDidAppear(): void {
    this.isSolveTabVisible = true;
    if (this.phase !== 'idle') return;
    // Other tabs may have re-anchored the live state (training resets per pair, even with zero
    // moves) — restore it from the ledger so "solved" keeps meaning what it should.
    this.cube.restoreCubeState(this.physicalState);
    if (!this.cubeMovedWhileAway || this.needsSolvedCube) { this.notify(); return; }
    this.cubeMovedWhileAway = false;
    if (this.isGeneratingScramble) {
      if (!this.physicalState.isSolved) this.needsSolvedCube = true;
      this.notify();
      return;
    }
    if (this.physicalState.equals(this.targetState)) {
      // Off-tab moves left the cube correctly scrambled — accept the scramble as executed (the
      // token display cannot replay the real path, so show it done).
      this.registeredQuarterMoves = reducedMoves(this.scrambleDisplay);
    } else if (this.physicalState.isSolved) {
      this.registeredQuarterMoves = [];
    } else {
      this.needsSolvedCube = true;
      this.registeredQuarterMoves = [];
    }
    this.recomputeScrambleProgress();
    this.notify();
  }

  handleTabDidDisappear(): void {
    this.isSolveTabVisible = false;
  }

  // MARK: - Scrambles

  setSolveType(type: SolveType): void {
    this.solveType = type;
    this.invalidateStatCaches();
    if (this.physicalState.isSolved) {
      this.needsSolvedCube = false;
      this.cube.resetCubeState();
    } else {
      // Switching type with the cube still scrambled must not silently redefine "solved" to be
      // the current mess.
      this.needsSolvedCube = true;
    }
    void this.requestScramble(type);
  }

  private loadScramble(pair: GeneratedScramble): void {
    this.isGeneratingScramble = false;
    this.shortcuts.reset();
    this.targetState = pair.target;
    this.scrambleDisplay = pair.moves;
    this.lastScrambleText = pair.moves.join(' ');
    this.phase = 'idle';
    this.registeredQuarterMoves = [];
    this.recomputeScrambleProgress();
    this.notify();
  }

  /**
   * Pops instantly from the prefetch pool; if the pool is dry (first launch, or out-solving the
   * refill) shows a generating placeholder and delivers async, guarded against stale completions.
   */
  private async requestScramble(type: SolveType): Promise<void> {
    this.scrambleRequestID++;
    const pool = this.scramblePool.get(type);
    if (pool && pool.length) {
      const next = pool.shift()!;
      this.persistPool();
      this.refillPool(type);
      this.loadScramble(next);
      return;
    }

    this.isGeneratingScramble = true;
    this.scrambleDisplay = [];
    this.phase = 'idle';
    this.registeredQuarterMoves = [];
    this.recomputeScrambleProgress();
    this.notify();
    this.refillPool(type);

    const requestID = this.scrambleRequestID;
    const generated = await this.scrambles.generate(type);
    if (this.scrambleRequestID !== requestID) return;
    this.loadScramble(generated);
  }

  /**
   * Tops the pool back up, one scramble at a time. All types share ONE serial chain
   * deliberately: parallel refills all block on the solver's table build and starve every other
   * background task behind them.
   */
  private refillPool(type: SolveType): void {
    const pending = this.refillQueue.filter((t) => t === type).length
      + (this.refillInFlight === type ? 1 : 0);
    if ((this.scramblePool.get(type)?.length ?? 0) + pending >= POOL_TARGET_SIZE) return;
    this.refillQueue.push(type);
    void this.processRefillQueue();
  }

  private async processRefillQueue(): Promise<void> {
    if (this.refillInFlight !== null || !this.refillQueue.length) return;
    const type = this.refillQueue.shift()!;
    this.refillInFlight = type;
    try {
      const generated = await this.scrambles.generate(type);
      const list = this.scramblePool.get(type) ?? [];
      list.push(generated);
      this.scramblePool.set(type, list);
      this.persistPool();
    } finally {
      this.refillInFlight = null;
    }
    this.refillPool(type);
    void this.processRefillQueue();
  }

  /**
   * Only the move lists are stored; each target is rebuilt by replaying its moves, which keeps
   * `CubeState` out of the persisted format.
   */
  private persistPool(): void {
    if (!this.poolStore) return;
    const plain: Record<string, string[][]> = {};
    for (const [type, list] of this.scramblePool) plain[type] = list.map((p) => p.moves);
    try {
      this.poolStore.set(POOL_KEY, JSON.stringify(plain));
    } catch { /* a full quota must never take the timer down */ }
  }

  private loadPersistedPool(): Map<SolveType, GeneratedScramble[]> {
    const out = new Map<SolveType, GeneratedScramble[]>();
    const raw = this.poolStore?.get(POOL_KEY);
    if (!raw) return out;
    try {
      const plain = JSON.parse(raw) as Record<string, string[][]>;
      for (const [type, moveLists] of Object.entries(plain)) {
        out.set(type as SolveType, moveLists.map((moves) => {
          const state = new CubeState();
          for (const m of moves) state.applyMoveString(m);
          return { target: state, moves };
        }));
      }
    } catch { /* a corrupt pool just means a cold start */ }
    return out;
  }

  /** A fresh scramble from solved — after a success, and after a DNF once the cube is resolved. */
  async nextScramble(): Promise<void> {
    // Invariant 3: deliberately does NOT assign `physicalState = solved`.
    this.needsSolvedCube = false;
    this.dnfMistakeHint = null;
    this.cubeMovedWhileAway = false;
    this.cube.resetCubeState();
    await this.requestScramble(this.solveType);
  }

  // MARK: - Timer

  /**
   * True once the tracked state matches the target, so the timer can never be armed on an
   * unscrambled cube. Gated off while a scramble is generating — the target is stale then, and
   * often trivially solved.
   */
  get isScrambledCorrectly(): boolean {
    return !this.isGeneratingScramble && !this.needsSolvedCube
      && this.cube.cubeState.equals(this.targetState);
  }

  beginHold(): void {
    if (this.phase !== 'idle' || !this.isScrambledCorrectly) return;
    this.elapsed = 0;
    this.phase = 'holding';
    this.notify();
  }

  armTimer(): void {
    if (this.phase !== 'holding') return;
    this.phase = 'armed';
    this.notify();
  }

  /** Aborts a touch that did not start the timer — a release while still held, or a drag. */
  disarmIfNeeded(): void {
    if (this.phase !== 'holding' && this.phase !== 'armed') return;
    this.phase = 'idle';
    this.notify();
  }

  releaseTimer(): void {
    if (this.phase !== 'armed') return;
    // Never start unless the cube still sits on the scramble: if moves happened since arming,
    // the attempt is void — disarm rather than record a bogus near-zero solve.
    if (!this.isScrambledCorrectly) { this.phase = 'idle'; this.notify(); return; }
    // Do NOT reset the tracked state here. It must stay anchored to the solved-at-scramble-time
    // baseline, so "solved" at the end means the literal physical cube is solved.
    this.startTime = this.now();
    this.firstMoveTime = null;
    this.liveMemoTime = null;
    this.solveMoves = [];
    this.solveTimes = [];
    this.phase = 'memoizing';
    this.elapsed = 0;
    this.startTicking();
    this.notify();
  }

  private startTicking(): void {
    if (this.ticker !== null) clearInterval(this.ticker);
    this.ticker = setInterval(() => {
      if (this.phase !== 'memoizing' && this.phase !== 'solving') return;
      this.elapsed = this.now() - (this.startTime ?? this.now());
      this.notify();
    }, 50);
  }

  /** Called by the move listener while the timer runs (see `handleSolveMove`). */
  private handleSolveMove(event: { moveString: string; timestamp: number }): void {
    if (this.firstMoveTime === null) {
      this.firstMoveTime = event.timestamp;
      this.liveMemoTime = event.timestamp - (this.startTime ?? event.timestamp);
      this.phase = 'solving';
    }
    this.solveMoves.push(event.moveString);
    this.solveTimes.push(event.timestamp - (this.startTime ?? event.timestamp));
  }

  stopTimer(): void {
    if (this.phase !== 'solving' && this.phase !== 'memoizing') return;
    if (this.ticker !== null) { clearInterval(this.ticker); this.ticker = null; }

    const now = this.now();
    const start = this.startTime ?? now;
    const firstMove = this.firstMoveTime ?? now;
    const total = now - start;
    const memo = firstMove - start;
    const exec = now - firstMove;
    const finalState = this.cube.cubeState;
    const success = finalState.isSolved;
    const offByOneFace = !success && finalState.isOffByOneFaceTurn;

    this.lastMemoTime = memo;
    this.lastSolveTime = exec;
    // WCA +2: the penalty is added to the recorded total for an off-by-one-face finish.
    this.lastTotalTime = offByOneFace ? total + 2 : total;
    // An off-by-one-face finish still counts as solved for this trainer — it is a +2, not a
    // DNF. Only a state no single face turn can fix is a DNF.
    this.lastWasSuccess = success || offByOneFace;
    this.lastWasOffByOneFace = offByOneFace;

    const ms = (x: number) => Math.round(x * 1000) / 1000;
    const entry = this.storage.record(this.solveType, {
      scramble: this.lastScrambleText,
      memoTime: ms(memo),
      solveTime: ms(exec),
      totalTime: ms(this.lastTotalTime),
      dnf: !(success || offByOneFace),
      plusTwo: offByOneFace,
      date: Date.now(),
      movesCompact: SolveMoveCodec.encodeMoves(this.solveMoves) ?? undefined,
      moveDeltasMs: SolveMoveCodec.encodeDeltasMs(this.solveTimes),
    });
    this.lastRecordedEntryID = entry.id;

    // Computed for DNFs too (a DNF still has a full move stream) so the "last" row can bracket
    // the move-derived values; DNFs stay excluded from the series and averages.
    const metrics = computeCheapMetrics(entry);
    if (metrics) this.derivedMetrics.set(entry.id, metrics);
    this.invalidateStatCaches();

    if (success) {
      // No result screen on success — the splits show inline above the next scramble, which
      // comes off the prefetch pool instantly.
      void this.nextScramble();
    } else {
      // +2 or DNF: wait until the cube is physically solved before continuing.
      this.phase = 'result';
      this.watchForCubeSolvedAfterDNF();
      this.notify();
      // A genuine DNF (not a +2) gets the "what did I do wrong" pass. `finalState` is the live
      // tracked state and keeps moving as the user resolves the cube, so the residual is
      // snapshotted here rather than read later.
      if (!this.lastWasSuccess) this.analyzeDNFMistake(finalState.clone(), this.solveMoves.slice());
    }
  }

  /**
   * The DNF hint: WHAT was inserted (`hintText`, from the residual alone) and, when it can be
   * pinned to a position, WHERE (`localize`, a conjugation walk over the move stream). The
   * localizer's summary wins when it succeeds — it names the move as well as the slip, where
   * the detector's signature fallback cannot even say which face was turned.
   *
   * Deferred by a macrotask so the result screen paints first: `localize` is O(n) and sub-ms on
   * a real solve, but it runs on the same thread as the paint, and the screen the user is
   * waiting for should never be held up by the annotation on it.
   */
  private analyzeDNFMistake(residual: CubeState, moves: string[]): void {
    setTimeout(() => {
      // The user may have resolved the cube (or deleted the solve) in the meantime; the hint
      // belongs to a screen that is no longer up.
      if (this.phase !== 'result') return;
      const localization = localize(moves, residual);
      const hint = localization
        ? `Possible mistake: ${localization.summary}.`
          + (localization.highlightIndices.size === 0
            ? '' : '\nShown in yellow on the reconstruction.')
        : hintText(residual);
      if (!hint || this.phase !== 'result') return;
      this.dnfMistakeHint = hint;
      this.notify();
    }, 0);
  }

  /**
   * Invariant 2: watches MOVES (so delivery order keeps this after the progress tracker) and
   * checks solved on a local shadow state advanced per event — never on the live cube state.
   */
  private watchForCubeSolvedAfterDNF(): void {
    this.dnfWatch?.();
    const shadow = this.cube.cubeState.clone();
    this.dnfWatch = this.cube.subscribeMoves((event) => {
      if (this.phase !== 'result') return;
      shadow.applyMoveString(event.moveString);
      if (shadow.isSolved) {
        this.dnfWatch?.();
        this.dnfWatch = null;
        void this.nextScramble();
      }
    });
  }

  // MARK: - Editing the most recent solve

  private get lastEntry(): SolveEntry | undefined {
    const list = this.storage.entries(this.solveType);
    return list[list.length - 1];
  }

  get hasLastSolve(): boolean { return this.phase === 'idle' && this.lastEntry !== undefined; }
  get lastSolveIsDNF(): boolean { return this.lastEntry?.dnf === true; }

  /** "total/memo", or "DNF(total/memo)" — the same split convention as the reconstruction. */
  get lastSolveLabel(): string | null {
    const e = this.lastEntry;
    if (!e) return null;
    const split = `${e.totalTime.toFixed(2)}/${e.memoTime.toFixed(2)}`;
    return e.dnf ? `DNF(${split})` : split;
  }

  /** Dismisses a delete request raised by the `U'4` gesture without deleting anything. */
  clearDeleteLastSolveRequest(): void {
    if (!this.deleteLastSolveRequest) return;
    this.deleteLastSolveRequest = false;
    this.notify();
  }

  deleteLastSolve(): void {
    if (this.phase !== 'idle') return;
    const e = this.lastEntry;
    if (!e) return;
    this.storage.delete(this.solveType, e.id);
    this.derivedMetrics.delete(e.id);
    if (this.lastRecordedEntryID === e.id) this.lastRecordedEntryID = null;
    this.deleteLastSolveRequest = false;
    this.notify();
  }

  /**
   * Retroactively flips the newest solve's DNF flag, either way. Times and moves are kept in
   * both directions, so the reconstruction still works.
   */
  setLastSolveDNF(dnf: boolean): void {
    if (this.phase !== 'idle') return;
    const e = this.lastEntry;
    if (!e || e.dnf === dnf) return;
    this.storage.update(this.solveType, e.id, (entry) => { entry.dnf = dnf; });
    if (this.lastRecordedEntryID === e.id) {
      this.lastWasSuccess = !dnf;
      this.lastWasOffByOneFace = false;
    }
    this.notify();
  }

  /**
   * Overrides a wrongly auto-detected DNF. The user is vouching for the physical cube, which is
   * the one case where the ledger may be re-anchored by fiat.
   */
  markLastSolveAsSolved(): void {
    if (this.phase !== 'result' || this.lastWasSuccess) return;
    this.dnfWatch?.();
    this.dnfWatch = null;
    this.lastWasSuccess = true;
    this.physicalState = new CubeState();
    void this.nextScramble();
  }

  // MARK: - Stats

  private invalidateStatCaches(): void {
    this.statSamplesCache.clear();
    this.statWindowsCache.clear();
  }

  private statSamples(field: SolveStatField): StatSample[] {
    const cached = this.statSamplesCache.get(field);
    if (cached) return cached;
    const samples = computeStatSamples(
      this.storage.entries(this.solveType), field, this.derivedMetrics);
    this.statSamplesCache.set(field, samples);
    return samples;
  }

  private windowsFor(kind: SolveStatKind, field: SolveStatField): number[] {
    const key = `${kind}:${field}`;
    const cached = this.statWindowsCache.get(key);
    if (cached) return cached;
    const windows = statWindows(this.statSamples(field), kind, field);
    this.statWindowsCache.set(key, windows);
    return windows;
  }

  statDisplay(kind: SolveStatKind, field: SolveStatField): StatCell {
    return statCell(this.statSamples(field), kind, field, {
      thresholds: this.tierThresholds,
      windows: this.windowsFor(kind, field),
    });
  }

  /** The last <=`limit` attempts of one field — the window both stat charts plot. */
  recentSeries(field: SolveStatField, limit = 100): RecentStatSeries {
    return recentStatSeries(this.statSamples(field), field, limit);
  }

  private loadTierThresholds(): TierThresholds {
    const read = (key: string, fallback: number): number => {
      const raw = this.poolStore?.get(key);
      const v = raw === null || raw === undefined ? NaN : Number(raw);
      return Number.isFinite(v) ? v : fallback;
    };
    return clampTierThresholds(read(TIER_MIDDLE_KEY, 0.5), read(TIER_TOP_KEY, 0.8));
  }

  /** Live update while a divider is dragged — clamped, published, NOT yet persisted. */
  updateTierThreshold(which: 'middle' | 'top', percentile: number): void {
    this.tierThresholds = updatedTierThresholds(this.tierThresholds, which, percentile);
    this.notify();
  }

  /** The drag ended: keep what it chose. */
  persistTierThresholds(): void {
    this.poolStore?.set(TIER_MIDDLE_KEY, String(this.tierThresholds.middle));
    this.poolStore?.set(TIER_TOP_KEY, String(this.tierThresholds.top));
  }
}
