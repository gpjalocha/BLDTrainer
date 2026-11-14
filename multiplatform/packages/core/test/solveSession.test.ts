/**
 * The solve session, driven against a fake cube.
 *
 * The interesting cases here are the ORDERING invariants documented at the top of
 * `solveSession.ts` — every one of them was a shipped bug in the Swift app, and every one is
 * reproducible only by delivering move events in a particular order relative to a phase change.
 * A test that just checks "the timer counts up" would not have caught any of them.
 */

import { beforeAll, describe, expect, it } from 'vitest';
import { CubeState } from '../src/cube/CubeState';
import { SolveTimesStorage } from '../src/storage/solveTimesStorage';
import { memoryAsyncKV } from '../src/storage/kv';
import { warmUp } from '../src/solve/cubeSolver';
import { movesToString, solve } from '../src/solve/cubeSolver';
import {
  SolveSession, type GeneratedScramble, type PoolStore, type ScrambleProvider, type SolveCubeSource,
} from '../src/solve/solveSession';
import type { SolveType } from '../src/storage/solveTimesStorage';

beforeAll(() => { warmUp(); }, 120_000);

class FakeCube implements SolveCubeSource {
  cubeState = new CubeState();
  clock = 0;
  private moveListeners: ((e: { moveString: string; timestamp: number }) => void)[] = [];
  private assertionListeners = new Set<() => void>();

  resetCubeState(): void { this.cubeState = new CubeState(); }
  restoreCubeState(s: CubeState): void { this.cubeState = s.clone(); }

  /**
   * Listeners are kept in an ARRAY and called in subscription order, which is what makes the
   * ordering invariants testable at all — a Set would hide the very bug being pinned.
   */
  subscribeMoves(l: (e: { moveString: string; timestamp: number }) => void): () => void {
    this.moveListeners.push(l);
    return () => {
      const i = this.moveListeners.indexOf(l);
      if (i >= 0) this.moveListeners.splice(i, 1);
    };
  }

  subscribeSolvedAssertions(l: () => void): () => void {
    this.assertionListeners.add(l);
    return () => void this.assertionListeners.delete(l);
  }

  turn(moves: string | readonly string[], dt = 0.05): void {
    const list = typeof moves === 'string' ? moves.split(' ').filter(Boolean) : moves;
    for (const m of list) {
      this.clock += dt;
      // The live state is mutated FIRST, then the event is delivered — the same ordering the
      // BLE layer has, and the reason invariant 2 exists.
      this.cubeState.applyMoveString(m);
      for (const l of [...this.moveListeners]) l({ moveString: m, timestamp: this.clock });
    }
  }

  assertSolved(): void {
    this.cubeState = new CubeState();
    for (const l of [...this.assertionListeners]) l();
  }
}

/**
 * A provider that hands out the SAME pre-baked scramble every time, so tests never wait on the
 * solver.
 *
 * Deliberately constant rather than a queue: the session tops its prefetch pool up from the same
 * provider before it awaits its own request, so with a queue it is genuinely ambiguous which
 * scramble the display ends up showing. That ordering is fine in the app (every scramble is
 * random anyway) but it makes a queued fake a coin flip.
 */
class ConstantProvider implements ScrambleProvider {
  constructor(private scramble: GeneratedScramble) {}
  generated = 0;
  async generate(_type: SolveType): Promise<GeneratedScramble> {
    this.generated++;
    return { target: this.scramble.target.clone(), moves: this.scramble.moves.slice() };
  }
}

function scrambleFor(alg: string): GeneratedScramble {
  const target = new CubeState();
  target.applyAlgorithm(alg);
  return { target, moves: alg.split(' ') };
}

function memoryPoolStore(): PoolStore {
  const map = new Map<string, string>();
  return { get: (k) => map.get(k) ?? null, set: (k, v) => void map.set(k, v) };
}

async function makeSession(alg = "R U R' U'") {
  const cube = new FakeCube();
  const storage = new SolveTimesStorage(memoryAsyncKV());
  const provider = new ConstantProvider(scrambleFor(alg));
  const session = new SolveSession(cube, provider, storage, memoryPoolStore(), () => cube.clock);
  // The constructor's first scramble request is async.
  await Promise.resolve();
  await Promise.resolve();
  session.handleTabDidAppear();
  return { session, cube, storage, provider };
}

/** Turns the cube back to solved along a real solver-derived sequence. */
function solveCube(cube: FakeCube): void {
  cube.turn(movesToString(solve(cube.cubeState)).split(' ').filter(Boolean));
}

/** Scrambles the cube exactly as the display asks, so the timer can be armed. */
function performScramble(cube: FakeCube, session: SolveSession): void {
  cube.turn(session.scrambleDisplay);
}

async function startTimer(session: SolveSession, cube: FakeCube): Promise<void> {
  performScramble(cube, session);
  expect(session.isScrambledCorrectly, 'cube is not on the scramble').toBe(true);
  session.beginHold();
  session.armTimer();
  session.releaseTimer();
  expect(session.phase).toBe('memoizing');
}

describe('scramble presentation', () => {
  it('loads a scramble and reports progress as it is executed', async () => {
    const { session, cube } = await makeSession();
    expect(session.scrambleDisplay).toEqual(['R', 'U', "R'", "U'"]);
    expect(session.tokenStates).toEqual(['pending', 'pending', 'pending', 'pending']);

    cube.turn('R');
    expect(session.tokenStates[0]).toBe('matched');
    expect(session.correctionText).toBeNull();

    cube.turn("U R' U'");
    expect(session.tokenStates).toEqual(['matched', 'matched', 'matched', 'matched']);
    expect(session.isScrambledCorrectly).toBe(true);
  });

  it('asks for a fix after a wrong turn', async () => {
    const { session, cube } = await makeSession();
    cube.turn('R F');
    expect(session.correctionText).toBe("F'");
    expect(session.isScrambledCorrectly).toBe(false);
  });

  it('never shows a fix on a cube that is back to solved', async () => {
    const { session, cube } = await makeSession();
    // A detour that nets to identity but never reduces syntactically.
    for (let i = 0; i < 6; i++) cube.turn("R U R' U'");
    expect(cube.cubeState.isSolved).toBe(true);
    expect(session.correctionText).toBeNull();
    expect(session.tokenStates.every((s) => s === 'pending')).toBe(true);
  });
});

describe('timer', () => {
  it('cannot arm unless the cube is on the scramble', async () => {
    const { session, cube } = await makeSession();
    session.beginHold();
    expect(session.phase).toBe('idle'); // beginHold is a no-op on an unscrambled cube

    cube.turn('R');
    session.beginHold();
    expect(session.phase).toBe('idle');
  });

  it('runs, records a successful solve, and moves straight to the next scramble', async () => {
    const { session, cube, storage } = await makeSession();
    await startTimer(session, cube);

    cube.clock += 3; // memo
    solveCube(cube);
    expect(cube.cubeState.isSolved).toBe(true);

    session.stopTimer();
    await Promise.resolve();
    await Promise.resolve();

    const entries = storage.entries('normal');
    expect(entries.length).toBe(1);
    expect(entries[0]!.dnf).toBe(false);
    expect(entries[0]!.memoTime).toBeGreaterThan(2.9);
    expect(entries[0]!.movesCompact, 'the executed stream was not captured').toBeTruthy();
    // Success shows no result screen — it goes straight on.
    expect(session.phase).toBe('idle');
  });

  it('a move while armed disarms rather than timing a solve that already happened', async () => {
    const { session, cube } = await makeSession();
    performScramble(cube, session);
    session.beginHold();
    session.armTimer();
    expect(session.phase).toBe('armed');

    cube.turn('F');
    expect(session.phase).toBe('idle');

    session.releaseTimer();
    expect(session.phase).toBe('idle'); // never started
  });

  it('records a DNF and waits for the cube to be solved', async () => {
    const { session, cube, storage } = await makeSession();
    await startTimer(session, cube);
    cube.turn('U'); // not a solve
    session.stopTimer();

    expect(session.phase).toBe('result');
    expect(session.lastWasSuccess).toBe(false);
    expect(storage.entries('normal')[0]!.dnf).toBe(true);

    // Resolve the cube; the watcher advances only once the events say so.
    solveCube(cube);
    await Promise.resolve();
    await Promise.resolve();
    expect(session.phase).toBe('idle');
  });

  it('treats an off-by-one-face finish as a +2, not a DNF', async () => {
    const { session, cube, storage } = await makeSession();
    await startTimer(session, cube);
    solveCube(cube);
    cube.turn('R'); // one face turn off
    session.stopTimer();

    const entry = storage.entries('normal')[0]!;
    expect(entry.dnf).toBe(false);
    expect(entry.plusTwo).toBe(true);
    expect(session.lastWasOffByOneFace).toBe(true);
    expect(session.phase).toBe('result');
  });
});

/**
 * The DNF hint — what the result screen says went wrong. The interesting part is not the
 * wording (that is the localizer's, tested in its own suite) but that the session runs the pass
 * at all, only for a genuine DNF, and drops the hint when the screen it belongs to goes away.
 */
describe('DNF mistake hint', () => {
  /** The pass is deferred by a macrotask so the result screen paints first. */
  const settleHint = () => new Promise((r) => setTimeout(r, 0));

  it('names the extra move the solve ended on', async () => {
    const { session, cube } = await makeSession("R U R' F' U2 L D");
    await startTimer(session, cube);

    // The true solution with one extra F wedged into it: exactly the shape the localizer's
    // "extra" hypothesis describes, residual = S_k^-1 . F . S_k.
    const solution = movesToString(solve(cube.cubeState)).split(' ').filter(Boolean);
    cube.turn([...solution.slice(0, 3), 'F', ...solution.slice(3)]);
    session.stopTimer();

    expect(session.phase).toBe('result');
    expect(session.dnfMistakeHint).toBeNull(); // nothing yet — the screen goes up first
    await settleHint();
    expect(session.dnfMistakeHint).toMatch(/^Possible mistake: extra F at move 4 of /);
  });

  it('says nothing on a +2, which is not a mistake to find', async () => {
    const { session, cube } = await makeSession();
    await startTimer(session, cube);
    solveCube(cube);
    cube.turn('R');
    session.stopTimer();

    await settleHint();
    expect(session.lastWasOffByOneFace).toBe(true);
    expect(session.dnfMistakeHint).toBeNull();
  });

  it('clears the hint once the cube is resolved and the next scramble is up', async () => {
    const { session, cube } = await makeSession("R U R' F' U2 L D");
    await startTimer(session, cube);
    const solution = movesToString(solve(cube.cubeState)).split(' ').filter(Boolean);
    cube.turn([...solution.slice(0, 3), 'F', ...solution.slice(3)]);
    session.stopTimer();
    await settleHint();
    expect(session.dnfMistakeHint).not.toBeNull();

    solveCube(cube);
    await Promise.resolve();
    await Promise.resolve();
    expect(session.phase).toBe('idle');
    expect(session.dnfMistakeHint).toBeNull();
  });
});

describe('ordering invariants', () => {
  /**
   * Invariant 2/3/4 together: the final fixing move of a DNF recovery must not be registered
   * against the freshly loaded scramble. This is the "bogus Fix:" bug family.
   */
  it('does not register the final DNF-fixing move against the next scramble', async () => {
    const { session, cube } = await makeSession();
    await startTimer(session, cube);
    cube.turn('U');
    session.stopTimer();
    expect(session.phase).toBe('result');

    // The recovery ends on a DOUBLE turn, which arrives as two quarter-turn events — the exact
    // shape that made the live state look solved one event early.
    cube.turn('R2');
    solveCube(cube);
    await Promise.resolve();
    await Promise.resolve();

    expect(cube.cubeState.isSolved).toBe(true);
    expect(session.phase).toBe('idle');
    expect(session.correctionText, 'a solved cube can never owe a fix').toBeNull();
  });

  it('keeps the ledger true across a tab switch and warns on an unsolved cube', async () => {
    const { session, cube } = await makeSession();
    session.handleTabDidDisappear();
    cube.turn('F'); // an off-tab move that is not part of the scramble
    session.handleTabDidAppear();
    expect(session.needsSolvedCube).toBe(true);
    expect(session.isScrambledCorrectly).toBe(false);

    cube.turn("F'"); // back to solved
    expect(session.needsSolvedCube).toBe(false);
    expect(session.correctionText).toBeNull();
  });

  it('accepts a scramble completed off-tab', async () => {
    const { session, cube } = await makeSession();
    session.handleTabDidDisappear();
    cube.turn(session.scrambleDisplay);
    session.handleTabDidAppear();
    expect(session.needsSolvedCube).toBe(false);
    expect(session.tokenStates.every((s) => s === 'matched')).toBe(true);
    expect(session.isScrambledCorrectly).toBe(true);
  });

  it('honours a solved assertion while a DNF result is waiting', async () => {
    const { session, cube } = await makeSession();
    await startTimer(session, cube);
    cube.turn('U');
    session.stopTimer();
    expect(session.phase).toBe('result');

    // The cube slept mid-recovery, so the moves that resolved it reached nobody. The user hits
    // Reset Cube, which asserts solved — exactly what the watcher was waiting for.
    cube.assertSolved();
    await Promise.resolve();
    await Promise.resolve();
    expect(session.phase).toBe('idle');
  });
});

describe('editing the last solve', () => {
  it('flips and clears the DNF flag, keeping the times', async () => {
    const { session, cube, storage } = await makeSession();
    await startTimer(session, cube);
    solveCube(cube);
    session.stopTimer();
    await Promise.resolve();
    await Promise.resolve();

    expect(session.hasLastSolve).toBe(true);
    expect(session.lastSolveIsDNF).toBe(false);
    const total = storage.entries('normal')[0]!.totalTime;

    session.setLastSolveDNF(true);
    expect(session.lastSolveIsDNF).toBe(true);
    expect(storage.entries('normal')[0]!.totalTime).toBe(total);

    session.setLastSolveDNF(false);
    expect(session.lastSolveIsDNF).toBe(false);
  });

  it('deletes the last solve', async () => {
    const { session, cube, storage } = await makeSession();
    await startTimer(session, cube);
    solveCube(cube);
    session.stopTimer();
    await Promise.resolve();
    await Promise.resolve();

    expect(storage.entries('normal').length).toBe(1);
    session.deleteLastSolve();
    expect(storage.entries('normal').length).toBe(0);
    expect(session.hasLastSolve).toBe(false);
  });
});

describe('scramble pool', () => {
  it('refills in the background and serves the next scramble instantly', async () => {
    const { session, provider } = await makeSession();
    // Let the serial refill chain run.
    for (let i = 0; i < 20; i++) await Promise.resolve();
    expect(provider.generated).toBeGreaterThan(1);
    expect(session.isGeneratingScramble).toBe(false);
  });
});
