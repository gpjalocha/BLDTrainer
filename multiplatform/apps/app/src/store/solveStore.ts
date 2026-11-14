/**
 * The one `SolveSession` for the whole app run.
 *
 * It cannot live in a component ref: React unmounts the Solve tab whenever another tab is
 * frontmost, so a ref built a fresh session on every visit — and a session is deliberately
 * never disposed, because its move subscription has to survive tab switches (invariant 1 in
 * `solveSession.ts`). The sessions therefore piled up, each still subscribed to the cube, each
 * running its own serial pool refill and each persisting its own copy of the pool over the
 * others'. Visible symptoms: scrambles that had to be generated on the spot because the shared
 * pool had been drained several times over, and a chorus of ledgers reacting to one event.
 *
 * Created on first use rather than at module load, so it is built after the IndexedDB stores
 * have finished loading (`useStoresLoaded` gates the tab).
 */

import { CubeState, SolveSession, type SolveCubeSource } from '@bld/core';
import { getConnection } from './cubeStore';
import { getScrambleProvider } from '../workers/scrambleProvider';

function makeCubeSource(): SolveCubeSource {
  const connection = getConnection();
  return {
    get cubeState(): CubeState { return connection.cubeState; },
    resetCubeState: () => connection.resetCubeState(),
    restoreCubeState: (s) => connection.restoreCubeState(s),
    subscribeMoves: (listener) =>
      connection.on('move', (e) => listener({ moveString: e.moveString, timestamp: e.timestamp })),
    subscribeSolvedAssertions: (listener) => connection.on('cubeSolvedAssertion', () => listener()),
  };
}

let shared: SolveSession | null = null;

export function getSolveSession(): SolveSession {
  return (shared ??= new SolveSession(
    makeCubeSource(),
    getScrambleProvider(),
    undefined,
    // localStorage is the right home for the pool: it is small, and a synchronous read at
    // construction is what lets a fresh launch show a scramble before the solver warms up.
    { get: (k) => localStorage.getItem(k), set: (k, v) => localStorage.setItem(k, v) },
  ));
}
