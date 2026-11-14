/**
 * Port of `BLDTrainer/Services/CubeDrivers/GiikerCubeDriver.swift` — Giiker / Xiaomi Mi Smart
 * Magic Cube.
 *
 * This protocol has NO move counter. What every notification does carry is the ENTIRE absolute
 * cube state alongside a 4-move history, and that state is the reconciliation mechanism: the
 * driver keeps its own ledger of the physical cube in the hardware's frame and emits the
 * SHORTEST SUFFIX of the history that carries the ledger to the reported state.
 *
 * So k=0 is a repeat notification (no phantom move), k=1 the normal case, and k>1 recovers
 * notifications that never arrived. Reading only the newest entry — cstimer's approach, since it
 * drives everything off the absolute state and never needs a move stream — silently dropped
 * moves on fast turning, which for a BLD timer is a wrong reconstruction rather than a visible
 * failure.
 *
 * If the state cannot be decoded, or no suffix reconciles, the driver emits the newest entry and
 * re-anchors. That fallback is deliberate insurance: this is NOT verified against real hardware,
 * so a misread of the state layout degrades to the old behaviour rather than to a mute cube.
 */

import { CubeState } from '@bld/core';
import type { TransportService } from '../transport';
import { uuidsEqual } from '../transport';
import type {
  CubeDriver, CubeDriverDelegate, CubeDriverDescriptor, DriverContext,
} from './types';

const SERVICE_UUID_DATA = '0000aadb-0000-1000-8000-00805f9b34fb';
const CHAR_UUID_DATA = '0000aadc-0000-1000-8000-00805f9b34fb';

const SERVICE_UUID_RW = '0000aaaa-0000-1000-8000-00805f9b34fb';
const CHAR_UUID_READ = '0000aaab-0000-1000-8000-00805f9b34fb';
const CHAR_UUID_WRITE = '0000aaac-0000-1000-8000-00805f9b34fb';

const OPCODE_BATTERY = 0xb5;

/** De-obfuscation table, used only when the packet's byte 18 is 0xa7 (cstimer's `toHexVal`). */
const OBFUSCATION_KEY = [
  176, 81, 104, 224, 86, 137, 237, 119, 38, 26, 193, 161, 210, 126, 150, 81, 93, 13, 236, 249,
  89, 235, 88, 24, 113, 81, 214, 131, 130, 199, 2, 169, 39, 165, 171, 41,
] as const;

/**
 * Giiker's move-history byte order is "BDLURF" — distinct from the "URFDLB" every other driver
 * uses — so this maps straight to the canonical FBUDLR pair order instead of going through
 * `wcaIndexForAxis`.
 */
const BDLURF_TO_FBUDLR_PAIR = [1, 3, 4, 2, 5, 0] as const;

/**
 * wcaIndex -> move string in the HARDWARE's frame, for advancing the ledger. The user-orientation
 * remap is the connection's job, so the ledger and the packet stay in one frame.
 */
const WCA_MOVE_STRINGS = ['F', "F'", 'B', "B'", 'U', "U'", 'D', "D'", 'L', "L'", 'R', "R'"] as const;

/** Corner-orientation sign per position: half the corners report their twist inverted. */
const CO_MASK = [-1, 1, -1, 1, 1, -1, 1, -1] as const;

/** One history entry -> wcaIndex list. Empty for an invalid face or a no-direction code. */
export function decodeHistoryEntry(face: number, direction: number): number[] {
  if (face < 1 || face > 6) return [];
  const pair = BDLURF_TO_FBUDLR_PAIR[face - 1]!;
  switch ((direction - 1) % 7) {
    case 0: return [pair * 2];                 // CW
    case 1: return [pair * 2, pair * 2];       // double — wcaIndex has no half-turn slot
    case 2: return [pair * 2 + 1];             // CCW
    default: return [];
  }
}

/**
 * The absolute cube state carried by every packet, in the hardware's own frame.
 *
 * Layout: nibbles 0-7 corner permutation (1-based), 8-15 corner orientation (signed per
 * `CO_MASK`), 16-27 edge permutation (1-based), 28-30 the 12 eo bits MSB-first. cstimer's
 * `CubieCube.ca[i]` means "the cubie at position i", which is exactly `CubeState.cp[i]` — same
 * Kociemba convention, no remapping.
 *
 * Null on anything malformed, so a bad packet re-anchors rather than corrupting the ledger.
 */
export function decodeGiikerState(nibbles: readonly number[]): CubeState | null {
  if (nibbles.length < 31) return null;
  const state = new CubeState();
  const seenCorners = new Set<number>();
  const seenEdges = new Set<number>();

  for (let i = 0; i < 8; i++) {
    const piece = nibbles[i]! - 1;
    if (piece < 0 || piece > 7 || seenCorners.has(piece)) return null;
    seenCorners.add(piece);
    state.cp[i] = piece;
    const twist = nibbles[i + 8]!;
    if (twist < 0 || twist > 2) return null;
    state.co[i] = ((((3 + twist * CO_MASK[i]!) % 3) + 3) % 3);
  }
  for (let i = 0; i < 12; i++) {
    const piece = nibbles[i + 16]! - 1;
    if (piece < 0 || piece > 11 || seenEdges.has(piece)) return null;
    seenEdges.add(piece);
    state.ep[i] = piece;
    // 4 bits per nibble, MSB first.
    state.eo[i] = (nibbles[28 + Math.floor(i / 4)]! >> (3 - (i % 4))) & 1;
  }
  return state;
}

export class GiikerCubeDriver implements CubeDriver {
  readonly supportsGyro = false;
  readonly usesManualMAC = false;

  private context: DriverContext | null = null;
  private delegate: CubeDriverDelegate | null = null;

  /**
   * The ledger of the physical cube in the hardware's frame, advanced by every move emitted.
   * Null until the first packet anchors it. Deliberately NOT reset by a state reset — that
   * re-anchors the APP's state, while this tracks the physical cube.
   */
  private hwState: CubeState | null = null;

  attach(context: DriverContext, delegate: CubeDriverDelegate): void {
    this.context = context;
    this.delegate = delegate;
  }

  setDeviceName(): void {}
  setAdvertisementManufacturerData(): void {}
  setStoredMAC(): void {}
  provideManualMAC(): void {}
  setGyroscopeEnabled(): void {}

  async start(services: TransportService[]): Promise<void> {
    if (!services.some((s) => uuidsEqual(s.uuid, SERVICE_UUID_DATA))) {
      this.delegate?.log('⚠️ Giiker: data service not found');
      return;
    }
    await this.context?.subscribe(SERVICE_UUID_DATA, CHAR_UUID_DATA, (v) => this.parsePacket(v));
    this.delegate?.log('Giiker: subscribed to data notifications');
  }

  /** Battery is a one-shot write + listen on a separate service, not part of move packets. */
  requestBattery(): void {
    void (async () => {
      try {
        await this.context?.subscribe(SERVICE_UUID_RW, CHAR_UUID_READ, (v) => {
          if (v.length > 1) this.delegate?.didUpdateBattery(v[1]!);
        });
        await this.context?.write(
          SERVICE_UUID_RW, CHAR_UUID_WRITE, new Uint8Array([OPCODE_BATTERY]), true);
      } catch (e) {
        this.delegate?.log(`⚠️ Giiker: battery request failed: ${String(e)}`);
      }
    })();
  }

  private toNibbles(rawIn: readonly number[]): number[] {
    let raw = rawIn.slice();
    if (raw.length > 18 && raw[18] === 0xa7) {
      const k1 = (raw[19]! >> 4) & 0xf;
      const k2 = raw[19]! & 0xf;
      for (let i = 0; i < 18; i++) {
        raw[i] = raw[i]! + OBFUSCATION_KEY[i + k1]! + OBFUSCATION_KEY[i + k2]!;
      }
      raw = raw.slice(0, 18);
    }
    const nibbles: number[] = [];
    for (const byte of raw) {
      nibbles.push((byte >> 4) & 0xf, byte & 0xf);
    }
    return nibbles;
  }

  parsePacket(rawIn: Uint8Array | number[]): void {
    const raw = Array.from(rawIn);
    if (raw.length < 20) return;
    const nibbles = this.toNibbles(raw);
    // The history lives at nibbles[32...]; the de-obfuscated path leaves only 36 nibbles, i.e.
    // 2 entries. That truncation mirrors cstimer exactly — it is not introduced here.
    if (nibbles.length < 34) return;
    const historyCount = Math.min(4, Math.floor((nibbles.length - 32) / 2));
    // Newest first, matching cstimer's `prevMoves`. Each entry is that turn's wcaIndex list —
    // a half turn is two.
    const history: number[][] = [];
    for (let i = 0; i < historyCount; i++) {
      history.push(decodeHistoryEntry(nibbles[32 + i * 2]!, nibbles[33 + i * 2]!));
    }

    const reported = decodeGiikerState(nibbles);
    if (!reported) {
      this.delegate?.log('⚠️ Giiker: undecodable cube state, falling back to newest history move');
      this.emitNewestOnly(history);
      this.hwState = null; // re-anchor from the next decodable packet
      return;
    }

    // The first packet establishes the baseline: the cube may already be scrambled, and the
    // moves that got it there are not ours to report.
    if (!this.hwState) {
      this.hwState = reported;
      this.delegate?.log('Giiker: anchored cube state baseline');
      return;
    }

    for (let k = 0; k <= historyCount; k++) {
      // Oldest first.
      const recovered = history.slice(0, k).reverse().flat();
      const candidate = this.hwState.clone();
      for (const wcaIndex of recovered) candidate.applyMoveString(WCA_MOVE_STRINGS[wcaIndex]!);
      if (!candidate.equals(reported)) continue;
      this.hwState = reported;
      if (k > 1) this.delegate?.log(`Giiker: recovered ${k - 1} missed move(s) from history`);
      if (recovered.length) this.delegate?.didDecodeMoves(recovered);
      return;
    }

    // More than `historyCount` moves lost, or the cube was turned while nobody was listening.
    this.delegate?.log('⚠️ Giiker: state does not match any history suffix — re-anchoring '
      + `(more than ${historyCount} moves missed?)`);
    this.emitNewestOnly(history);
    this.hwState = reported;
  }

  private emitNewestOnly(history: readonly number[][]): void {
    const newest = history[0];
    if (newest && newest.length) this.delegate?.didDecodeMoves(newest.slice());
  }

  clear(): void {
    this.context = null;
    this.delegate = null;
    // The next connection re-anchors from its own first packet — the physical cube may have
    // been turned while disconnected.
    this.hwState = null;
  }
}

export const giikerDescriptor: CubeDriverDescriptor = {
  id: 'giiker',
  namePrefixes: ['Gi', 'Mi Smart Magic Cube', 'Hi-'],
  serviceUUIDs: [SERVICE_UUID_DATA, SERVICE_UUID_RW],
  manufacturerCompanyIds: [],
  create: () => new GiikerCubeDriver(),
};
