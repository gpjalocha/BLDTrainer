/**
 * Cross-implementation golden vectors.
 *
 * Every expected value in this file was produced by RUNNING the Swift implementation
 * (`AESHelper.swift`) — not derived by hand and not copied from the TypeScript. That makes
 * this the one suite that can catch a port that is internally consistent but wrong: if the
 * TypeScript and the Swift ever disagree about a derived key or a ciphertext byte, the two
 * apps stop being able to talk to the same cube, and this is where that shows up.
 *
 * Regenerate with the harness in `tools/swift-golden/` after changing either side.
 */

import { describe, expect, it } from 'vitest';
import { aesEncryptBlock } from '../src/crypto/aes';
import { deriveKeyAndIV, extractBits, MoyuCipher, hex } from '../src/crypto/moyuCipher';
import { parseMAC } from '../src/crypto/macAddress';

const unhex = (s: string): number[] => {
  const out: number[] = [];
  for (let i = 0; i < s.length; i += 2) out.push(parseInt(s.slice(i, i + 2), 16));
  return out;
};

describe('key derivation matches the Swift implementation', () => {
  const vectors: Array<[mac: string, key: string, iv: string]> = [
    ['cf:30:16:00:1f:b0', 'c5963a7297dd2d1f17672a139b675257', 'c142263bb6f92c3b55067f317e672157'],
    ['cf:30:16:01:1f:b0', 'c5963b7297dd2d1f17672a139b675257', 'c142273bb6f92c3b55067f317e672157'],
    ['cf:30:16:02:1f:b0', 'c5963c7297dd2d1f17672a139b675257', 'c142283bb6f92c3b55067f317e672157'],
    ['aa:bb:cc:dd:ee:ff', '1566182923b82d1f17672a139b675257', '111204f142d42c3b55067f317e672157'],
    ['00:00:00:00:00:00', '15773a5c670e2d1f17672a139b675257', '11232625862a2c3b55067f317e672157'],
    ['ff:ff:ff:ff:ff:ff', '15773a5c670e2d1f17672a139b675257', '11232625862a2c3b55067f317e672157'],
  ];

  for (const [mac, key, iv] of vectors) {
    it(`derives Swift's key and iv for ${mac}`, () => {
      const derived = deriveKeyAndIV(parseMAC(mac)!);
      expect(hex(derived.key)).toBe(key);
      expect(hex(derived.iv)).toBe(iv);
    });
  }

  it('gives an all-ff MAC the same key as an all-zero one', () => {
    // Not a coincidence and not a bug: (x + 255) % 255 == x % 255. It is the direct
    // observable consequence of adding in full precision before the modulo, which is the
    // detail the Swift port had to be careful about — so this doubles as a regression test
    // against anyone "optimising" the derivation into 8-bit arithmetic.
    const zero = deriveKeyAndIV(parseMAC('00:00:00:00:00:00')!);
    const ones = deriveKeyAndIV(parseMAC('ff:ff:ff:ff:ff:ff')!);
    expect(ones).toEqual(zero);
  });
});

describe('AES-128 ECB matches the Swift implementation', () => {
  it('encrypts the FIPS block to the same ciphertext CommonCrypto produced', () => {
    const key = Array.from({ length: 16 }, (_, i) => i);
    const plain = unhex('00112233445566778899aabbccddeeff');
    expect(hex(aesEncryptBlock(plain, key))).toBe('69c4e0d86a7b0430d8cdb78070b4c55a');
  });
});

describe('packet encryption matches the Swift implementation', () => {
  const MAC = 'cf:30:16:00:1f:b0';
  const vectors: Array<[label: string, plain: string, cipher: string]> = [
    // Move packet: type 165, moveCnt 11, slots [7,4,3,2,1].
    ['move', 'a5000000000000000000000b3906208000000000', '91bd561d8ff46e3dedc0b09f74a65476b570f663'],
    // Status packet: type 163, solved facelets, baseline moveCnt 42.
    ['status', 'a30000002492494924926db6db924924b6db6d2a', '743f7197a60cc9163ea9d5b95f91c353ab0ccb83'],
    // The battery request the app writes: opcode 164, 20 zero-padded bytes.
    ['req164', 'a400000000000000000000000000000000000000', '4d8d39b239c6cfd1f57deb93bf9434e92f9d87c9'],
  ];

  for (const [label, plain, cipher] of vectors) {
    it(`encrypts the ${label} packet byte-for-byte as Swift does`, () => {
      const c = MoyuCipher.fromMAC(MAC)!;
      expect(hex(c.encrypt(unhex(plain))!)).toBe(cipher);
    });

    it(`decrypts Swift's ${label} ciphertext back to the same plaintext`, () => {
      const c = MoyuCipher.fromMAC(MAC)!;
      expect(hex(c.decrypt(unhex(cipher))!)).toBe(plain);
    });
  }
});

describe('extractBits matches the Swift implementation', () => {
  const sample = [0b10110010, 0b01011100, 0xff, 0x00, 0x5a];
  const vectors: Array<[start: number, count: number, expected: number]> = [
    [0, 8, 178],
    [4, 8, 37],
    [0, 3, 5],
    [13, 5, 19],
    [30, 10, 90],
  ];
  for (const [start, count, expected] of vectors) {
    it(`reads ${count} bits at ${start} as ${expected}`, () => {
      expect(extractBits(sample, start, count)).toBe(expected);
    });
  }
});
