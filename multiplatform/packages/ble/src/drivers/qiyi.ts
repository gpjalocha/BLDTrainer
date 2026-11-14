/**
 * Port of `BLDTrainer/Services/CubeDrivers/QiyiCubeDriver.swift` — Qiyi / Moyu Tornado V4.
 *
 * Distinct from every other driver here in two ways:
 * - AES-128 **ECB** with a single hardcoded key shared by all devices. No per-device MAC-derived
 *   key, no IV, no chaining — every 16-byte block is independent. (This is also why the web port
 *   needs a pure-TS AES at all: WebCrypto has no ECB mode.)
 * - Messages are length + CRC16/MODBUS framed, and the cube expects an ACK write back for every
 *   message it sends or it stops pushing updates.
 *
 * Its MAC is needed only inside the handshake payload, not for the key, and is usually derivable
 * straight from the device name — as reliable as Moyu's name-embedded scheme, so it is trusted
 * automatically. Manual entry is only the fallback for a name that does not match.
 *
 * NOT verified against real hardware.
 */

import type { TransportService } from '../transport';
import { uuidsEqual } from '../transport';
import { aesDecryptBlock, aesEncryptBlock } from '../crypto/aes';
import { parseMAC } from '../crypto/macAddress';
import {
  wcaIndexForAxis,
  type CubeDriver, type CubeDriverDelegate, type CubeDriverDescriptor, type DriverContext,
} from './types';

const SERVICE_UUID = '0000fff0-0000-1000-8000-00805f9b34fb';
const CHAR_UUID = '0000fff6-0000-1000-8000-00805f9b34fb';

const AES_KEY = [87, 177, 249, 171, 205, 90, 232, 167, 156, 185, 140, 231, 87, 140, 81, 8];

/** Raw move-code half-index (0-5) -> "URFDLB" axis, per cstimer's `[4,1,3,0,2,5]`. */
const CODE_HALF_TO_AXIS = [4, 1, 3, 0, 2, 5] as const;

const NAME_PATTERN = /^(QY-QYSC|XMD-TornadoV4-i)-.-[0-9A-F]{4}$/;

export function crc16Modbus(data: readonly number[]): number {
  let crc = 0xffff;
  for (const byte of data) {
    crc ^= byte;
    for (let i = 0; i < 8; i++) {
      crc = (crc & 0x1) !== 0 ? (crc >> 1) ^ 0xa001 : crc >> 1;
    }
  }
  return crc & 0xffff;
}

/**
 * The last 4 hex characters of the device name encode the device-specific MAC suffix; the rest
 * is a fixed Qiyi prefix.
 */
export function qiyiMACFromDeviceName(name: string): string | null {
  if (!NAME_PATTERN.test(name)) return null;
  const suffix = name.slice(-4);
  return `CC:A3:00:00:${suffix.slice(0, 2)}:${suffix.slice(2)}`;
}

export class QiyiCubeDriver implements CubeDriver {
  readonly supportsGyro = false;
  readonly usesManualMAC = true;

  private context: DriverContext | null = null;
  private delegate: CubeDriverDelegate | null = null;
  private mac: string | null = null;

  private lastTs = 0;
  private batteryLevel = -1;

  attach(context: DriverContext, delegate: CubeDriverDelegate): void {
    this.context = context;
    this.delegate = delegate;
  }

  setDeviceName(name: string): void {
    this.mac = qiyiMACFromDeviceName(name);
  }

  setAdvertisementManufacturerData(): void {}

  setStoredMAC(mac: string | null): void {
    if (this.mac === null) this.mac = mac;
  }

  provideManualMAC(mac: string): void {
    this.mac = mac;
    void this.sendHello(mac);
  }

  setGyroscopeEnabled(): void {}

  /** No dedicated battery request — it is embedded in every state/hello packet already. */
  requestBattery(): void {}

  async start(services: TransportService[]): Promise<void> {
    if (!services.some((s) => uuidsEqual(s.uuid, SERVICE_UUID))) {
      this.delegate?.log('⚠️ Qiyi: data service not found');
      return;
    }
    await this.context?.subscribe(SERVICE_UUID, CHAR_UUID, (v) => {
      this.parsePacket(v, (opcode, ts) => void this.sendMessage([opcode, ...ts]));
    });
    this.delegate?.log('Qiyi: subscribed to notifications');

    if (this.mac) await this.sendHello(this.mac);
    else this.delegate?.needsManualMAC(null);
  }

  // MARK: - Framing / crypto

  private encryptECB(blockData: readonly number[]): number[] | null {
    const out: number[] = [];
    for (let i = 0; i + 16 <= blockData.length; i += 16) {
      out.push(...aesEncryptBlock(blockData.slice(i, i + 16), AES_KEY));
    }
    return out.length ? out : null;
  }

  private decryptECB(blockData: readonly number[]): number[] | null {
    const out: number[] = [];
    for (let i = 0; i + 16 <= blockData.length; i += 16) {
      out.push(...aesDecryptBlock(blockData.slice(i, i + 16), AES_KEY));
    }
    return out.length ? out : null;
  }

  private async sendMessage(content: readonly number[]): Promise<void> {
    const msg: number[] = [0xfe, 4 + content.length, ...content];
    const crc = crc16Modbus(msg);
    msg.push(crc & 0xff, crc >> 8);
    const padding = (16 - (msg.length % 16)) % 16;
    for (let i = 0; i < padding; i++) msg.push(0);
    const encrypted = this.encryptECB(msg);
    if (!encrypted) {
      this.delegate?.log('⚠️ Qiyi: encrypt failed');
      return;
    }
    await this.context?.write(SERVICE_UUID, CHAR_UUID, new Uint8Array(encrypted), true);
  }

  private async sendHello(mac: string): Promise<void> {
    const macBytes = parseMAC(mac);
    if (!macBytes) {
      this.delegate?.log(`⚠️ Qiyi: could not parse MAC '${mac}'`);
      return;
    }
    const content = [0x00, 0x6b, 0x01, 0x00, 0x00, 0x22, 0x06, 0x00, 0x02, 0x08, 0x00];
    for (let i = 5; i >= 0; i--) content.push(macBytes[i]!);
    await this.sendMessage(content);
    this.delegate?.log(`Qiyi: sent hello with MAC ${mac}`);
  }

  // MARK: - Packet parsing

  /**
   * `sendAck` receives the (opcode, timestamp) the real cube needs echoed back; tests pass a
   * no-op since there is no peripheral to write to.
   */
  parsePacket(
    raw: Uint8Array | number[],
    sendAck: (opcode: number, ts: number[]) => void = () => {},
  ): void {
    const decrypted = this.decryptECB(Array.from(raw));
    if (!decrypted) {
      this.delegate?.log('⚠️ Qiyi: decrypt failed');
      return;
    }
    if (decrypted.length <= 1) return;
    const msg = decrypted.slice(0, decrypted[1]!);
    if (msg.length < 3 || crc16Modbus(msg) !== 0) {
      this.delegate?.log('⚠️ Qiyi: CRC check failed');
      return;
    }
    this.parseCubeData(msg, sendAck);
  }

  private parseCubeData(msg: number[], sendAck: (opcode: number, ts: number[]) => void): void {
    if (msg.length <= 6 || msg[0] !== 0xfe) return;
    const opcode = msg[2]!;
    const ts = msg.slice(3, 7);
    const tsValue = (ts[0]! << 24) | (ts[1]! << 16) | (ts[2]! << 8) | ts[3]!;

    if (opcode === 0x2) {
      // Cube hello — the initial state, no move history to process.
      if (msg.length <= 35) return;
      this.reportBatteryIfChanged(msg[35]!);
      sendAck(opcode, ts);
    } else if (opcode === 0x3) {
      // State change — the current move plus up to 9 historical ones.
      sendAck(opcode, ts);
      if (msg.length <= 34) return;

      const todoMoves: { code: number; ts: number }[] = [{ code: msg[34]!, ts: tsValue }];
      while (todoMoves.length < 10) {
        const off = 91 - 5 * todoMoves.length;
        if (off < 0 || msg.length <= off + 4) break;
        const hisTs = (msg[off]! << 24) | (msg[off + 1]! << 16) | (msg[off + 2]! << 8) | msg[off + 3]!;
        if (hisTs <= this.lastTs) break;
        todoMoves.push({ code: msg[off + 4]!, ts: hisTs });
      }
      if (todoMoves.length > 1) {
        this.delegate?.log(`⚠️ Qiyi: recovered ${todoMoves.length - 1} missed move(s) from history`);
      }

      const wcaIndices: number[] = [];
      // Oldest first.
      for (const entry of todoMoves.slice().reverse()) {
        if (entry.code < 1) continue;
        const halfIndex = (entry.code - 1) >> 1;
        if (halfIndex < 0 || halfIndex >= CODE_HALF_TO_AXIS.length) continue;
        wcaIndices.push(wcaIndexForAxis(CODE_HALF_TO_AXIS[halfIndex]!, entry.code & 1));
      }
      if (wcaIndices.length) this.delegate?.didDecodeMoves(wcaIndices);

      if (msg.length > 35) this.reportBatteryIfChanged(msg[35]!);
    }
    this.lastTs = tsValue;
  }

  private reportBatteryIfChanged(level: number): void {
    if (level === this.batteryLevel) return;
    this.batteryLevel = level;
    this.delegate?.didUpdateBattery(level);
  }

  clear(): void {
    this.context = null;
    this.delegate = null;
    this.lastTs = 0;
    this.batteryLevel = -1;
  }
}

export const qiyiDescriptor: CubeDriverDescriptor = {
  id: 'qiyi',
  namePrefixes: ['QY-QYSC', 'XMD-TornadoV4-i'],
  serviceUUIDs: [SERVICE_UUID],
  manufacturerCompanyIds: [],
  create: () => new QiyiCubeDriver(),
};
