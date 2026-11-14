import { describe, expect, it } from 'vitest';
import { CubeState, DEFAULT_ORIENTATION, makeOrientation } from '../src/index';

const SOLVED_FACELETS =
  'UUUUUUUUU' + 'RRRRRRRRR' + 'FFFFFFFFF' + 'DDDDDDDDD' + 'LLLLLLLLL' + 'BBBBBBBBB';

describe('CubeState', () => {
  it('starts solved and renders the solved facelet string', () => {
    const s = CubeState.solved();
    expect(s.isSolved).toBe(true);
    expect(s.asString()).toBe(SOLVED_FACELETS);
  });

  it('returns to solved after four quarter turns of any face', () => {
    for (const face of ['U', 'R', 'F', 'D', 'L', 'B']) {
      const s = CubeState.fromAlgorithm(`${face} ${face} ${face} ${face}`);
      expect(s.isSolved, `${face}4 should be identity`).toBe(true);
    }
  });

  it('treats X2 as X X and X' + "' as XXX", () => {
    for (const face of ['U', 'R', 'F', 'D', 'L', 'B']) {
      expect(CubeState.fromAlgorithm(`${face}2`).equals(CubeState.fromAlgorithm(`${face} ${face}`))).toBe(true);
      expect(CubeState.fromAlgorithm(`${face}'`).equals(CubeState.fromAlgorithm(`${face} ${face} ${face}`))).toBe(true);
    }
  });

  it('has order 6 for the R U sequence (classic sanity check)', () => {
    const s = CubeState.solved();
    for (let i = 0; i < 105; i++) s.applyAlgorithm('R U');
    expect(s.isSolved).toBe(true);
    const t = CubeState.solved();
    for (let i = 0; i < 104; i++) t.applyAlgorithm('R U');
    expect(t.isSolved).toBe(false);
  });

  it('inverse undoes the state', () => {
    const s = CubeState.fromAlgorithm("R U R' U' F' L D2 B");
    expect(s.applying(s.inverse).isSolved).toBe(true);
    expect(s.inverse.applying(s).isSolved).toBe(true);
  });

  it('applying composes: A then B equals the state of the concatenated algorithm', () => {
    const a = "R U R' U'";
    const b = "F' L D2";
    const composed = CubeState.fromAlgorithm(a).applying(CubeState.fromAlgorithm(b));
    expect(composed.equals(CubeState.fromAlgorithm(`${a} ${b}`))).toBe(true);
  });

  it('detects an off-by-one-face-turn state but not a solved one', () => {
    expect(CubeState.solved().isOffByOneFaceTurn).toBe(false);
    expect(CubeState.fromAlgorithm('U').isOffByOneFaceTurn).toBe(true);
    expect(CubeState.fromAlgorithm('U2').isOffByOneFaceTurn).toBe(true);
    expect(CubeState.fromAlgorithm("R U R' U'").isOffByOneFaceTurn).toBe(false);
  });

  it('reports BLD diff counts for a pure corner 3-cycle', () => {
    // A corner comm moves exactly 3 corners, nothing else.
    const s = CubeState.fromAlgorithm("R U' R' D' R U R' D");
    const [edgeCycle, edgeTwist, cornerCycle] = s.diffCounts;
    expect(edgeCycle).toBe(0);
    expect(edgeTwist).toBe(0);
    expect(cornerCycle).toBe(3);
  });

  it('gives distinct keys to distinct states and equal keys to equal ones', () => {
    expect(CubeState.fromAlgorithm('R').key).not.toBe(CubeState.fromAlgorithm('U').key);
    expect(CubeState.fromAlgorithm("R U R' U'").key).toBe(CubeState.fromAlgorithm("R U R' U'").key);
  });
});

describe('CubeOrientation', () => {
  it('reproduces the hardcoded default tables (white top, red front)', () => {
    expect(DEFAULT_ORIENTATION.wcaPairToFace).toEqual([4, 1, 0, 3, 5, 2]);
    expect(DEFAULT_ORIENTATION.userMoves).toEqual(
      ['L', "L'", 'R', "R'", 'U', "U'", 'D', "D'", 'B', "B'", 'F', "F'"],
    );
    expect(DEFAULT_ORIENTATION.userFaceColors).toEqual(
      ['white', 'blue', 'red', 'yellow', 'green', 'orange'],
    );
  });

  it('rejects equal or opposite top/front pairs', () => {
    expect(makeOrientation('white', 'white')).toBeNull();
    expect(makeOrientation('white', 'yellow')).toBeNull();
    expect(makeOrientation('white', 'green')).not.toBeNull();
  });

  it('maps WCA identity for the WCA orientation itself (white top, green front)', () => {
    const wca = makeOrientation('white', 'green')!;
    // WCA pair order is F,B,U,D,L,R; in the WCA frame those are faces F=2,B=5,U=0,D=3,L=4,R=1.
    expect(wca.wcaPairToFace).toEqual([2, 5, 0, 3, 4, 1]);
  });

  it('produces a valid frame for every legal top/front pair', () => {
    const colors = ['white', 'yellow', 'red', 'orange', 'green', 'blue'] as const;
    let count = 0;
    for (const top of colors) {
      for (const front of colors) {
        const o = makeOrientation(top, front);
        if (!o) continue;
        count++;
        expect(new Set(o.userFaceColors).size).toBe(6);
        expect([...o.wcaPairToFace].sort()).toEqual([0, 1, 2, 3, 4, 5]);
      }
    }
    expect(count).toBe(24);
  });
});
