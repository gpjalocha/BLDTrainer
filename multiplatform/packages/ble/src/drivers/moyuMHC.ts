/**
 * Port of `BLDTrainer/Services/CubeDrivers/MoyuMHCCubeDriver.swift` — the OLDER Moyu Weilong AI
 * ("MHC"-prefixed name, not the v10; see `moyu.ts` for that).
 *
 * Unlike every other supported cube this hardware does not report discrete quarter turns. It
 * streams a continuous rotation angle (0-8) per face, and a move is inferred only when that
 * angle crosses the 4/5 boundary — the half-turn point. Ported exactly from cstimer's threshold
 * logic; getting that boundary wrong produces phantom or missing moves rather than a visible
 * failure.
 *
 * No encryption, and no real battery report on this hardware.
 *
 * NOT verified against real hardware — and carrying a KNOWN GAP inherited from the Swift driver:
 * the CCW branch needs `curRot < prevRot`, but `dir` is read from an unsigned byte and so is
 * never negative, making that branch unreachable. The angle delta is probably SIGNED on the
 * wire. Left as transcribed rather than guessed at, and pinned by a test in
 * `test/simpleDrivers.test.ts` so a fix is a visible change.
 */

import type { TransportService } from '../transport';
import { uuidsEqual } from '../transport';
import {
  wcaIndexForAxis,
  type CubeDriver, type CubeDriverDelegate, type CubeDriverDescriptor, type DriverContext,
} from './types';

const SERVICE_UUID = '00001000-0000-1000-8000-00805f9b34fb';
const TURN_UUID = '00001003-0000-1000-8000-00805f9b34fb';

/** Hardware face byte (0-5) -> "URFDLB" axis index, per cstimer's `[3,4,5,1,2,0][face]`. */
const FACE_TO_AXIS = [3, 4, 5, 1, 2, 0] as const;

export class MoyuMHCCubeDriver implements CubeDriver {
  readonly supportsGyro = false;
  readonly usesManualMAC = false;

  private context: DriverContext | null = null;
  private delegate: CubeDriverDelegate | null = null;

  /** Rolling rotation position (0-8) per face, mod 9 — cstimer's `faceStatus`. */
  private faceStatus = [0, 0, 0, 0, 0, 0];

  attach(context: DriverContext, delegate: CubeDriverDelegate): void {
    this.context = context;
    this.delegate = delegate;
  }

  setDeviceName(): void {}
  setAdvertisementManufacturerData(): void {}
  setStoredMAC(): void {}
  provideManualMAC(): void {}
  setGyroscopeEnabled(): void {}

  /** No real battery report on this hardware (cstimer's own implementation is a no-op too). */
  requestBattery(): void {}

  async start(services: TransportService[]): Promise<void> {
    if (!services.some((s) => uuidsEqual(s.uuid, SERVICE_UUID))) {
      this.delegate?.log('⚠️ Moyu MHC: service not found');
      return;
    }
    // The read/gyro characteristics exist but cstimer never parses them beyond logging, so
    // nothing actionable comes from subscribing to them.
    await this.context?.subscribe(SERVICE_UUID, TURN_UUID, (v) => this.parsePacket(v));
    this.delegate?.log('Moyu MHC: subscribed to turn notifications');
  }

  parsePacket(raw: Uint8Array | number[]): void {
    const bytes = Array.from(raw);
    if (!bytes.length) return;
    const moveCount = bytes[0]!;
    if (bytes.length < 1 + moveCount * 6) return;

    const wcaIndices: number[] = [];
    for (let i = 0; i < moveCount; i++) {
      const offset = 1 + i * 6;
      const face = bytes[offset + 4]!;
      if (face < 0 || face >= 6) continue;
      const dir = Math.round(bytes[offset + 5]! / 36);

      const prevRot = this.faceStatus[face]!;
      const curRot = prevRot + dir;
      this.faceStatus[face] = ((curRot % 9) + 9) % 9;

      let pow: number;
      if (prevRot >= 5 && curRot <= 4) pow = 1;       // crossing downward = CCW
      else if (prevRot <= 4 && curRot >= 5) pow = 0;  // crossing upward = CW
      else continue;                                   // no crossing: not a completed quarter turn

      wcaIndices.push(wcaIndexForAxis(FACE_TO_AXIS[face]!, pow));
    }
    if (wcaIndices.length) this.delegate?.didDecodeMoves(wcaIndices);
  }

  clear(): void {
    this.context = null;
    this.delegate = null;
    this.faceStatus = [0, 0, 0, 0, 0, 0];
  }
}

export const moyuMHCDescriptor: CubeDriverDescriptor = {
  id: 'moyu-mhc',
  namePrefixes: ['MHC'],
  serviceUUIDs: [SERVICE_UUID],
  manufacturerCompanyIds: [],
  create: () => new MoyuMHCCubeDriver(),
};
