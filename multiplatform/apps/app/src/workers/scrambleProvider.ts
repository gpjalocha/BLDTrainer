/**
 * `ScrambleProvider` backed by the solver Worker, with a same-thread fallback.
 *
 * The fallback matters: Workers are blocked in a few embedded WebViews and in some
 * file:// contexts, and a Solve tab that silently never produces a scramble is worse than one
 * that stutters for 300 ms. The fallback runs the identical core code, just inline.
 */

import { CubeState, randomTargetState, scrambleMoves, warmUp } from '@bld/core';
import type { GeneratedScramble, ScrambleProvider, SolveType } from '@bld/core';
import type { SolverRequest, SolverResponse } from './solver.worker';

/** Replays the moves to rebuild the target, which keeps `CubeState` off the worker boundary. */
function targetFromMoves(moves: readonly string[]): CubeState {
  const state = new CubeState();
  for (const m of moves) state.applyMoveString(m);
  return state;
}

/** A `ScrambleProvider` that can also be told to build its tables ahead of the first request. */
export interface WarmableScrambleProvider extends ScrambleProvider {
  /** Builds the solver tables now, so the first Solve-tab visit does not wait for them. */
  prewarm(): void;
}

class WorkerScrambleProvider implements ScrambleProvider, WarmableScrambleProvider {
  private nextID = 1;
  private pending = new Map<number, (result: GeneratedScramble) => void>();
  private rejects = new Map<number, (reason: Error) => void>();

  constructor(private worker: Worker) {
    worker.onmessage = (e: MessageEvent<SolverResponse>) => {
      const { id, moves, error } = e.data;
      const resolve = this.pending.get(id);
      const reject = this.rejects.get(id);
      this.pending.delete(id);
      this.rejects.delete(id);
      if (error) reject?.(new Error(error));
      else resolve?.({ target: targetFromMoves(moves), moves });
    };
    worker.onerror = (e) => {
      // A worker-level failure orphans every in-flight request; failing them all is what lets
      // the caller fall back rather than hang.
      const err = new Error(`solver worker failed: ${e.message}`);
      for (const reject of this.rejects.values()) reject(err);
      this.pending.clear();
      this.rejects.clear();
    };
  }

  generate(type: SolveType): Promise<GeneratedScramble> {
    const id = this.nextID++;
    return new Promise<GeneratedScramble>((resolve, reject) => {
      this.pending.set(id, resolve);
      this.rejects.set(id, reject);
      const request: SolverRequest = { id, kind: 'scramble', type };
      this.worker.postMessage(request);
    });
  }

  prewarm(): void {
    // No pending entry: the reply is deliberately ignored, and an orphaned resolver would only
    // be one more thing for `onerror` to have to clean up.
    const request: SolverRequest = { id: this.nextID++, kind: 'warm', type: 'normal' };
    this.worker.postMessage(request);
  }
}

class InlineScrambleProvider implements ScrambleProvider, WarmableScrambleProvider {
  async generate(type: SolveType): Promise<GeneratedScramble> {
    // Yield first so the caller's render can finish before the search blocks the thread.
    await new Promise((r) => setTimeout(r, 0));
    warmUp();
    const target = randomTargetState(type);
    return { target, moves: scrambleMoves(target) };
  }

  prewarm(): void {
    // On the main thread the table build is a ~300 ms stall, so defer it out of the current
    // task rather than freezing whatever navigation asked for it.
    setTimeout(() => warmUp(), 0);
  }
}

let shared: WarmableScrambleProvider | null = null;

export function getScrambleProvider(): WarmableScrambleProvider {
  if (shared) return shared;
  try {
    const worker = new Worker(new URL('./solver.worker.ts', import.meta.url), { type: 'module' });
    shared = new WorkerScrambleProvider(worker);
  } catch {
    shared = new InlineScrambleProvider();
  }
  return shared;
}

/**
 * Starts the worker and builds its tables in the background, from app start.
 *
 * Left until the first Solve-tab visit, this cost lands squarely in front of the user: creating
 * the worker loads its module graph and the first request builds ~350 ms of pruning tables, and
 * both are serialised ahead of the scramble they are waiting to read.
 */
export function prewarmScrambleProvider(): void {
  getScrambleProvider().prewarm();
}
