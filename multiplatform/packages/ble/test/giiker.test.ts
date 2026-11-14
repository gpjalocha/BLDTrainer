/**
 * Port of `BLDTrainerTests/GiikerCubeDriverTests.swift`.
 *
 * Giiker has no move counter, so its dropped-move recovery runs entirely off the absolute cube
 * state in every packet. There is no hardware to capture from, but the layout is fully specified,
 * so these SYNTHESISE packets from a `CubeState` plus a move history and drive the real
 * `parsePacket`. That exercises the whole reconciliation path.
 *
 * What this cannot prove is that a real Giiker lays its nibbles out the way `decodeGiikerState`
 * reads them — encoder and decoder share that assumption. It proves the machinery around it, and
 * the driver falls back to newest-move-only if a real cube disagrees.
 */

import { beforeEach, describe, expect, it } from 'vitest';
import { CubeState } from '@bld/core';
import { GiikerCubeDriver, decodeGiikerState, decodeHistoryEntry } from '../src/drivers/giiker';
import type { CubeDriverDelegate } from '../src/drivers/types';

class Recorder implements CubeDriverDelegate {
  allMoves: number[] = [];
  battery: number[] = [];
  logs: string[] = [];
  readonly verboseLogging = false;
  didDecodeMoves(w: number[]): void { this.allMoves.push(...w); }
  didUpdateBattery(l: number): void { this.battery.push(l); }
  didUpdateGyroEnabled(): void {}
  requestsGyroDisablePrompt(): void {}
  needsManualMAC(): void {}
  didConfirmMAC(): void {}
  requestsStateReset(): void {}
  log(m: string): void { this.logs.push(m); }
}

/** Face order in the history nibbles is "BDLURF" (1-based). */
const BDLURF = ['B', 'D', 'L', 'U', 'R', 'F'];
const CO_MASK = [-1, 1, -1, 1, 1, -1, 1, -1];

function stateOf(alg: string): CubeState {
  const s = new CubeState();
  for (const m of alg.split(' ').filter(Boolean)) s.applyMoveString(m);
  return s;
}

/** Builds the 20 raw bytes for one notification: absolute state plus history, newest first. */
function packet(state: CubeState, history: readonly string[]): number[] {
  const nibbles = new Array<number>(40).fill(0);
  for (let i = 0; i < 8; i++) {
    nibbles[i] = state.cp[i]! + 1;
    // Inverse of the driver's decode: twist * coMask[i] === co[i] (mod 3).
    for (let t = 0; t <= 2; t++) {
      if (((((3 + t * CO_MASK[i]!) % 3) + 3) % 3) === state.co[i]) { nibbles[i + 8] = t; break; }
    }
  }
  for (let i = 0; i < 12; i++) {
    nibbles[i + 16] = state.ep[i]! + 1;
    if (state.eo[i] === 1) {
      const n = 28 + Math.floor(i / 4);
      nibbles[n] = nibbles[n]! | (1 << (3 - (i % 4)));
    }
  }
  history.slice(0, 4).forEach((move, k) => {
    const face = move[0]!;
    nibbles[32 + k * 2] = BDLURF.indexOf(face) + 1;
    const suffix = move.slice(1);
    nibbles[33 + k * 2] = suffix === '2' ? 2 : suffix === "'" ? 3 : 1;
  });
  // Two nibbles per byte, high first. Byte 18 must not be 0xa7 or the de-obfuscation path
  // triggers; a valid history nibble is 1..6, so 0xa7 can never occur there.
  return Array.from({ length: 20 }, (_, i) => (nibbles[i * 2]! << 4) | nibbles[i * 2 + 1]!);
}

function toNibbles(bytes: readonly number[]): number[] {
  return bytes.flatMap((b) => [(b >> 4) & 0xf, b & 0xf]);
}

/** wcaIndex list for a move string, in the driver's F,B,U,D,L,R pair order. */
function wca(moves: string): number[] {
  const pair: Record<string, number> = { F: 0, B: 1, U: 2, D: 3, L: 4, R: 5 };
  return moves.split(' ').filter(Boolean).flatMap((token) => {
    const p = pair[token[0]!]!;
    if (token.endsWith('2')) return [p * 2, p * 2];
    return [p * 2 + (token.endsWith("'") ? 1 : 0)];
  });
}

describe('Giiker', () => {
  let driver: GiikerCubeDriver;
  let delegate: Recorder;

  beforeEach(() => {
    driver = new GiikerCubeDriver();
    delegate = new Recorder();
    driver.attach({
      device: { id: 'x', name: 'Gi-test', manufacturerData: undefined, mac: null },
      platformMAC: null,
      subscribe: async () => {},
      write: async () => {},
      read: async () => new Uint8Array(),
    }, delegate);
  });

  /** The recorder only appends, so "what happened next" means a fresh one. */
  const resetRecorder = () => {
    delegate = new Recorder();
    driver.attach({
      device: { id: 'x', name: 'Gi-test', manufacturerData: undefined, mac: null },
      platformMAC: null,
      subscribe: async () => {},
      write: async () => {},
      read: async () => new Uint8Array(),
    }, delegate);
  };

  describe('layout', () => {
    it('round-trips a state through the nibble layout', () => {
      // If this fails every other test here is vacuous.
      for (const alg of ['', 'R', "R U R' U'", "F R U' B2 L D' R2"]) {
        const s = stateOf(alg);
        const decoded = decodeGiikerState(toNibbles(packet(s, [])));
        expect(decoded, `round trip for '${alg}'`).not.toBeNull();
        expect(decoded!.equals(s), `round trip for '${alg}'`).toBe(true);
      }
    });

    it('rejects a malformed state rather than decoding it wrong', () => {
      let nibbles = toNibbles(packet(new CubeState(), []));
      nibbles[0] = 0; // corner index 0 is invalid — the permutation is 1-based
      expect(decodeGiikerState(nibbles)).toBeNull();

      nibbles = toNibbles(packet(new CubeState(), []));
      nibbles[1] = nibbles[0]!; // duplicate corner — not a permutation
      expect(decodeGiikerState(nibbles)).toBeNull();

      expect(decodeGiikerState([1, 2, 3])).toBeNull();
    });

    it('decodes a history entry face and direction', () => {
      // Face nibble 5 = "R" in BDLURF order; direction 1/2/3 = CW/double/CCW.
      expect(decodeHistoryEntry(5, 1)).toEqual(wca('R'));
      expect(decodeHistoryEntry(5, 2)).toEqual(wca('R2'));
      expect(decodeHistoryEntry(5, 3)).toEqual(wca("R'"));
      expect(decodeHistoryEntry(0, 1)).toEqual([]);
      expect(decodeHistoryEntry(7, 1)).toEqual([]);
    });
  });

  describe('reconciliation', () => {
    it('anchors on the first packet and emits nothing', () => {
      // The cube may already be scrambled when we connect; those turns are not ours to report.
      driver.parsePacket(packet(stateOf('R U'), ['U', 'R']));
      expect(delegate.allMoves).toEqual([]);
    });

    it('emits a single move', () => {
      driver.parsePacket(packet(new CubeState(), []));
      driver.parsePacket(packet(stateOf('R'), ['R']));
      expect(delegate.allMoves).toEqual(wca('R'));
    });

    it('emits a half turn as two quarter turns', () => {
      driver.parsePacket(packet(new CubeState(), []));
      driver.parsePacket(packet(stateOf('R2'), ['R2']));
      expect(delegate.allMoves).toEqual(wca('R2'));
    });

    it('recovers a dropped notification', () => {
      // The whole point: the state only reconciles after replaying BOTH moves.
      driver.parsePacket(packet(new CubeState(), []));
      driver.parsePacket(packet(stateOf('R U'), ['U', 'R']));
      expect(delegate.allMoves, 'both moves, oldest first').toEqual(wca('R U'));
    });

    it('recovers three dropped notifications', () => {
      driver.parsePacket(packet(new CubeState(), []));
      driver.parsePacket(packet(stateOf("R U F' L"), ['L', "F'", 'U', 'R']));
      expect(delegate.allMoves).toEqual(wca("R U F' L"));
    });

    it('emits nothing for a repeated notification', () => {
      // The old behaviour emitted the newest entry unconditionally, turning one turn into two.
      driver.parsePacket(packet(new CubeState(), []));
      driver.parsePacket(packet(stateOf('R'), ['R']));
      resetRecorder();
      driver.parsePacket(packet(stateOf('R'), ['R']));
      expect(delegate.allMoves).toEqual([]);
    });

    it('takes the shortest reconciling suffix', () => {
      driver.parsePacket(packet(new CubeState(), []));
      // The history still carries older moves, but only "R" is new.
      driver.parsePacket(packet(stateOf('R'), ['R', 'U', 'F', 'L']));
      expect(delegate.allMoves).toEqual(wca('R'));
    });

    it('falls back to the newest move and re-anchors when more than the history is lost', () => {
      driver.parsePacket(packet(new CubeState(), []));
      driver.parsePacket(packet(stateOf("R U F' L D B"), ['B', 'D', 'L', "F'"]));
      expect(delegate.allMoves, 'newest move only').toEqual(wca('B'));

      // Re-anchored: the next single move reconciles normally again.
      resetRecorder();
      driver.parsePacket(packet(stateOf("R U F' L D B R"), ['R', 'B', 'D', 'L']));
      expect(delegate.allMoves).toEqual(wca('R'));
    });

    it('resets the baseline on clear', () => {
      // A disconnect drops the ledger — the cube can be turned while away.
      driver.parsePacket(packet(new CubeState(), []));
      driver.clear();
      resetRecorder();
      driver.parsePacket(packet(stateOf('R U'), ['U', 'R']));
      expect(delegate.allMoves, 'the first packet after clear re-anchors').toEqual([]);
    });
  });
});
