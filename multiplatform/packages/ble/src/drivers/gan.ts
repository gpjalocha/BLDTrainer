/**
 * Port of `BLDTrainer/Services/CubeDrivers/GanCubeDriver.swift` — GAN smart cubes, covering the
 * three live protocol generations ("v2"/"v3"/"v4", named after cstimer's internal versioning).
 * The generation is auto-detected from which service UUID the peripheral exposes.
 *
 * GAN's AES key is derived from the cube's REAL Bluetooth MAC, which neither iOS nor Web
 * Bluetooth exposes. Android does (`platformMAC`), which is the one platform where this works
 * without asking. Everywhere else the driver asks the user to type it once and the connection
 * persists it; the advertised MAC is offered only as a PREFILL, never trusted automatically —
 * GAN has no oracle that could prove a key, so a wrong guess would decode to noise indefinitely.
 *
 * Known limitation carried over: v3/v4 report only the single newest move per packet (no
 * redundant slots), so a dropped notification permanently loses that move. GAN's firmware
 * supports a history re-request; that is not implemented here either.
 *
 * NOT verified against real hardware.
 */

import type { TransportService } from '../transport';
import { uuidsEqual } from '../transport';
import { MoyuCipher, extractBits, hex } from '../crypto/moyuCipher';
import { macFromManufacturerData, parseMAC } from '../crypto/macAddress';
import {
  wcaIndexForAxis,
  type CubeDriver, type CubeDriverDelegate, type CubeDriverDescriptor, type DriverContext,
} from './types';

type Generation = 'v2' | 'v3' | 'v4';

interface GenerationUUIDs { service: string; read: string; write: string }

const UUIDS: Record<Generation, GenerationUUIDs> = {
  v2: {
    service: '6e400001-b5a3-f393-e0a9-e50e24dc4179',
    read: '28be4cb6-cd67-11e9-a32f-2a2ae2dbcce4',
    write: '28be4a4a-cd67-11e9-a32f-2a2ae2dbcce4',
  },
  v3: {
    service: '8653000a-43e6-47b7-9cb0-5fc21d4ae340',
    read: '8653000b-43e6-47b7-9cb0-5fc21d4ae340',
    write: '8653000c-43e6-47b7-9cb0-5fc21d4ae340',
  },
  v4: {
    service: '00000010-0000-fff7-fff6-fff5fff4fff0',
    read: '0000fff6-0000-1000-8000-00805f9b34fb',
    write: '0000fff5-0000-1000-8000-00805f9b34fb',
  },
};

/** Base key/IV shared by v2/v3/v4 for non-AiCube devices (cstimer's KEYS[2]/[3]). */
const BASE_KEY = [1, 2, 66, 40, 49, 145, 22, 7, 32, 5, 24, 84, 66, 17, 18, 83];
const BASE_IV = [17, 3, 50, 40, 33, 1, 118, 39, 32, 149, 120, 20, 50, 18, 2, 67];
/** AiCube uses KEYS[4]/[5] instead. */
const AI_CUBE_KEY = [5, 18, 2, 69, 2, 1, 41, 86, 18, 120, 18, 118, 129, 1, 8, 3];
const AI_CUBE_IV = [1, 68, 40, 6, 134, 33, 34, 40, 81, 5, 8, 49, 130, 2, 33, 6];

/** v3/v4 axis byte -> "URFDLB" axis index. */
const AXIS_BYTES = [2, 32, 8, 1, 16, 4] as const;

export class GanCubeDriver implements CubeDriver {
  readonly supportsGyro = false;
  readonly usesManualMAC = true;

  private context: DriverContext | null = null;
  private delegate: CubeDriverDelegate | null = null;

  private deviceName: string | null = null;
  private isAiCube = false;
  private advertisedMAC: string | null = null;
  private storedMAC: string | null = null;

  private generation: Generation | null = null;
  private cipher: MoyuCipher | null = null;

  private prevMoveCnt = -1;
  /** v2 only: local mirror of the hardware's 7-slot rolling buffer, newest first. */
  private localHwBuffer: number[] = new Array<number>(7).fill(-1);

  attach(context: DriverContext, delegate: CubeDriverDelegate): void {
    this.context = context;
    this.delegate = delegate;
  }

  setDeviceName(name: string): void {
    this.deviceName = name;
    this.isAiCube = name.startsWith('AiCube');
  }

  /**
   * Same blob layout as Moyu's, hence the shared parser. Unlike Moyu this driver never trusts
   * the result on its own — there is no oracle here that could prove a key.
   */
  setAdvertisementManufacturerData(data: Uint8Array | undefined): void {
    if (!data) return;
    const mac = macFromManufacturerData(data);
    if (mac) this.advertisedMAC = mac;
  }

  setStoredMAC(mac: string | null): void {
    this.storedMAC = mac;
  }

  provideManualMAC(mac: string): void {
    this.initKey(mac);
    if (this.cipher) void this.sendInitRequests();
  }

  private initKey(mac: string): void {
    const macBytes = parseMAC(mac);
    if (!macBytes) {
      this.delegate?.log(`⚠️ GAN: could not parse MAC '${mac}'`);
      return;
    }
    const key = (this.isAiCube ? AI_CUBE_KEY : BASE_KEY).slice();
    const iv = (this.isAiCube ? AI_CUBE_IV : BASE_IV).slice();
    for (let i = 0; i < 6; i++) {
      // Full-precision addition before the modulo: 8-bit wraparound here would silently
      // diverge from the JS reference for any byte sum over 255.
      key[i] = (key[i]! + macBytes[5 - i]!) % 255;
      iv[i] = (iv[i]! + macBytes[5 - i]!) % 255;
    }
    this.cipher = new MoyuCipher(key, iv);
    this.delegate?.log(`GAN: AES key initialised from MAC ${mac}`);
  }

  // MARK: - Connection setup

  async start(services: TransportService[]): Promise<void> {
    for (const gen of ['v2', 'v3', 'v4'] as Generation[]) {
      if (services.some((s) => uuidsEqual(s.uuid, UUIDS[gen].service))) {
        this.generation = gen;
        break;
      }
    }
    if (!this.generation) {
      this.delegate?.log('⚠️ GAN: no recognised data service found');
      return;
    }
    const uuids = UUIDS[this.generation];
    await this.context?.subscribe(uuids.service, uuids.read, (v) => this.parsePacket(v));
    this.delegate?.log(`GAN: subscribed to notifications (${this.generation})`);

    // Android hands over the real MAC, which is a measured fact rather than a guess — prefer it,
    // then a MAC the user previously confirmed. The advertised one is only ever a prefill.
    const known = this.context?.platformMAC ?? this.storedMAC;
    if (known) {
      this.initKey(known);
      await this.sendInitRequests();
    } else {
      this.delegate?.needsManualMAC(this.advertisedMAC);
    }
  }

  private request(opcode: number): number[] {
    if (this.generation === 'v3') {
      const req = new Array<number>(16).fill(0);
      req[0] = 0x68;
      req[1] = opcode;
      return req;
    }
    const req = new Array<number>(20).fill(0);
    req[0] = opcode;
    return req;
  }

  private v4Request(opcode: number): number[] {
    const req = new Array<number>(20).fill(0);
    req[0] = 0xdd;
    req[1] = 0x04;
    req[3] = opcode;
    return req;
  }

  private async sendInitRequests(): Promise<void> {
    switch (this.generation) {
      case 'v2':
        await this.send(this.request(5)); // hardware info
        await this.send(this.request(4)); // facelets (baseline)
        await this.send(this.request(9)); // battery
        break;
      case 'v3':
        await this.send(this.request(4));
        await this.send(this.request(1));
        await this.send(this.request(7));
        break;
      case 'v4':
        await this.send(this.v4Request(0xed)); // facelets
        await this.send(this.v4Request(0xef)); // battery
        break;
      default:
        break;
    }
  }

  private async send(req: number[]): Promise<void> {
    if (!this.cipher || !this.generation || !this.context) return;
    const encrypted = this.cipher.encrypt(req);
    if (!encrypted) return;
    const uuids = UUIDS[this.generation];
    await this.context.write(uuids.service, uuids.write, encrypted, true);
  }

  requestBattery(): void {
    if (!this.cipher) return;
    if (this.generation === 'v4') void this.send(this.v4Request(0xef));
    else if (this.generation === 'v3') void this.send(this.request(7));
    else void this.send(this.request(9));
  }

  setGyroscopeEnabled(): void {
    // GAN gyroscope control is not exposed in this app; supportsGyro is false.
  }

  // MARK: - Packet parsing

  parsePacket(raw: Uint8Array | number[]): void {
    // Mirrors cstimer: ignore notifications until the key is ready.
    if (!this.cipher) return;
    const decrypted = this.cipher.decrypt(Array.from(raw));
    if (!decrypted) {
      this.delegate?.log('⚠️ GAN: decryption failed');
      return;
    }
    if (this.delegate?.verboseLogging) {
      this.delegate.log(`GAN[${this.generation ?? '?'}] raw: ${hex(decrypted)}`);
    }
    this.dispatchDecryptedPacket(decrypted);
  }

  /**
   * Dispatches one already-plaintext packet — the easier entry point for tests, since it needs
   * no key or MAC at all, only a generation.
   */
  dispatchDecryptedPacket(decrypted: Uint8Array | number[]): void {
    const bytes = Array.from(decrypted);
    if (this.generation === 'v2') this.parseV2(bytes);
    else if (this.generation === 'v3') this.parseV3v4(bytes, false);
    else if (this.generation === 'v4') this.parseV3v4(bytes, true);
  }

  /** v2 packets are bit-packed, so they use the same MSB-first extraction Moyu does. */
  private parseV2(bytes: number[]): void {
    const mode = extractBits(bytes, 0, 4);
    if (mode === 2) {
      const moveCnt = extractBits(bytes, 4, 8);
      if (this.prevMoveCnt === -1) {
        this.prevMoveCnt = moveCnt;
        this.delegate?.log(`GAN v2: first move packet, baseline moveCnt=${moveCnt}`);
        return;
      }
      if (moveCnt === this.prevMoveCnt) return;

      const hwBuffer = new Array<number>(7).fill(-1);
      let invalid = false;
      for (let i = 0; i < 7; i++) {
        const m = extractBits(bytes, 12 + i * 5, 5);
        if (m >= 12) invalid = true;
        else hwBuffer[i] = wcaIndexForAxis(m >> 1, m & 1);
      }
      if (invalid) {
        this.delegate?.log('⚠️ GAN v2: invalid move slot, packet skipped');
        this.localHwBuffer = hwBuffer;
        this.prevMoveCnt = moveCnt;
        return;
      }

      const moveDiff = (moveCnt - this.prevMoveCnt) & 0xff;
      if (moveDiff > 7) {
        this.delegate?.log(`⚠️ GAN v2: moveDiff=${moveDiff} > 7, cannot recover all missed moves`);
      }
      const movesToApply = Math.min(moveDiff, 7);
      const wcaIndices: number[] = [];
      for (let i = movesToApply - 1; i >= 0; i--) wcaIndices.push(hwBuffer[i]!);
      if (wcaIndices.length) this.delegate?.didDecodeMoves(wcaIndices);
      this.localHwBuffer = hwBuffer;
      this.prevMoveCnt = moveCnt;
      return;
    }

    if (mode === 4) {
      // Cube state — baseline only; facelets are never decoded (the app anchors to solved).
      if (this.prevMoveCnt === -1) {
        this.prevMoveCnt = extractBits(bytes, 4, 8);
        this.delegate?.log(`GAN v2: baseline moveCnt=${this.prevMoveCnt} from state event`);
      }
      return;
    }

    if (mode === 9) {
      this.delegate?.didUpdateBattery(extractBits(bytes, 8, 8));
    }
  }

  /** v3/v4 packets are byte-aligned, so the fields are indexed directly. */
  private parseV3v4(bytes: number[], isV4: boolean): void {
    if (bytes.length <= 9) return;
    const mode = isV4 ? bytes[0]! : bytes[1]!;
    if (!isV4 && bytes[0] !== 0x55) return;

    const MOVE_MODE = 1;
    const stateMode = isV4 ? 0xed : 2;
    const batteryMode = isV4 ? 0xef : 16;
    const label = isV4 ? 'v4' : 'v3';

    if (mode === MOVE_MODE) {
      // After the header: ts (4 bytes LE), moveCnt (2 bytes LE), pow+axis (1 byte).
      const base = isV4 ? 2 : 3;
      if (bytes.length < base + 7) return;
      const moveCnt = bytes[base + 4]! | (bytes[base + 5]! << 8);
      if (this.prevMoveCnt === -1) {
        this.prevMoveCnt = moveCnt;
        this.delegate?.log(`GAN ${label}: first move packet, baseline moveCnt=${moveCnt}`);
        return;
      }
      if (moveCnt === this.prevMoveCnt) return;
      const moveDiff = (moveCnt - this.prevMoveCnt) & 0xff;
      if (moveDiff > 1) {
        this.delegate?.log(
          `⚠️ GAN ${label}: missed ${moveDiff - 1} move(s) — no recovery for this generation`);
      }
      const powAxisByte = bytes[base + 6]!;
      const pow = ((powAxisByte >> 6) & 0x3) & 1;
      const axisRaw = powAxisByte & 0x3f;
      const axis = AXIS_BYTES.indexOf(axisRaw as (typeof AXIS_BYTES)[number]);
      if (axis < 0) {
        this.delegate?.log('⚠️ GAN: invalid axis in move packet');
        this.prevMoveCnt = moveCnt;
        return;
      }
      this.delegate?.didDecodeMoves([wcaIndexForAxis(axis, pow)]);
      this.prevMoveCnt = moveCnt;
      return;
    }

    if (mode === stateMode) {
      if (this.prevMoveCnt === -1) {
        const base = isV4 ? 2 : 3;
        if (bytes.length < base + 2) return;
        this.prevMoveCnt = bytes[base]! | (bytes[base + 1]! << 8);
        this.delegate?.log(`GAN ${label}: baseline moveCnt=${this.prevMoveCnt} from state event`);
      }
      return;
    }

    if (mode === batteryMode) {
      // v3's battery byte is at a fixed offset; v4's depends on the `len` field.
      const base = isV4 ? 1 + bytes[1]! : 3;
      if (bytes.length <= base) return;
      this.delegate?.didUpdateBattery(bytes[base]!);
    }
  }

  clear(): void {
    this.context = null;
    this.delegate = null;
    this.cipher = null;
    this.prevMoveCnt = -1;
    this.localHwBuffer = new Array<number>(7).fill(-1);
    this.advertisedMAC = null;
  }

  /**
   * Test seam mirroring the Swift `configureForTesting`: sets the generation (and optionally a
   * key) without going through discovery, so tests can feed bytes straight to `parsePacket` or
   * `dispatchDecryptedPacket`.
   */
  configureForTesting(generation: Generation, mac?: string, isAiCube = false): void {
    this.isAiCube = isAiCube;
    this.generation = generation;
    if (mac) this.initKey(mac);
  }
}

export const ganDescriptor: CubeDriverDescriptor = {
  id: 'gan',
  namePrefixes: ['GAN', 'MG', 'AiCube'],
  serviceUUIDs: [UUIDS.v2.service, UUIDS.v3.service, UUIDS.v4.service],
  // GAN's MAC rides in manufacturer data under a per-vendor company id; declaring the common
  // ones is what lets Web Bluetooth deliver the blob at all.
  manufacturerCompanyIds: [0x0001, 0x05a7],
  create: () => new GanCubeDriver(),
};
