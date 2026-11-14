/**
 * Moyu Weilong AI v10 packet cipher — port of the key derivation and the custom
 * two-block scheme in `AESHelper.swift`.
 *
 * Unlike the Swift version this caches the expanded AES key schedule per cipher instance.
 * Key discovery decrypts every inbound packet once per surviving candidate, so re-expanding
 * the schedule per block would be the dominant cost of the notification path in JS.
 */

import { decryptBlockWithSchedule, encryptBlockWithSchedule, expandKey128 } from './aes';
import { parseMAC } from './macAddress';

/** Compressed base key/iv seeds from the JS source (LZString-decompressed JSON arrays). */
export const BASE_KEY: readonly number[] = [
  0x15, 0x77, 0x3a, 0x5c, 0x67, 0x0e, 0x2d, 0x1f,
  0x17, 0x67, 0x2a, 0x13, 0x9b, 0x67, 0x52, 0x57,
];
export const BASE_IV: readonly number[] = [
  0x11, 0x23, 0x26, 0x25, 0x86, 0x2a, 0x2c, 0x3b,
  0x55, 0x06, 0x7f, 0x31, 0x7e, 0x67, 0x21, 0x57,
];

/**
 * Derive key and IV from the 6 MAC bytes (JS `getKeyAndIv`).
 *
 * The addition must happen in full precision before the `% 255`: JS numbers do not wrap at
 * 8 bits, so masking to a byte first silently diverges from the reference — (200+100)%255
 * is 45, but ((200+100) & 0xff) % 255 is 44. TypeScript is the reference language here so
 * this is naturally correct, but it is the bug the Swift port had to be careful about and
 * is worth not reintroducing if anyone "optimises" this into a Uint8Array.
 */
export function deriveKeyAndIV(macBytes: ArrayLike<number>): { key: number[]; iv: number[] } {
  const key = BASE_KEY.slice();
  const iv = BASE_IV.slice();
  for (let i = 0; i < 6; i++) {
    key[i] = (key[i] + macBytes[5 - i]) % 255;
    iv[i] = (iv[i] + macBytes[5 - i]) % 255;
  }
  return { key, iv };
}

export class MoyuCipher {
  readonly key: readonly number[];
  readonly iv: readonly number[];
  private readonly schedule: Uint8Array;

  constructor(key: readonly number[], iv: readonly number[]) {
    this.key = key;
    this.iv = iv;
    this.schedule = expandKey128(key);
  }

  static fromMAC(mac: string): MoyuCipher | null {
    const bytes = parseMAC(mac);
    if (!bytes) return null;
    const { key, iv } = deriveKeyAndIV(bytes);
    return new MoyuCipher(key, iv);
  }

  /**
   * Decrypt one packet: the last 16 bytes decrypted then XOR'd with the IV, then the first 16
   * the same way. Mirrors the JS `decrypt()` exactly, including the overlap when a packet is
   * shorter than 32 bytes.
   */
  decrypt(data: ArrayLike<number>): Uint8Array | null {
    if (data.length <= 16) return null;
    const value = new Uint8Array(data.length);
    for (let i = 0; i < data.length; i++) value[i] = data[i] & 0xff;

    const offset = value.length - 16;
    const endPlain = decryptBlockWithSchedule(value.subarray(offset, offset + 16), this.schedule);
    for (let i = 0; i < 16; i++) value[offset + i] = endPlain[i] ^ this.iv[i];

    const startPlain = decryptBlockWithSchedule(value.subarray(0, 16), this.schedule);
    for (let i = 0; i < 16; i++) value[i] = startPlain[i] ^ this.iv[i];

    return value;
  }

  /** Encrypt one outbound request. Mirror of `decrypt`, in the opposite order. */
  encrypt(data: ArrayLike<number>): Uint8Array | null {
    if (data.length <= 16) return null;
    const result = new Uint8Array(data.length);
    for (let i = 0; i < data.length; i++) result[i] = data[i] & 0xff;

    for (let i = 0; i < 16; i++) result[i] ^= this.iv[i];
    const encFirst = encryptBlockWithSchedule(result.subarray(0, 16), this.schedule);
    for (let i = 0; i < 16; i++) result[i] = encFirst[i];

    const offset = result.length - 16;
    for (let i = 0; i < 16; i++) result[offset + i] ^= this.iv[i];
    const encLast = encryptBlockWithSchedule(result.subarray(offset, offset + 16), this.schedule);
    for (let i = 0; i < 16; i++) result[offset + i] = encLast[i];

    return result;
  }
}

/** Extract `count` bits starting at bit `start`, MSB first. Mirrors the JS `extractBits()`. */
export function extractBits(bytes: ArrayLike<number>, start: number, count: number): number {
  let result = 0;
  for (let i = 0; i < count; i++) {
    const bit = start + i;
    result <<= 1;
    const byteIndex = bit >> 3;
    const bitIndex = 7 - (bit & 7);
    if (byteIndex < bytes.length && (bytes[byteIndex] & (1 << bitIndex)) !== 0) result |= 1;
  }
  return result;
}

/** Lowercase hex rendering for packet dumps. */
export function hex(bytes: ArrayLike<number>): string {
  let out = '';
  for (let i = 0; i < bytes.length; i++) out += (bytes[i] & 0xff).toString(16).padStart(2, '0');
  return out;
}
