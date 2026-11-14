/**
 * The two-phase solver, off the main thread.
 *
 * Building the pruning tables takes a few hundred milliseconds and each search a few more, which
 * is fine in a worker and a dropped frame budget on the UI thread. The Swift app got the same
 * effect with a detached task; a Worker is the web equivalent, and Capacitor's WebView supports
 * them on both platforms.
 *
 * The worker never warms up at module scope — that would burn CPU on every page load for a user
 * who never opens the Solve tab. Instead the app sends an explicit `warm` request once the tab
 * bar is up, and a `scramble` request warms on demand if that never arrived.
 */

import { randomTargetState, scrambleMoves } from '@bld/core';
import { warmUp } from '@bld/core';
import type { SolveType } from '@bld/core';

export interface SolverRequest {
  id: number;
  /** `warm` builds the tables and answers with no moves; `scramble` produces one scramble. */
  kind: 'warm' | 'scramble';
  type: SolveType;
}

export interface SolverResponse {
  id: number;
  /** The scramble moves; the caller rebuilds the target by replaying them. Empty for `warm`. */
  moves: string[];
  error?: string;
}

let warmed = false;

function ensureWarm(): void {
  if (warmed) return;
  warmUp();
  warmed = true;
}

self.onmessage = (e: MessageEvent<SolverRequest>) => {
  const { id, kind, type } = e.data;
  try {
    ensureWarm();
    const moves = kind === 'warm' ? [] : scrambleMoves(randomTargetState(type));
    const response: SolverResponse = { id, moves };
    self.postMessage(response);
  } catch (err) {
    const response: SolverResponse = {
      id,
      moves: [],
      error: err instanceof Error ? err.message : String(err),
    };
    self.postMessage(response);
  }
};
