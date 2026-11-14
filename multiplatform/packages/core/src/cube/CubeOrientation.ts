/**
 * Port of `BLDTrainer/Models/CubeOrientation.swift`.
 *
 * The user's solving orientation, defined by which physical colour faces up and which faces
 * front. Everything orientation-dependent derives from this one object: the colour on each
 * user-frame face (cube-net rendering), the hardware WCA-frame move -> user-frame face map
 * (the BLE layer), and the user-frame move strings.
 */

export const CUBE_COLORS = ['white', 'yellow', 'red', 'orange', 'green', 'blue'] as const;
export type CubeColor = (typeof CUBE_COLORS)[number];

/**
 * Whether an arbitrary value is one of the six colours.
 *
 * Needed wherever a colour arrives from OUTSIDE the type system — localStorage and an imported
 * backup file are the two — because nothing downstream survives a string that is not one.
 * `isValidOrientationPair` does not reject it (`front !== OPPOSITE[junk]` compares against
 * `undefined` and passes), so `makeOrientation` gets through the guard and then throws on
 * `WCA_VECTOR[junk]`, which is a `TypeError` out of the settings constructor — i.e. a web app
 * that renders nothing, from a bad value that a reload cannot clear.
 */
export function isCubeColor(value: unknown): value is CubeColor {
  return typeof value === 'string' && (CUBE_COLORS as readonly string[]).includes(value);
}

const OPPOSITE: Record<CubeColor, CubeColor> = {
  white: 'yellow', yellow: 'white',
  red: 'orange', orange: 'red',
  green: 'blue', blue: 'green',
};

export function oppositeColor(c: CubeColor): CubeColor {
  return OPPOSITE[c];
}

/** Unit vector of the face carrying this colour in WCA standard orientation (white top, green front). */
const WCA_VECTOR: Record<CubeColor, [number, number, number]> = {
  white: [0, 1, 0],
  yellow: [0, -1, 0],
  green: [0, 0, 1],
  blue: [0, 0, -1],
  red: [1, 0, 0],
  orange: [-1, 0, 0],
};

function colorForVector(v: [number, number, number]): CubeColor {
  for (const c of CUBE_COLORS) {
    const w = WCA_VECTOR[c];
    if (w[0] === v[0] && w[1] === v[1] && w[2] === v[2]) return c;
  }
  throw new Error(`no colour for vector ${v.join(',')}`);
}

/** Top and front must be different, non-opposite colours (they share an edge). */
export function isValidOrientationPair(top: CubeColor, front: CubeColor): boolean {
  return front !== top && front !== OPPOSITE[top];
}

export interface CubeOrientation {
  readonly top: CubeColor;
  readonly front: CubeColor;
  /** Physical colour on each user-frame face, indexed U=0, R=1, F=2, D=3, L=4, B=5. */
  readonly userFaceColors: readonly CubeColor[];
  /** WCA move pair (order F,B,U,D,L,R — pair = wcaIndex >> 1) -> user-frame face index. */
  readonly wcaPairToFace: readonly number[];
  /** wcaIndex 0-11 (F F' B B' U U' D D' L L' R R') -> move string in the user's frame. */
  readonly userMoves: readonly string[];
}

export function makeOrientation(top: CubeColor, front: CubeColor): CubeOrientation | null {
  if (!isValidOrientationPair(top, front)) return null;

  // Right face colour = cross product of the up and front axes (right-handed frame).
  const u = WCA_VECTOR[top];
  const f = WCA_VECTOR[front];
  const right = colorForVector([
    u[1] * f[2] - u[2] * f[1],
    u[2] * f[0] - u[0] * f[2],
    u[0] * f[1] - u[1] * f[0],
  ]);

  const colors: CubeColor[] = [top, right, front, OPPOSITE[top], OPPOSITE[right], OPPOSITE[front]];

  // A physical turn of the WCA face carrying colour c is a turn of whichever user-frame face
  // c sits on. WCA pair order F,B,U,D,L,R under the standard colour scheme:
  const wcaPairColors: CubeColor[] = ['green', 'blue', 'white', 'yellow', 'orange', 'red'];
  const wcaPairToFace = wcaPairColors.map((c) => colors.indexOf(c));

  const faceNames = ['U', 'R', 'F', 'D', 'L', 'B'];
  const userMoves: string[] = [];
  for (let i = 0; i < 12; i++) {
    userMoves.push(faceNames[wcaPairToFace[i >> 1]] + ((i & 1) === 1 ? "'" : ''));
  }

  return { top, front, userFaceColors: colors, wcaPairToFace, userMoves };
}

/** White top, red front — reproduces the previously hardcoded tables exactly. */
export const DEFAULT_ORIENTATION: CubeOrientation = makeOrientation('white', 'red')!;

/** The order the Settings front-colour row offers, used to auto-advance an invalidated front. */
export const FRONT_COLOR_ORDER: readonly CubeColor[] = ['green', 'red', 'orange', 'blue', 'yellow', 'white'];

/** First valid front colour for a given top, scanning `FRONT_COLOR_ORDER`. */
export function nextValidFront(top: CubeColor, current: CubeColor): CubeColor {
  if (isValidOrientationPair(top, current)) return current;
  for (const c of FRONT_COLOR_ORDER) if (isValidOrientationPair(top, c)) return c;
  return current;
}
