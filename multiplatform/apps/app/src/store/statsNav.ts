/**
 * The last training/solve context the user looked at — the React counterpart of Swift's
 * `StatsNavContext` (`Views/StatsView.swift`).
 *
 * Written by the Train and Solve tabs (on appear and on every selection change), read once by
 * the Stats tab when it mounts, so opening Stats lands on whatever the user was just doing
 * instead of on whatever they last selected inside Stats.
 *
 * **Consumed once**, and that is the whole design: after it is read the value is dropped, so
 * navigating around inside the Stats tab is never overridden until the user visits Train or
 * Solve again. A value that stuck would snap the selection back on every re-render.
 *
 * A plain module-level variable rather than React state, for the same reason the Swift original
 * is a static: nothing should re-render because this changed — it is read at mount, once, by the
 * one view that cares.
 */

import type { SolveType } from '@bld/core';

export type StatsNavSource =
  | { kind: 'solve'; type: SolveType }
  | { kind: 'training'; category: string; buffer: string };

let last: StatsNavSource | null = null;

export const statsNavContext = {
  set(source: StatsNavSource): void { last = source; },
  /** Reads and clears — see the note above about being consumed once. */
  take(): StatsNavSource | null {
    const value = last;
    last = null;
    return value;
  },
};
