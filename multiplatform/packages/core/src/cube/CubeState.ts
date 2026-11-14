/**
 * Port of `BLDTrainer/Models/CubeState.swift`.
 *
 * Corner indices: URF=0, UFL=1, UBL=2, UBR=3, DFR=4, DLF=5, DBL=6, DRB=7
 * Edge indices:   UR=0, UF=1, UL=2, UB=3, DR=4, DF=5, DL=6, DB=7, FR=8, FL=9, BL=10, BR=11
 *
 * Identity (cp/ep = 0..n, co/eo = 0) is the solved cube. Kept as a plain class over
 * `number[]` rather than typed arrays: the arrays are 8/12 long, the allocation cost is
 * noise next to the solver's inner loops, and plain arrays keep structuredClone/JSON
 * round-tripping free for the Web Worker boundary.
 */

/** Face order used everywhere in this app: U=0, R=1, F=2, D=3, L=4, B=5. */
export const FACE_NAMES = ['U', 'R', 'F', 'D', 'L', 'B'] as const;
export type FaceName = (typeof FACE_NAMES)[number];

export interface MoveDef {
  cp: number[];
  co: number[];
  ep: number[];
  eo: number[];
}

/** Base move definitions, mirroring `CubeState.moves` (and the JS `Cube.moves[]` before it). */
export const MOVES: readonly MoveDef[] = [
  // U
  { cp: [3, 0, 1, 2, 4, 5, 6, 7], co: [0, 0, 0, 0, 0, 0, 0, 0],
    ep: [3, 0, 1, 2, 4, 5, 6, 7, 8, 9, 10, 11], eo: [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0] },
  // R
  { cp: [4, 1, 2, 0, 7, 5, 6, 3], co: [2, 0, 0, 1, 1, 0, 0, 2],
    ep: [8, 1, 2, 3, 11, 5, 6, 7, 4, 9, 10, 0], eo: [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0] },
  // F
  { cp: [1, 5, 2, 3, 0, 4, 6, 7], co: [1, 2, 0, 0, 2, 1, 0, 0],
    ep: [0, 9, 2, 3, 4, 8, 6, 7, 1, 5, 10, 11], eo: [0, 1, 0, 0, 0, 1, 0, 0, 1, 1, 0, 0] },
  // D
  { cp: [0, 1, 2, 3, 5, 6, 7, 4], co: [0, 0, 0, 0, 0, 0, 0, 0],
    ep: [0, 1, 2, 3, 5, 6, 7, 4, 8, 9, 10, 11], eo: [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0] },
  // L
  { cp: [0, 2, 6, 3, 4, 1, 5, 7], co: [0, 1, 2, 0, 0, 2, 1, 0],
    ep: [0, 1, 10, 3, 4, 5, 9, 7, 8, 2, 6, 11], eo: [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0] },
  // B
  { cp: [0, 1, 3, 7, 4, 5, 2, 6], co: [0, 0, 1, 2, 0, 0, 2, 1],
    ep: [0, 1, 2, 11, 4, 5, 6, 10, 8, 9, 3, 7], eo: [0, 0, 0, 1, 0, 0, 0, 1, 0, 0, 1, 1] },
];

const FACE_INDEX: Record<string, number> = { U: 0, R: 1, F: 2, D: 3, L: 4, B: 5 };

export const CORNER_FACELETS = [
  [8, 9, 20], [6, 18, 38], [0, 36, 47], [2, 45, 11],
  [29, 26, 15], [27, 44, 24], [33, 53, 42], [35, 17, 51],
];
export const EDGE_FACELETS = [
  [5, 10], [7, 19], [3, 37], [1, 46],
  [32, 16], [28, 25], [30, 43], [34, 52],
  [23, 12], [21, 41], [50, 39], [48, 14],
];
export const CENTER_FACELETS = [4, 13, 22, 31, 40, 49];
const CORNER_COLORS = [
  ['U', 'R', 'F'], ['U', 'F', 'L'], ['U', 'L', 'B'], ['U', 'B', 'R'],
  ['D', 'F', 'R'], ['D', 'L', 'F'], ['D', 'B', 'L'], ['D', 'R', 'B'],
];
const EDGE_COLORS = [
  ['U', 'R'], ['U', 'F'], ['U', 'L'], ['U', 'B'],
  ['D', 'R'], ['D', 'F'], ['D', 'L'], ['D', 'B'],
  ['F', 'R'], ['F', 'L'], ['B', 'L'], ['B', 'R'],
];
const CENTER_COLORS = ['U', 'R', 'F', 'D', 'L', 'B'];

export class CubeState {
  cp: number[];
  co: number[];
  ep: number[];
  eo: number[];

  constructor(cp?: number[], co?: number[], ep?: number[], eo?: number[]) {
    this.cp = cp ?? [0, 1, 2, 3, 4, 5, 6, 7];
    this.co = co ?? [0, 0, 0, 0, 0, 0, 0, 0];
    this.ep = ep ?? [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11];
    this.eo = eo ?? [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0];
  }

  static solved(): CubeState {
    return new CubeState();
  }

  clone(): CubeState {
    return new CubeState(this.cp.slice(), this.co.slice(), this.ep.slice(), this.eo.slice());
  }

  equals(other: CubeState): boolean {
    for (let i = 0; i < 8; i++) if (this.cp[i] !== other.cp[i] || this.co[i] !== other.co[i]) return false;
    for (let i = 0; i < 12; i++) if (this.ep[i] !== other.ep[i] || this.eo[i] !== other.eo[i]) return false;
    return true;
  }

  get isSolved(): boolean {
    for (let i = 0; i < 8; i++) if (this.cp[i] !== i || this.co[i] !== 0) return false;
    for (let i = 0; i < 12; i++) if (this.ep[i] !== i || this.eo[i] !== 0) return false;
    return true;
  }

  /**
   * A stable string identity for this state — the key `AlgDatabase`/`UserAlgStore` file cases
   * under. Deliberately independent of lettering and buffers, so a scheme edit migrates nothing.
   */
  get key(): string {
    return `${this.cp.join('')}|${this.co.join('')}|${this.ep.join('')}|${this.eo.join('')}`;
  }

  /** 54-character URFDLB facelet string, matching Swift `asString()`. Drives the cube-net view. */
  asString(): string {
    const result: string[] = new Array(54).fill('');
    for (let i = 0; i < 6; i++) result[CENTER_FACELETS[i]] = CENTER_COLORS[i];
    for (let i = 0; i < 8; i++) {
      const corner = this.cp[i];
      const ori = this.co[i];
      for (let n = 0; n < 3; n++) result[CORNER_FACELETS[i][(n + ori) % 3]] = CORNER_COLORS[corner][n];
    }
    for (let i = 0; i < 12; i++) {
      const edge = this.ep[i];
      const ori = this.eo[i];
      for (let n = 0; n < 2; n++) result[EDGE_FACELETS[i][(n + ori) % 2]] = EDGE_COLORS[edge][n];
    }
    return result.join('');
  }

  /** Apply a face move: face 0=U..5=B, power 0=once, 1=double, 2=inverse. Mutates in place. */
  applyMove(face: number, power: number): void {
    const m = MOVES[face];
    if (!m) return;
    const times = power === 1 ? 2 : power === 2 ? 3 : 1;
    for (let t = 0; t < times; t++) this.applyBaseMove(m);
  }

  private applyBaseMove(m: MoveDef): void {
    const { cp, co, ep, eo } = this;
    const newCp = new Array<number>(8);
    const newCo = new Array<number>(8);
    const newEp = new Array<number>(12);
    const newEo = new Array<number>(12);
    for (let to = 0; to < 8; to++) {
      const from = m.cp[to];
      newCp[to] = cp[from];
      newCo[to] = (co[from] + m.co[to]) % 3;
    }
    for (let to = 0; to < 12; to++) {
      const from = m.ep[to];
      newEp[to] = ep[from];
      newEo[to] = (eo[from] + m.eo[to]) % 2;
    }
    this.cp = newCp;
    this.co = newCo;
    this.ep = newEp;
    this.eo = newEo;
  }

  /** Apply a move string like "R", "U'", "F2". Unknown tokens are ignored, as in Swift. */
  applyMoveString(move: string): void {
    if (!move) return;
    const face = FACE_INDEX[move[0]];
    if (face === undefined) return;
    const suffix = move.slice(1);
    const power = suffix === '2' ? 1 : suffix === "'" ? 2 : 0;
    this.applyMove(face, power);
  }

  /** Apply a space-separated algorithm string. */
  applyAlgorithm(alg: string): void {
    for (const token of alg.split(' ')) if (token) this.applyMoveString(token);
  }

  /** The group product: the state reached by executing `this`, then `other`. */
  applying(other: CubeState): CubeState {
    const out = new CubeState();
    for (let i = 0; i < 8; i++) {
      out.cp[i] = this.cp[other.cp[i]];
      out.co[i] = (this.co[other.cp[i]] + other.co[i]) % 3;
    }
    for (let i = 0; i < 12; i++) {
      out.ep[i] = this.ep[other.ep[i]];
      out.eo[i] = (this.eo[other.ep[i]] + other.eo[i]) % 2;
    }
    return out;
  }

  /** The inverse state: `s.applying(s.inverse)` is solved. */
  get inverse(): CubeState {
    const inv = new CubeState();
    for (let i = 0; i < 8; i++) {
      inv.cp[this.cp[i]] = i;
      inv.co[this.cp[i]] = (3 - this.co[i]) % 3;
    }
    for (let i = 0; i < 12; i++) {
      inv.ep[this.ep[i]] = i;
      inv.eo[this.ep[i]] = (2 - this.eo[i]) % 2;
    }
    return inv;
  }

  /**
   * True when the cube is exactly one face turn from solved — the classic +2 case.
   * All 6 faces x 3 powers, not just the quarter turns.
   */
  get isOffByOneFaceTurn(): boolean {
    if (this.isSolved) return false;
    for (let face = 0; face < 6; face++) {
      for (let power = 0; power < 3; power++) {
        const candidate = this.clone();
        candidate.applyMove(face, power);
        if (candidate.isSolved) return true;
      }
    }
    return false;
  }

  // MARK: BLD helpers

  get edgeCycleIndices(): number[] { return indices(12, (i) => this.ep[i] !== i); }
  get edgeTwistIndices(): number[] { return indices(12, (i) => this.ep[i] === i && this.eo[i] !== 0); }
  get cornerCycleIndices(): number[] { return indices(8, (i) => this.cp[i] !== i); }
  get cornerTwistIndices(): number[] { return indices(8, (i) => this.cp[i] === i && this.co[i] !== 0); }

  /** [edgeCycle, edgeTwist, cornerCycle, cornerTwist] counts. */
  get diffCounts(): [number, number, number, number] {
    return [
      this.edgeCycleIndices.length,
      this.edgeTwistIndices.length,
      this.cornerCycleIndices.length,
      this.cornerTwistIndices.length,
    ];
  }

  static fromAlgorithm(alg: string): CubeState {
    const s = new CubeState();
    s.applyAlgorithm(alg);
    return s;
  }
}

function indices(n: number, pred: (i: number) => boolean): number[] {
  const out: number[] = [];
  for (let i = 0; i < n; i++) if (pred(i)) out.push(i);
  return out;
}
