/**
 * Cross-implementation golden vectors for the cube model.
 *
 * Every expected value here was produced by RUNNING the Swift `CubeState` / `CubeOrientation`
 * — not derived by hand. This is what catches a port that is self-consistent but disagrees
 * with the app the user already has data in: the facelet strings drive the cube-net view, and
 * the orientation table decides which physical face a hardware move is attributed to, so a
 * silent divergence here would mistrack every solve rather than fail visibly.
 *
 * Regenerate with the harness in `tools/swift-golden/`.
 */

import { describe, expect, it } from 'vitest';
import { CubeState, makeOrientation, type CubeColor } from '../src/index';

describe('facelet rendering matches the Swift implementation', () => {
  const vectors: Array<[alg: string, facelets: string]> = [
  ["R", "UUFUUFUUFRRRRRRRRRFFDFFDFFDDDBDDBDDBLLLLLLLLLUBBUBBUBB"],
  ["U'", "UUUUUUUUUFFFRRRRRRLLLFFFFFFDDDDDDDDDBBBLLLLLLRRRBBBBBB"],
  ["F2", "UUUUUUDDDLRRLRRLRRFFFFFFFFFUUUDDDDDDLLRLLRLLRBBBBBBBBB"],
  ["R U R' U'", "UULUUFUUFRRUBRRURRFFDFFUFFFDDRDDDDDDBLLLLLLLLBRRBBBBBB"],
  ["R U' R' D' R U R' D", "UUUUUURUURRRRRRFRFBFFFFFFFUDDLDDDDDDLLDLLLLLLBBBBBBRBB"],
  ["x", "UUUUUUUUURRRRRRRRRFFFFFFFFFDDDDDDDDDLLLLLLLLLBBBBBBBBB"],
  ["R L U2 F' B D2 L'", "DRRBUBDRRBLBDRDFLFLDDBFFLDDULRFDFULRBUFRLRBUFUULBBFUUL"],
  ];

  for (const [alg, facelets] of vectors) {
    it(`renders "${alg}" to Swift's facelet string`, () => {
      expect(CubeState.fromAlgorithm(alg).asString()).toBe(facelets);
    });
  }

  it('ignores an unknown token exactly as Swift does', () => {
    // "x" is a rotation, which neither implementation parses — both leave the cube untouched.
    // Pinned because "silently ignore" is a decision, not an accident, and the reconstruction
    // layer relies on it.
    expect(CubeState.fromAlgorithm('x').isSolved).toBe(true);
  });
});

describe('orientation tables match the Swift implementation', () => {
  const vectors: Array<[pair: string, faceColors: string, wcaPairToFace: string, userMoves: string]> = [
  ["white,red", "white,blue,red,yellow,green,orange", "4,1,0,3,5,2", "L L' R R' U U' D D' B B' F F'"],
  ["white,orange", "white,green,orange,yellow,blue,red", "1,4,0,3,2,5", "R R' L L' U U' D D' F F' B B'"],
  ["white,green", "white,red,green,yellow,orange,blue", "2,5,0,3,4,1", "F F' B B' U U' D D' L L' R R'"],
  ["white,blue", "white,orange,blue,yellow,red,green", "5,2,0,3,1,4", "B B' F F' U U' D D' R R' L L'"],
  ["yellow,red", "yellow,green,red,white,blue,orange", "1,4,3,0,5,2", "R R' L L' D D' U U' B B' F F'"],
  ["yellow,orange", "yellow,blue,orange,white,green,red", "4,1,3,0,2,5", "L L' R R' D D' U U' F F' B B'"],
  ["yellow,green", "yellow,orange,green,white,red,blue", "2,5,3,0,1,4", "F F' B B' D D' U U' R R' L L'"],
  ["yellow,blue", "yellow,red,blue,white,orange,green", "5,2,3,0,4,1", "B B' F F' D D' U U' L L' R R'"],
  ["red,white", "red,green,white,orange,blue,yellow", "1,4,2,5,3,0", "R R' L L' F F' B B' D D' U U'"],
  ["red,yellow", "red,blue,yellow,orange,green,white", "4,1,5,2,3,0", "L L' R R' B B' F F' D D' U U'"],
  ["red,green", "red,yellow,green,orange,white,blue", "2,5,4,1,3,0", "F F' B B' L L' R R' D D' U U'"],
  ["red,blue", "red,white,blue,orange,yellow,green", "5,2,1,4,3,0", "B B' F F' R R' L L' D D' U U'"],
  ["orange,white", "orange,blue,white,red,green,yellow", "4,1,2,5,0,3", "L L' R R' F F' B B' U U' D D'"],
  ["orange,yellow", "orange,green,yellow,red,blue,white", "1,4,5,2,0,3", "R R' L L' B B' F F' U U' D D'"],
  ["orange,green", "orange,white,green,red,yellow,blue", "2,5,1,4,0,3", "F F' B B' R R' L L' U U' D D'"],
  ["orange,blue", "orange,yellow,blue,red,white,green", "5,2,4,1,0,3", "B B' F F' L L' R R' U U' D D'"],
  ["green,white", "green,orange,white,blue,red,yellow", "0,3,2,5,1,4", "U U' D D' F F' B B' R R' L L'"],
  ["green,yellow", "green,red,yellow,blue,orange,white", "0,3,5,2,4,1", "U U' D D' B B' F F' L L' R R'"],
  ["green,red", "green,white,red,blue,yellow,orange", "0,3,1,4,5,2", "U U' D D' R R' L L' B B' F F'"],
  ["green,orange", "green,yellow,orange,blue,white,red", "0,3,4,1,2,5", "U U' D D' L L' R R' F F' B B'"],
  ["blue,white", "blue,red,white,green,orange,yellow", "3,0,2,5,4,1", "D D' U U' F F' B B' L L' R R'"],
  ["blue,yellow", "blue,orange,yellow,green,red,white", "3,0,5,2,1,4", "D D' U U' B B' F F' R R' L L'"],
  ["blue,red", "blue,yellow,red,green,white,orange", "3,0,4,1,5,2", "D D' U U' L L' R R' B B' F F'"],
  ["blue,orange", "blue,white,orange,green,yellow,red", "3,0,1,4,2,5", "D D' U U' R R' L L' F F' B B'"],
  ];

  it('covers all 24 legal orientations', () => {
    expect(vectors).toHaveLength(24);
  });

  for (const [pair, faceColors, wcaPairToFace, userMoves] of vectors) {
    it(`derives Swift's tables for ${pair}`, () => {
      const [top, front] = pair.split(',') as [CubeColor, CubeColor];
      const o = makeOrientation(top, front);
      expect(o).not.toBeNull();
      expect(o!.userFaceColors.join(',')).toBe(faceColors);
      expect(o!.wcaPairToFace.join(',')).toBe(wcaPairToFace);
      expect(o!.userMoves.join(' ')).toBe(userMoves);
    });
  }
});
