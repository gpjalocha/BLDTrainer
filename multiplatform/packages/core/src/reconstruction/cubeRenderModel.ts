/**
 * Port of `BLDTrainer/Models/CubeRenderModel.swift` — pure geometry and move model behind the
 * 3D reconstruction player.
 *
 * Frame: +x = R, +y = U, +z = F. Face letters follow `CubeState`'s face order (U=0, R=1, F=2,
 * D=3, L=4, B=5), which is also the index into `CubeOrientation.userFaceColors`. Moves are in
 * the USER's solving frame — the analyzer's output is already frame-relative, so applying "U"
 * here turns the +y layer directly, with no WCA remap.
 *
 * The state is 54 stickers, each a (cubie position, outward normal) pair carrying a face color.
 * A move rotates the affected layer with integer quarter-turn maps (`rotateQuarterCW`); the
 * renderer interpolates a turn continuously (`rotate`), and `layerTurn` gives the layer + axis
 * + angle. The load-bearing subtlety is the sign of that continuous angle, which
 * `rotationConventionFailures` exists to pin.
 *
 * Difference from Swift: the sticker set is a flat `Int8Array` indexed by
 * `posIndex * 6 + normalIndex` rather than a `[Sticker: Face]` dictionary. Swift hashed a
 * struct key per sticker per move; here the whole state is 162 bytes, a move is a linear scan,
 * and — unlike a Swift `Dictionary` — iteration order is deterministic, so two runs of the
 * painter's sort can never disagree on how they break a depth tie.
 */

import type { CubeColor, CubeOrientation } from '../cube/CubeOrientation';

export type Vec3 = readonly [number, number, number];

export const AXIS_X = 0;
export const AXIS_Y = 1;
export const AXIS_Z = 2;
export type Axis = 0 | 1 | 2;

/** A sticker's home face. The index matches `CubeState` / `userFaceColors` ordering. */
export const FACES = ['U', 'R', 'F', 'D', 'L', 'B'] as const;
export type Face = (typeof FACES)[number];

export function faceIndex(face: Face): number {
  return FACES.indexOf(face);
}

// MARK: - Grid indexing

/** 0..26 for a cubie position with each coordinate in {-1, 0, 1}. The core is 13. */
export function posIndex(v: Vec3): number {
  return (v[0] + 1) * 9 + (v[1] + 1) * 3 + (v[2] + 1);
}

export function posFromIndex(index: number): Vec3 {
  return [Math.floor(index / 9) - 1, (Math.floor(index / 3) % 3) - 1, (index % 3) - 1];
}

/** The six outward face normals, and the face each carries when solved. */
export const FACE_NORMALS: readonly { normal: Vec3; face: Face }[] = [
  { normal: [0, 1, 0], face: 'U' },
  { normal: [0, -1, 0], face: 'D' },
  { normal: [1, 0, 0], face: 'R' },
  { normal: [-1, 0, 0], face: 'L' },
  { normal: [0, 0, 1], face: 'F' },
  { normal: [0, 0, -1], face: 'B' },
];

function normalIndex(v: Vec3): number {
  for (let i = 0; i < FACE_NORMALS.length; i++) {
    const n = FACE_NORMALS[i]!.normal;
    if (n[0] === v[0] && n[1] === v[1] && n[2] === v[2]) return i;
  }
  return -1;
}

const CORE_INDEX = posIndex([0, 0, 0]);

/** The 26 cubie positions — every grid cell except the core. */
export const ALL_POSITIONS: readonly Vec3[] = (() => {
  const out: Vec3[] = [];
  for (let x = -1; x <= 1; x++) {
    for (let y = -1; y <= 1; y++) {
      for (let z = -1; z <= 1; z++) {
        if (x === 0 && y === 0 && z === 0) continue;
        out.push([x, y, z]);
      }
    }
  }
  return out;
})();

const STICKER_SLOTS = 27 * 6;

/**
 * 54 stickers as a flat table: `state[posIndex * 6 + normalIndex]` is the face index, or -1
 * where no sticker sits.
 */
export type RenderState = Int8Array;

export function solvedRenderState(): RenderState {
  const state = new Int8Array(STICKER_SLOTS).fill(-1);
  for (const pos of ALL_POSITIONS) {
    for (let n = 0; n < FACE_NORMALS.length; n++) {
      const { normal, face } = FACE_NORMALS[n]!;
      const onFace = (normal[0] !== 0 && normal[0] === pos[0])
        || (normal[1] !== 0 && normal[1] === pos[1])
        || (normal[2] !== 0 && normal[2] === pos[2]);
      if (onFace) state[posIndex(pos) * 6 + n] = faceIndex(face);
    }
  }
  return state;
}

/** The face carried by the sticker at `pos` facing `normal`, or null if there is none. */
export function stickerFace(state: RenderState, pos: Vec3, normal: Vec3): Face | null {
  const n = normalIndex(normal);
  if (n < 0) return null;
  const face = state[posIndex(pos) * 6 + n]!;
  return face < 0 ? null : FACES[face]!;
}

export function renderStatesEqual(a: RenderState, b: RenderState): boolean {
  if (a.length !== b.length) return false;
  for (let i = 0; i < a.length; i++) if (a[i] !== b[i]) return false;
  return true;
}

// MARK: - Move table

export interface RenderMoveDef {
  readonly axis: Axis;
  /** +1 = clockwise about the positive end of the axis. */
  readonly sign: number;
  /** Does a cubie at this coordinate (along `axis`) turn? */
  readonly inLayer: (coord: number) => boolean;
}

const OUTER_HIGH = (c: number) => c === 1;
const OUTER_LOW = (c: number) => c === -1;
const MIDDLE = (c: number) => c === 0;
const WIDE_HIGH = (c: number) => c >= 0;
const WIDE_LOW = (c: number) => c <= 0;
const WHOLE = () => true;

const MOVE_DEFS: Readonly<Record<string, RenderMoveDef>> = {
  U: { axis: AXIS_Y, sign: 1, inLayer: OUTER_HIGH },
  D: { axis: AXIS_Y, sign: -1, inLayer: OUTER_LOW },
  R: { axis: AXIS_X, sign: 1, inLayer: OUTER_HIGH },
  L: { axis: AXIS_X, sign: -1, inLayer: OUTER_LOW },
  F: { axis: AXIS_Z, sign: 1, inLayer: OUTER_HIGH },
  B: { axis: AXIS_Z, sign: -1, inLayer: OUTER_LOW },
  M: { axis: AXIS_X, sign: -1, inLayer: MIDDLE },
  E: { axis: AXIS_Y, sign: -1, inLayer: MIDDLE },
  S: { axis: AXIS_Z, sign: 1, inLayer: MIDDLE },
  u: { axis: AXIS_Y, sign: 1, inLayer: WIDE_HIGH },
  d: { axis: AXIS_Y, sign: -1, inLayer: WIDE_LOW },
  r: { axis: AXIS_X, sign: 1, inLayer: WIDE_HIGH },
  l: { axis: AXIS_X, sign: -1, inLayer: WIDE_LOW },
  f: { axis: AXIS_Z, sign: 1, inLayer: WIDE_HIGH },
  b: { axis: AXIS_Z, sign: -1, inLayer: WIDE_LOW },
  x: { axis: AXIS_X, sign: 1, inLayer: WHOLE },
  y: { axis: AXIS_Y, sign: 1, inLayer: WHOLE },
  z: { axis: AXIS_Z, sign: 1, inLayer: WHOLE },
};

/**
 * Every recognised token base: faces, slices (M/E/S), wides (r/l/u/d/f/b), rotations (x/y/z).
 * Matches `convert_blddb.py`'s `_MOVE_DEF`.
 */
export function moveDef(base: string): RenderMoveDef | null {
  return MOVE_DEFS[base] ?? null;
}

/** All recognised bases, in a stable order (for iteration and the self-check). */
export const ALL_BASES: readonly string[] = [...'UDRLFBMESudrlfbxyz'];

export interface MoveToken {
  readonly base: string;
  /** 1, 2 or 3 (3 = prime, i.e. one counter-clockwise quarter). */
  readonly amount: number;
}

/** Parse one notation token ("R", "U2", "M'", "x'"). Accepts ' and - as prime. */
export function parseToken(token: string): MoveToken | null {
  const base = token[0];
  if (base === undefined || moveDef(base) === null) return null;
  const rest = token.slice(1);
  if (rest === '') return { base, amount: 1 };
  if (rest === '2') return { base, amount: 2 };
  if (rest === "'" || rest === '’' || rest === '-') return { base, amount: 3 };
  return null;
}

/** The canonical spelling of a token — the inverse of `parseToken`. */
export function tokenString(token: MoveToken): string {
  return token.base + (token.amount === 2 ? '2' : token.amount === 3 ? "'" : '');
}

// MARK: - Rotations

/**
 * One clockwise integer quarter turn about `axis`, viewed from its positive end. The geometric
 * source of truth.
 */
export function rotateQuarterCW(v: Vec3, axis: Axis): Vec3 {
  switch (axis) {
    case AXIS_X: return [v[0], v[2], -v[1]];
    case AXIS_Y: return [-v[2], v[1], v[0]];
    default: return [v[1], -v[0], v[2]];
  }
}

/**
 * Continuous rotation about `axis` by `angle` radians, for interpolated turns.
 *
 * NB this is the OPPOSITE sense to `rotateQuarterCW` (`rotateQuarterCW` == `rotate(·, -90°)`),
 * which is exactly why the angle in `layerTurn` carries a leading minus. A naive `+90°`
 * convention still passes a solved-cube round trip, yet animates backwards and snaps at the
 * end — only `rotationConventionFailures`, which converges the animation onto the discrete
 * result, catches that.
 */
export function rotate(v: readonly number[], axis: Axis, angle: number): [number, number, number] {
  const c = Math.cos(angle);
  const s = Math.sin(angle);
  const [x, y, z] = [v[0]!, v[1]!, v[2]!];
  switch (axis) {
    case AXIS_X: return [x, c * y - s * z, s * y + c * z];
    case AXIS_Y: return [c * x + s * z, y, -s * x + c * z];
    default: return [c * x - s * y, s * x + c * y, z];
  }
}

// MARK: - Applying moves (discrete)

export function applyBase(state: RenderState, base: string, amount: number): RenderState {
  const def = moveDef(base);
  if (!def) return state;
  const quarters = (((def.sign * amount) % 4) + 4) % 4;
  const out = new Int8Array(STICKER_SLOTS).fill(-1);
  if (quarters === 0) { out.set(state); return out; }

  for (let slot = 0; slot < STICKER_SLOTS; slot++) {
    const face = state[slot]!;
    if (face < 0) continue;
    const p = Math.floor(slot / 6);
    let pos = posFromIndex(p);
    let normal = FACE_NORMALS[slot % 6]!.normal;
    if (def.inLayer(pos[def.axis])) {
      for (let q = 0; q < quarters; q++) {
        pos = rotateQuarterCW(pos, def.axis);
        normal = rotateQuarterCW(normal, def.axis);
      }
    }
    out[posIndex(pos) * 6 + normalIndex(normal)] = face;
  }
  return out;
}

export function applyRenderToken(state: RenderState, token: string): RenderState {
  const parsed = parseToken(token);
  if (!parsed) return state;
  return applyBase(state, parsed.base, parsed.amount);
}

export function applyRenderSequence(state: RenderState, sequence: readonly string[]): RenderState {
  return sequence.reduce(applyRenderToken, state);
}

// MARK: - Turn animation

export interface LayerTurn {
  /** Cubie positions, as `posIndex` values. */
  readonly layer: Set<number>;
  readonly axis: Axis;
  readonly angle: number;
  /**
   * Does the core turn with this layer (slices, wides and rotations do; outer face turns
   * don't)? Only the projection's hidden-face culling needs it: the core is a cell like any
   * other when deciding whether a cubie's inner face is pressed against something co-moving.
   */
  readonly turnsCore: boolean;
}

/** The cubie positions turned by `base`, as `posIndex` values. */
export function turningLayer(base: string): Set<number> {
  const def = moveDef(base);
  if (!def) return new Set();
  const out = new Set<number>();
  for (const pos of ALL_POSITIONS) if (def.inLayer(pos[def.axis])) out.add(posIndex(pos));
  return out;
}

/**
 * The layer + axis + continuous angle for `base` at animation fraction `frac` in [0, 1]. At
 * `frac = 1` this reproduces the discrete move exactly. A prime (amount 3) animates the SHORT
 * way — one counter-clockwise quarter, not 270 degrees.
 *
 * A half turn reaches the same state whichever way it spins, so the discrete result is
 * direction-agnostic; `doubleReversed` flips only the ANIMATION sense, so a `D2` the user
 * turned as `D' D'` sweeps the opposite way to one turned as `D D`. Ignored for quarters.
 */
export function layerTurn(
  base: string,
  amount: number,
  frac: number,
  doubleReversed = false,
): LayerTurn {
  const def = moveDef(base)!;
  let signedQuarter = def.sign * (amount === 3 ? -1 : amount);
  if (amount === 2 && doubleReversed) signedQuarter = -signedQuarter;
  return {
    layer: turningLayer(base),
    axis: def.axis,
    angle: (-Math.PI / 2) * signedQuarter * frac,
    turnsCore: def.inLayer(0),
  };
}

// MARK: - Orthographic projection

export interface ProjectedFace {
  /** null = bare cubie body (interior plastic). */
  readonly face: Face | null;
  /** 4 points in math coordinates (y up), centred on the origin. */
  readonly corners: readonly (readonly [number, number])[];
  /** View-space z; larger is nearer the camera. */
  readonly depth: number;
  /** Part of an in-flight layer turn, for highlighting. */
  readonly isTurning: boolean;
}

/**
 * How far a sticker floats above its cubie's surface, so the painter's sort always puts it
 * after the body quad it sits on — they would otherwise be exactly coplanar and order
 * arbitrarily.
 */
export const STICKER_LIFT = 0.003;

/**
 * The 4 corners of a cubie face in 3D. `inset` is the half-width (0.5 = the full cubie face,
 * less = a sticker); `lift` is the distance out along the normal.
 */
export function stickerCorners(
  pos: Vec3,
  normal: Vec3,
  inset: number,
  lift = 0,
): [number, number, number][] {
  const axisN = normal[0] !== 0 ? 0 : normal[1] !== 0 ? 1 : 2;
  const a1 = (axisN + 1) % 3;
  const a2 = (axisN + 2) % 3;
  const e1 = [0, 0, 0];
  const e2 = [0, 0, 0];
  e1[a1] = 1;
  e2[a2] = 1;
  const scale = 0.5 + lift;
  const center = [
    pos[0] + scale * normal[0],
    pos[1] + scale * normal[1],
    pos[2] + scale * normal[2],
  ];
  const offsets: readonly [number, number][] = [[-1, -1], [1, -1], [1, 1], [-1, 1]];
  return offsets.map(([o1, o2]) => [
    center[0]! + o1 * inset * e1[0]! + o2 * inset * e2[0]!,
    center[1]! + o1 * inset * e1[1]! + o2 * inset * e2[1]!,
    center[2]! + o1 * inset * e1[2]! + o2 * inset * e2[2]!,
  ]);
}

export interface ProjectOptions {
  /** Tilts to look down at the top. */
  elevation?: number;
  /** Spins about y — the drag axis. */
  azimuth?: number;
  turning?: readonly LayerTurn[];
  inset?: number;
  showBody?: boolean;
}

/**
 * Backface-culled, painter-sorted (far to near) faces for an orthographic view. The depth sort
 * is exact for the convex cube: disjoint sticker planes never intersect.
 *
 * With `showBody` each cubie also emits its exposed full-size faces (`face === null`), so the
 * cube renders as solid plastic rather than a shell of floating stickers — otherwise the
 * background shows through the gaps between stickers, and straight through the cube whenever a
 * turn opens it up. Faces buried against a co-moving neighbour are not emitted at all, so an
 * assembled cube costs exactly the 27 quads the visible stickers sit on.
 */
export function project(state: RenderState, options: ProjectOptions = {}): ProjectedFace[] {
  const {
    elevation = 0.6, azimuth = 0.62, turning = [], inset = 0.48, showBody = true,
  } = options;
  const eps = 0.02;
  const view = (v: readonly number[]): [number, number, number] =>
    rotate(rotate(v, AXIS_Y, azimuth), AXIS_X, elevation);

  const out: ProjectedFace[] = [];

  const emit = (
    pos: Vec3, normal: Vec3, face: Face | null, faceInset: number, lift: number,
  ): void => {
    let corners = stickerCorners(pos, normal, faceInset, lift);
    let normalD: readonly number[] = normal;
    const pi = posIndex(pos);
    const turn = turning.find((t) => t.layer.has(pi));
    if (turn) {
      corners = corners.map((c) => rotate(c, turn.axis, turn.angle));
      normalD = rotate(normalD, turn.axis, turn.angle);
    }
    const vn = view(normalD);
    if (vn[2] <= eps) return; // facing away from the camera
    const vc = corners.map(view);
    let depth = 0;
    for (const c of vc) depth += c[2];
    depth /= vc.length;
    out.push({
      face,
      corners: vc.map((c) => [c[0], c[1]] as const),
      depth,
      isTurning: turn !== undefined,
    });
  };

  if (showBody) {
    // A cubie face pressed flat against a neighbour that turns WITH it can never be seen, so
    // it is not emitted: it would be pure overdraw, and a buried quad is exactly the case
    // where sorting by centroid depth can paint over a surface sticker in front of it. Faces
    // along a turning layer's seam have no such neighbour, so they appear as the layer opens.
    const group = (p: number): number => {
      const idx = p === CORE_INDEX
        ? turning.findIndex((t) => t.turnsCore)
        : turning.findIndex((t) => t.layer.has(p));
      return idx;
    };
    for (const pos of ALL_POSITIONS) {
      const g = group(posIndex(pos));
      for (const { normal } of FACE_NORMALS) {
        const neighbour: Vec3 = [pos[0] + normal[0], pos[1] + normal[1], pos[2] + normal[2]];
        if (neighbour.some((c) => c < -1 || c > 1)) {
          emit(pos, normal, null, 0.5, 0);
          continue;
        }
        if (group(posIndex(neighbour)) === g) continue;
        emit(pos, normal, null, 0.5, 0);
      }
    }
  }

  for (let slot = 0; slot < STICKER_SLOTS; slot++) {
    const face = state[slot]!;
    if (face < 0) continue;
    emit(posFromIndex(Math.floor(slot / 6)), FACE_NORMALS[slot % 6]!.normal,
      FACES[face]!, inset, STICKER_LIFT);
  }

  return out.sort((a, b) => a.depth - b.depth);
}

// MARK: - Colors

/** The physical colour a face carries under the user's solving orientation. */
export function faceColor(face: Face, orientation: CubeOrientation): CubeColor {
  return orientation.userFaceColors[faceIndex(face)]!;
}

// MARK: - Self-check (guards the rotation-direction convention)

/**
 * Every token's continuous animation at `frac = 1` must land on the exact discrete
 * after-state. Returns human-readable failures; empty means the convention holds.
 */
export function rotationConventionFailures(): string[] {
  const failures: string[] = [];
  for (const base of ALL_BASES) {
    const def = moveDef(base);
    if (!def) continue;
    for (let amount = 1; amount <= 3; amount++) {
      const turn = layerTurn(base, amount, 1);
      const quarters = (((def.sign * amount) % 4) + 4) % 4;
      for (const pi of turn.layer) {
        const pos = posFromIndex(pi);
        const cont = rotate(pos, turn.axis, turn.angle).map(Math.round);
        let discrete = pos;
        for (let q = 0; q < quarters; q++) discrete = rotateQuarterCW(discrete, def.axis);
        if (cont[0] !== discrete[0] || cont[1] !== discrete[1] || cont[2] !== discrete[2]) {
          failures.push(
            `${base}${amount} @${pos.join(',')}: cont ${cont.join(',')} != disc ${discrete.join(',')}`);
        }
      }
    }
  }
  return failures;
}
