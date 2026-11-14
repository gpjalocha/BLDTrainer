/**
 * Test scaffolding for the driver suites — the TS counterpart of
 * `BLDTrainerTests/MockCubeDriverDelegate.swift` and `TestHelpers.swift`.
 *
 * A Moyu key is derivable from a MAC alone, so a plaintext packet can be encrypted with the
 * very key the driver derives. That is what makes these tests hardware-free.
 */

import { MoyuCipher } from '../src/crypto/moyuCipher';
import type { CubeDriverDelegate, DriverContext } from '../src/drivers/types';
import type { DiscoveredDevice } from '../src/transport';

/** Write `value` into `bytes` at bit `start`, `count` bits wide, MSB first. Inverse of extractBits. */
export function setBits(bytes: number[], start: number, count: number, value: number): void {
  for (let i = 0; i < count; i++) {
    const bit = start + i;
    const byteIndex = bit >> 3;
    const bitIndex = 7 - (bit & 7);
    const on = (value >> (count - 1 - i)) & 1;
    if (byteIndex >= bytes.length) continue;
    if (on) bytes[byteIndex] |= 1 << bitIndex;
    else bytes[byteIndex] &= ~(1 << bitIndex) & 0xff;
  }
}

export const PACKET_LENGTH = 20;

function blank(): number[] {
  return new Array(PACKET_LENGTH).fill(0);
}

/** Type 165. `slots[0]` is the most recent move; values >= 12 mark an invalid slot. */
export function movePacket(moveCnt: number, slots: number[]): number[] {
  const bytes = blank();
  setBits(bytes, 0, 8, 165);
  setBits(bytes, 88, 8, moveCnt & 0xff);
  for (let i = 0; i < 5; i++) setBits(bytes, 96 + i * 5, 5, slots[i] ?? 0);
  return bytes;
}

/** 8 of each face value 0-5, in cstimer's FBUDLR order — a state the facelet oracle accepts. */
export const SOLVED_FACELETS: number[] = Array.from({ length: 48 }, (_, i) => Math.floor(i / 8));

/**
 * Type 163. Facelets default to all-zero, which is deliberately NOT a valid cube: baseline-path
 * tests must be able to use a status packet without tripping the facelet oracle.
 */
export function statusPacket(options: { facelets?: number[]; moveCnt?: number } = {}): number[] {
  const bytes = blank();
  setBits(bytes, 0, 8, 163);
  const facelets = options.facelets ?? new Array(48).fill(0);
  for (let i = 0; i < 48; i++) setBits(bytes, 8 + i * 3, 3, facelets[i]);
  setBits(bytes, 152, 8, (options.moveCnt ?? 0) & 0xff);
  return bytes;
}

/** Type 161, carrying an 8-character name. */
export function infoPacket(name: string): number[] {
  const bytes = blank();
  setBits(bytes, 0, 8, 161);
  for (let i = 0; i < 8; i++) setBits(bytes, 8 + i * 8, 8, name.charCodeAt(i) & 0xff);
  return bytes;
}

/** Type 164, carrying a battery percentage. */
export function batteryPacket(level: number): number[] {
  const bytes = blank();
  setBits(bytes, 0, 8, 164);
  setBits(bytes, 8, 8, level & 0xff);
  return bytes;
}

/** Encrypt a plaintext packet with the key the given MAC derives — what the cube would send. */
export function encryptFor(mac: string, plain: number[]): Uint8Array {
  const cipher = MoyuCipher.fromMAC(mac);
  if (!cipher) throw new Error(`bad MAC ${mac}`);
  const out = cipher.encrypt(plain);
  if (!out) throw new Error('encrypt failed');
  return out;
}

/** Deterministic pseudo-random bytes, so a "noise" run is reproducible across machines. */
export function noisePacket(seed: number): Uint8Array {
  let x = (seed * 2654435761) >>> 0;
  const out = new Uint8Array(PACKET_LENGTH);
  for (let i = 0; i < PACKET_LENGTH; i++) {
    x ^= x << 13; x >>>= 0;
    x ^= x >>> 17;
    x ^= x << 5; x >>>= 0;
    out[i] = x & 0xff;
  }
  return out;
}

export interface WriteRecord {
  service: string;
  characteristic: string;
  value: Uint8Array;
  withResponse: boolean;
}

/** Records every delegate callback, mirroring `MockCubeDriverDelegate`. */
export class MockDelegate implements CubeDriverDelegate {
  moves: number[][] = [];
  batteries: number[] = [];
  gyroStates: boolean[] = [];
  gyroPrompts = 0;
  manualMACRequests: Array<string | null> = [];
  confirmedMACs: string[] = [];
  stateResets = 0;
  logs: string[] = [];
  verboseLogging = false;

  didDecodeMoves(wcaIndices: number[]): void { this.moves.push(wcaIndices); }
  didUpdateBattery(level: number): void { this.batteries.push(level); }
  didUpdateGyroEnabled(enabled: boolean): void { this.gyroStates.push(enabled); }
  requestsGyroDisablePrompt(): void { this.gyroPrompts += 1; }
  needsManualMAC(suggested: string | null): void { this.manualMACRequests.push(suggested); }
  didConfirmMAC(mac: string): void { this.confirmedMACs.push(mac); }
  requestsStateReset(): void { this.stateResets += 1; }
  log(message: string): void { this.logs.push(message); }

  /** All decoded moves flattened, in arrival order. */
  get flatMoves(): number[] { return this.moves.flat(); }
}

/** A DriverContext that records writes instead of putting them on a wire. */
export class MockContext implements DriverContext {
  writes: WriteRecord[] = [];
  notificationHandler: ((value: Uint8Array) => void) | null = null;

  constructor(
    public device: DiscoveredDevice,
    public platformMAC: string | null = null,
  ) {}

  async subscribe(_s: string, _c: string, handler: (value: Uint8Array) => void): Promise<void> {
    this.notificationHandler = handler;
  }

  async write(service: string, characteristic: string, value: Uint8Array, withResponse: boolean): Promise<void> {
    this.writes.push({ service, characteristic, value, withResponse });
  }

  async read(): Promise<Uint8Array> {
    return new Uint8Array();
  }
}

export function makeDevice(overrides: Partial<DiscoveredDevice> = {}): DiscoveredDevice {
  return { id: 'device-1', name: 'WCU_MY32_1FB0', mac: null, ...overrides };
}
