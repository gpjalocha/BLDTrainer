/**
 * Port of `BLDTrainerTests/CubeRenderModelTests.swift`.
 *
 * The headline test is the rotation convention: it guards the one subtle invariant (continuous
 * turn direction) that a solved-cube round trip would silently pass while animating backwards
 * and snapping at the end.
 */

import { describe, expect, it } from 'vitest';
import {
  ALL_POSITIONS, FACES, applyBase, applyRenderSequence, applyRenderToken, faceIndex, layerTurn,
  parseToken, posFromIndex, project, renderStatesEqual, rotationConventionFailures,
  solvedRenderState, tokenString, type Face, type ProjectedFace,
} from '../src/reconstruction/cubeRenderModel';

/** Inverse of one notation token — base kept, amount 1<->3, 2 fixed. */
function inverse(token: string): string {
  const t = parseToken(token);
  if (!t) return token;
  return tokenString({ base: t.base, amount: 4 - t.amount });
}

function centroid(f: ProjectedFace): [number, number] {
  let x = 0;
  let y = 0;
  for (const c of f.corners) { x += c[0]; y += c[1]; }
  return [x / f.corners.length, y / f.corners.length];
}

describe('rotation-direction convention', () => {
  it('animates onto the exact discrete after-state for every token', () => {
    const failures = rotationConventionFailures();
    expect(failures.slice(0, 10).join('\n')).toBe('');
    expect(failures).toEqual([]);
  });
});

describe('solved state', () => {
  it('has 54 stickers, 9 of each face', () => {
    const state = solvedRenderState();
    const counts = new Map<Face, number>();
    let total = 0;
    for (const slot of state) {
      if (slot < 0) continue;
      total++;
      const face = FACES[slot]!;
      counts.set(face, (counts.get(face) ?? 0) + 1);
    }
    expect(total).toBe(54);
    for (const face of FACES) expect(counts.get(face), face).toBe(9);
  });
});

describe('move algebra', () => {
  it('makes four quarter turns of any base the identity', () => {
    for (const base of 'URFDLBMESudrlfbxyz') {
      let s = solvedRenderState();
      for (let i = 0; i < 4; i++) s = applyBase(s, base, 1);
      expect(renderStatesEqual(s, solvedRenderState()), `${base} x4`).toBe(true);
    }
  });

  it('undoes a move with its inverse', () => {
    for (const token of ['R', 'U2', "M'", 'r', "l'", 'S', 'E', 'x', "y'", 'F2']) {
      const s1 = applyRenderToken(solvedRenderState(), token);
      const s2 = applyRenderToken(s1, inverse(token));
      expect(renderStatesEqual(s2, solvedRenderState()), `${token} then ${inverse(token)}`)
        .toBe(true);
    }
  });

  it('turns only the middle layer for a slice', () => {
    const solved = solvedRenderState();
    const s = applyRenderToken(solved, 'M');
    expect(renderStatesEqual(s, solved)).toBe(false);
    for (let slot = 0; slot < solved.length; slot++) {
      if (solved[slot] === s[slot]) continue;
      const pos = posFromIndex(Math.floor(slot / 6));
      expect(pos[0], `M moved a non-middle cubie at ${pos.join(',')}`).toBe(0);
    }
  });
});

describe('real reconstruction round trip', () => {
  it('round-trips a full solution with slices, wides and rotations', () => {
    // The Tommy Cherry WR solution (memo rotations + edges + corners) — the same fixture the
    // Python prototype and the Swift suite validate against.
    const solution = [
      "x'", 'y', "x'",
      'R', "E'", 'R2', 'E', 'R',
      "S'", "R'", "F'", 'R', 'S', "R'", 'F', 'R',
      'U', 'M', "U'", "l'", 'E', 'l', 'U', "l'", "E'", 'L', "U'",
      'R', 'M', "U'", "M'", 'U2', 'M', "U'", "M'", "R'",
      "M'", "U'", "L'", 'U', 'M', "U'", 'L',
      'R', "U'", "R'", 'U', 'R', "D'", "R'", "U'", 'R', 'U', 'D', "R'", 'U',
      'R', "U'", "D'", 'R2', 'D', 'R', 'U2', "R'", "D'", 'R', 'U2', 'R', 'U', 'D', "R'",
      'U', 'R', 'U2', 'R', 'D', "R'", "U'", 'R', "D'", 'R2', 'U', 'R', 'U2', "R'",
    ];
    const scrambled = applyRenderSequence(solvedRenderState(), solution);
    expect(renderStatesEqual(scrambled, solvedRenderState()),
      'the solution should not be a fixed point').toBe(false);
    const back = applyRenderSequence(scrambled, solution.slice().reverse().map(inverse));
    expect(renderStatesEqual(back, solvedRenderState())).toBe(true);
  });
});

describe('parsing', () => {
  it('reads bases, doubles and primes', () => {
    expect(parseToken('R')).toEqual({ base: 'R', amount: 1 });
    expect(parseToken('U2')).toEqual({ base: 'U', amount: 2 });
    expect(parseToken("M'")).toEqual({ base: 'M', amount: 3 });
    expect(parseToken("x'")).toEqual({ base: 'x', amount: 3 });
    expect(parseToken('Q')).toBeNull();
    expect(parseToken('R3')).toBeNull();
  });
});

describe('projection', () => {
  it('shows exactly three faces from a generic isometric view', () => {
    const visible = project(solvedRenderState()).filter((f) => f.face !== null);
    expect(visible.length).toBe(27);
  });

  it('only shows interior plastic through an opened layer', () => {
    const closed = project(solvedRenderState()).filter((f) => f.face === null);
    expect(closed.length, 'an assembled cube exposes no interior').toBe(27);

    // A whole-cube rotation opens nothing either — the layer is everything.
    const spun = project(solvedRenderState(), { turning: [layerTurn('y', 1, 0.5)] });
    expect(spun.filter((f) => f.face === null).length, 'a rotation opens no seam').toBe(27);

    const open = project(solvedRenderState(), { turning: [layerTurn('U', 1, 0.5)] })
      .filter((f) => f.face === null);
    expect(open.length, 'a mid-turn cube must expose interior plastic').toBeGreaterThan(27);

    // A slice separates on both sides, so it opens more than a face turn does.
    const slice = project(solvedRenderState(), { turning: [layerTurn('M', 1, 0.5)] })
      .filter((f) => f.face === null);
    expect(slice.length).toBeGreaterThan(open.length);

    expect(project(solvedRenderState(), { showBody: false }).every((f) => f.face !== null))
      .toBe(true);
  });

  it('paints every sticker after the body face it sits on', () => {
    const projected = project(solvedRenderState());
    const bodies = projected.filter((f) => f.face === null);
    for (const sticker of projected) {
      if (sticker.face === null) continue;
      const [cx, cy] = centroid(sticker);
      // The body quad a sticker sits on shares its centroid, up to the outward lift; distinct
      // cubie faces are at least 0.5 apart.
      const host = bodies.find((b) => {
        const [bx, by] = centroid(b);
        return (bx - cx) ** 2 + (by - cy) ** 2 < 0.01;
      });
      expect(host, 'every visible sticker sits on a body face').toBeDefined();
      expect(host!.depth, 'the body must be painted before its sticker')
        .toBeLessThan(sticker.depth);
    }
  });

  it('tags the stickers of an in-flight turn', () => {
    expect(project(solvedRenderState()).every((f) => !f.isTurning)).toBe(true);
    const projected = project(solvedRenderState(), { turning: [layerTurn('U', 1, 0.5)] });
    expect(projected.some((f) => f.isTurning), 'a U turn should tag turning stickers').toBe(true);
    expect(projected.some((f) => !f.isTurning), "lower layers aren't turning").toBe(true);
  });

  it('is painter-sorted far to near', () => {
    const depths = project(solvedRenderState()).map((f) => f.depth);
    expect(depths).toEqual(depths.slice().sort((a, b) => a - b));
  });

  it('reveals different faces as the view spins about y', () => {
    const faceSet = (azimuth: number) => new Set(
      project(solvedRenderState(), { azimuth, showBody: false }).map((f) => f.face));
    const front = faceSet(0.62);
    const back = faceSet(0.62 + Math.PI);
    expect(front.size).toBe(3);
    expect(back.size).toBe(3);
    expect([...front].sort()).not.toEqual([...back].sort());
    // A y-rotation fixes the vertical axis and the downward elevation always shows the top.
    expect([...front].filter((f) => back.has(f))).toEqual(['U']);
  });
});

describe('grid indexing', () => {
  it('round-trips every cubie position', () => {
    for (const pos of ALL_POSITIONS) {
      const idx = (pos[0] + 1) * 9 + (pos[1] + 1) * 3 + (pos[2] + 1);
      expect(posFromIndex(idx)).toEqual(pos);
    }
  });

  it('orders faces the way CubeState does', () => {
    expect(FACES.map(faceIndex)).toEqual([0, 1, 2, 3, 4, 5]);
  });
});
