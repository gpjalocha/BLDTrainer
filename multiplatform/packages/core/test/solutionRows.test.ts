/**
 * The resolved-row pipeline end to end, against the REAL alg database: analyze a captured
 * stream, resolve its rows, and check that the player's rows still replay to solved with their
 * slices intact.
 *
 * This is the integration the Swift build has no test for at all — the equivalent logic lives
 * inside a 1200-line view there. The invariant it guards is the one that kept regressing:
 * a row must reproduce its own raw transition, or `buildNative` drops it back to raw outer
 * moves and every slice in it plays as its wire components.
 */

import { existsSync, readFileSync } from 'node:fs';
import { join } from 'node:path';
import { beforeAll, describe, expect, it } from 'vitest';
import { AlgDatabase, type AlgTables } from '../src/algs/algDatabase';
import { UserAlgStore } from '../src/algs/userAlgStore';
import { memoryKV } from '../src/settings/kv';
import { BufferOrder } from '../src/bld/stickerMap';
import { analyze } from '../src/reconstruction/solveAnalyzer';
import { caseLabel, nativeRows, resolveRows } from '../src/reconstruction/solutionRows';
import {
  applyRenderSequence, parseToken, renderStatesEqual, solvedRenderState, tokenString,
} from '../src/reconstruction/cubeRenderModel';
import { buildNative, settledState } from '../src/reconstruction/reconstructionSchedule';

const DB_PATH = join(__dirname, '../../../../BLDTrainer/Resources/blddb_algs.json');
const havePath = existsSync(DB_PATH);
const buffers = new BufferOrder();
let db: AlgDatabase;

beforeAll(() => {
  db = new AlgDatabase(new UserAlgStore(memoryKV()));
  if (havePath) db.setTables(JSON.parse(readFileSync(DB_PATH, 'utf8')) as AlgTables);
}, 60_000);

function inverseToken(token: string): string {
  const t = parseToken(token);
  return t ? tokenString({ base: t.base, amount: 4 - t.amount }) : token;
}

/** Analyze a capture, resolve rows, build the player schedule, and assert it solves. */
function roundTrip(capture: string) {
  const moves = capture.split(' ').filter(Boolean);
  const times = moves.map((_, i) => 1 + i * 0.1);
  const analysis = analyze(moves, times, { buffers });
  const resolved = resolveRows({ analysis, db });
  const rows = nativeRows(analysis, resolved, times);
  const scramble = applyRenderSequence(
    solvedRenderState(), moves.slice().reverse().map(inverseToken));
  const schedule = buildNative({ rows, scramble, memoTime: 0.9 });
  return { analysis, resolved, schedule };
}

describe.skipIf(!havePath)('resolved rows', () => {
  const captures: [string, string][] = [
    ['edge comm + parity',
      "R' R' U' R R F' B U' U' B' F U R R R U R' F' R U R' U' R' F R R U' R' U'"],
    ['comm cancelling into a parity', "R U' L U R' U' L' U' B' R' U R U' R' R' F R F' R U' B"],
    ['two comms merged into an edge twist', "B D U' L' L' U D' B B L' L' B' R L' D L' L' D' L R'"],
    ['two UFR comms, outside-buffer signature', "D R' D R U' R' D' R D' F F R B R' F F R B' R' U"],
  ];

  for (const [name, capture] of captures) {
    it(`replays ${name} to solved`, () => {
      const { analysis, resolved, schedule } = roundTrip(capture);
      expect(resolved.length).toBe(analysis.length);
      expect(schedule, 'a schedule must be produced').not.toBeNull();
      expect(renderStatesEqual(
        settledState(schedule!, schedule!.finishTime + 1), solvedRenderState()),
      `${name} did not replay to solved`).toBe(true);
    });
  }

  it('resolves a clean row natively and records why when it cannot', () => {
    const { resolved } = roundTrip(
      "R' R' U' R R F' B U' U' B' F U R R R U R' F' R U R' U' R' F R R U' R' U'");
    // Every row either resolved to native tokens or says why not — never silently.
    for (const row of resolved) {
      if (row.pieces === null) expect(row.reason).not.toBe('native');
      else expect(row.pieces.length).toBeGreaterThan(0);
    }
  });

  it('never lets a mistake block claim a native rendering', () => {
    const { analysis, resolved } = roundTrip("R U R' F B L");
    expect(analysis[0]!.type.kind).toBe('mistake');
    expect(resolved[0]!.pieces).toBeNull();
    expect(resolved[0]!.reason).toBe('mistake block');
  });
});

describe('case labels', () => {
  it('marks a floating buffer and colours by type', () => {
    expect(caseLabel({ kind: 'edgeCycle', letters: 'AB', stickers: 'UR-UB', buffer: 'UF' }, buffers))
      .toEqual({ text: 'UF-UR-UB (AB)', color: 'blue' });
    expect(caseLabel({ kind: 'edgeCycle', letters: 'EC', stickers: 'DF-UR', buffer: 'UB' }, buffers).text)
      .toContain('floating');
    expect(caseLabel({ kind: 'mistake' }, buffers).color).toBe('red');
    expect(caseLabel({ kind: 'ltct' }, buffers).color).toBe('purple');
  });
});
