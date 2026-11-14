import { describe, expect, it } from 'vitest';
import { aesDecryptBlock, aesEncryptBlock, expandKey128 } from '../src/crypto/aes';
import { deriveKeyAndIV, extractBits, MoyuCipher } from '../src/crypto/moyuCipher';
import { macFromManufacturerData, normalizedMAC, parseMAC } from '../src/crypto/macAddress';

const hexBytes = (s: string): number[] => {
  const out: number[] = [];
  for (let i = 0; i < s.length; i += 2) out.push(parseInt(s.slice(i, i + 2), 16));
  return out;
};
const toHex = (b: ArrayLike<number>): string =>
  Array.from(b, (x) => x.toString(16).padStart(2, '0')).join('');

describe('AES-128 ECB', () => {
  // The whole cube crypto stack stands on this. WebCrypto has no ECB, so the block cipher is
  // hand-rolled — this vector is what proves the generated S-box and key schedule are right.
  it('matches the FIPS-197 AES-128 test vector', () => {
    const key = hexBytes('000102030405060708090a0b0c0d0e0f');
    const plain = hexBytes('00112233445566778899aabbccddeeff');
    const cipher = aesEncryptBlock(plain, key);
    expect(toHex(cipher)).toBe('69c4e0d86a7b0430d8cdb78070b4c55a');
    expect(toHex(aesDecryptBlock(cipher, key))).toBe('00112233445566778899aabbccddeeff');
  });

  it('matches the FIPS-197 AES-128 appendix-B vector', () => {
    const key = hexBytes('2b7e151628aed2a6abf7158809cf4f3c');
    const plain = hexBytes('3243f6a8885a308d313198a2e0370734');
    expect(toHex(aesEncryptBlock(plain, key))).toBe('3925841d02dc09fbdc118597196a0b32');
  });

  it('expands a key to 176 bytes with the documented final round key', () => {
    const schedule = expandKey128(hexBytes('2b7e151628aed2a6abf7158809cf4f3c'));
    expect(schedule.length).toBe(176);
    expect(toHex(schedule.slice(160))).toBe('d014f9a8c9ee2589e13f0cc8b6630ca6');
  });

  it('round-trips every byte value through encrypt/decrypt', () => {
    const key = hexBytes('0f0e0d0c0b0a09080706050403020100');
    for (let v = 0; v < 256; v += 17) {
      const block = new Array(16).fill(v);
      expect(aesDecryptBlock(aesEncryptBlock(block, key), key)).toEqual(Uint8Array.from(block));
    }
  });
});

describe('MAC parsing', () => {
  it('accepts colon, dash and bare forms in any case', () => {
    const expected = [0xcf, 0x30, 0x16, 0x02, 0x1f, 0xb0];
    expect(parseMAC('cf:30:16:02:1f:b0')).toEqual(expected);
    expect(parseMAC('CF-30-16-02-1F-B0')).toEqual(expected);
    expect(parseMAC('cf3016021fb0')).toEqual(expected);
  });

  it('rejects wrong lengths and stray non-separator characters', () => {
    expect(parseMAC('cf:30:16:02:1f')).toBeNull();
    expect(parseMAC('cf:30:16:02:1f:b0:aa')).toBeNull();
    expect(parseMAC('cf:30:16:02:1f:bz')).toBeNull();
    expect(parseMAC('cfx3016021fb0')).toBeNull();
  });

  it('normalises to the canonical lowercase colon form', () => {
    expect(normalizedMAC('CF3016021FB0')).toBe('cf:30:16:02:1f:b0');
    expect(normalizedMAC('nonsense')).toBeNull();
  });

  it('reads the trailing six bytes of manufacturer data little-endian', () => {
    // 2-byte company id, then payload ending in the MAC, reversed on the wire.
    const blob = Uint8Array.from([0x00, 0x00, 0xb0, 0x1f, 0x02, 0x16, 0x30, 0xcf]);
    expect(macFromManufacturerData(blob)).toBe('cf:30:16:02:1f:b0');
  });

  it('refuses a manufacturer-data blob too short to carry a MAC', () => {
    expect(macFromManufacturerData(Uint8Array.from([0x00, 0x00, 0x01]))).toBeNull();
  });
});

describe('Moyu key derivation', () => {
  it('adds MAC bytes in full precision before the modulo', () => {
    // The trap the Swift port had to work around: 8-bit wraparound before %255 diverges from
    // the reference. Byte 0 of the base key is 0x15 (21); with a MAC last byte of 0xff (255),
    // (21 + 255) % 255 == 21, whereas ((21 + 255) & 0xff) % 255 == 20.
    const { key } = deriveKeyAndIV([0, 0, 0, 0, 0, 0xff]);
    expect(key[0]).toBe(21);
  });

  it('derives a stable key/iv pair for a known MAC', () => {
    const a = deriveKeyAndIV(parseMAC('cf:30:16:02:1f:b0')!);
    const b = deriveKeyAndIV(parseMAC('CF3016021FB0')!);
    expect(a).toEqual(b);
    expect(a.key.length).toBe(16);
    expect(a.iv.length).toBe(16);
  });

  it('gives different MACs different keys', () => {
    const a = deriveKeyAndIV(parseMAC('cf:30:16:00:1f:b0')!);
    const b = deriveKeyAndIV(parseMAC('cf:30:16:01:1f:b0')!);
    expect(a.key).not.toEqual(b.key);
  });
});

describe('MoyuCipher', () => {
  it('round-trips a packet through the custom two-block scheme', () => {
    const cipher = MoyuCipher.fromMAC('cf:30:16:02:1f:b0')!;
    const plain = Array.from({ length: 20 }, (_, i) => (i * 7 + 3) & 0xff);
    const encrypted = cipher.encrypt(plain)!;
    expect(toHex(encrypted)).not.toBe(toHex(plain));
    expect(Array.from(cipher.decrypt(encrypted)!)).toEqual(plain);
  });

  it('refuses packets of 16 bytes or fewer, as the reference does', () => {
    const cipher = MoyuCipher.fromMAC('cf:30:16:02:1f:b0')!;
    expect(cipher.encrypt(new Array(16).fill(0))).toBeNull();
    expect(cipher.decrypt(new Array(16).fill(0))).toBeNull();
  });

  it('decrypts to noise under the wrong key', () => {
    const right = MoyuCipher.fromMAC('cf:30:16:02:1f:b0')!;
    const wrong = MoyuCipher.fromMAC('cf:30:16:01:1f:b0')!;
    const plain = new Array(20).fill(0);
    plain[0] = 163;
    const decoded = wrong.decrypt(right.encrypt(plain)!)!;
    expect(decoded[0]).not.toBe(163);
  });
});

describe('extractBits', () => {
  it('reads MSB-first across byte boundaries', () => {
    const bytes = [0b10110010, 0b01011100];
    expect(extractBits(bytes, 0, 8)).toBe(0b10110010);
    expect(extractBits(bytes, 4, 8)).toBe(0b00100101);
    expect(extractBits(bytes, 0, 3)).toBe(0b101);
  });

  it('reads zero past the end rather than throwing', () => {
    expect(extractBits([0xff], 8, 8)).toBe(0);
  });
});
