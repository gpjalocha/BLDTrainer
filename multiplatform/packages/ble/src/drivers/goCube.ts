/**
 * Port of `BLDTrainer/Services/CubeDrivers/GoCubeDriver.swift` — GoCube / Rubik's Connected.
 *
 * The simplest supported protocol: unencrypted, and every notification already carries exactly
 * one fully-resolved move. There is no move counter and no redundancy scheme to reconcile.
 *
 * NOT verified against real hardware — ported from cstimer by careful reading, like the Swift
 * original.
 */

import type { TransportService } from '../transport';
import { uuidsEqual } from '../transport';
import {
  wcaIndexForAxis,
  type CubeDriver, type CubeDriverDelegate, type CubeDriverDescriptor, type DriverContext,
} from './types';

const SERVICE_UUID = '6e400001-b5a3-f393-e0a9-e50e24dcca9e';
const WRITE_UUID = '6e400002-b5a3-f393-e0a9-e50e24dcca9e';
const READ_UUID = '6e400003-b5a3-f393-e0a9-e50e24dcca9e';

const OPCODE_BATTERY = 50;
const OPCODE_STATE = 51;

/**
 * GoCube's hardware axis order differs from "URFDLB"; this maps it to that canonical order
 * before `wcaIndexForAxis` (cstimer's `axisPerm`).
 */
const AXIS_PERM = [5, 2, 0, 3, 1, 4] as const;

export class GoCubeDriver implements CubeDriver {
  readonly supportsGyro = false;
  readonly usesManualMAC = false;

  private context: DriverContext | null = null;
  private delegate: CubeDriverDelegate | null = null;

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
    if (!services.some((s) => uuidsEqual(s.uuid, SERVICE_UUID))) {
      this.delegate?.log('⚠️ GoCube: data service not found');
      return;
    }
    await this.context?.subscribe(SERVICE_UUID, READ_UUID, (v) => this.parsePacket(v));
    this.delegate?.log('GoCube: subscribed to notifications');
    // Mirrors cstimer's init(): one full state sync at connect time.
    await this.send([OPCODE_STATE]);
  }

  private async send(bytes: number[]): Promise<void> {
    await this.context?.write(SERVICE_UUID, WRITE_UUID, new Uint8Array(bytes), true);
  }

  requestBattery(): void {
    void this.send([OPCODE_BATTERY]);
  }

  parsePacket(raw: Uint8Array | number[]): void {
    const bytes = Array.from(raw);
    if (bytes.length < 6) return;
    if (bytes[0] !== 0x2a) return;
    if (bytes[bytes.length - 2] !== 0x0d || bytes[bytes.length - 1] !== 0x0a) return;

    const msgType = bytes[2];
    // header (3) + checksum (1) + trailer (2)
    const msgLen = bytes.length - 6;

    if (msgType === 1) {
      // Each pair of payload bytes is one move: the first is (axis << 1 | direction).
      const wcaIndices: number[] = [];
      for (let i = 0; i < msgLen; i += 2) {
        const rawByte = bytes[3 + i]!;
        const code = rawByte >> 1;
        // cstimer indexes axisPerm unchecked (a bad byte is just `undefined` in JS); an
        // out-of-range read here would silently produce NaN, so drop it loudly instead.
        if (code >= AXIS_PERM.length) {
          this.delegate?.log(`⚠️ GoCube: move byte 0x${rawByte.toString(16)} out of range, skipped`);
          continue;
        }
        wcaIndices.push(wcaIndexForAxis(AXIS_PERM[code]!, rawByte & 1));
      }
      if (wcaIndices.length) this.delegate?.didDecodeMoves(wcaIndices);
      return;
    }

    if (msgType === 5) {
      if (bytes.length > 3) this.delegate?.didUpdateBattery(bytes[3]!);
    }
  }

  clear(): void {
    this.context = null;
    this.delegate = null;
  }
}

export const goCubeDescriptor: CubeDriverDescriptor = {
  id: 'gocube',
  namePrefixes: ['GoCube', 'Rubiks'],
  serviceUUIDs: [SERVICE_UUID],
  manufacturerCompanyIds: [],
  create: () => new GoCubeDriver(),
};
