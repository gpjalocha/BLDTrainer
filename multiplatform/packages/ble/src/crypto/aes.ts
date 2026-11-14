/**
 * AES-128 single-block ECB, in pure TypeScript.
 *
 * Why not WebCrypto: `SubtleCrypto` implements CBC/CTR/GCM/KW and deliberately does NOT
 * implement ECB, but every encrypted cube protocol here (Moyu, GAN, Qiyi) is built on raw
 * ECB block operations. It is also synchronous-only territory — packet decode sits on the
 * notification path and cannot await a Promise per block. cstimer bundles its own AES for
 * exactly these reasons.
 *
 * Tables are generated at load rather than transcribed, so there is no table to get wrong;
 * `test/aes.test.ts` pins the implementation to the FIPS-197 AES-128 vector.
 */

function xtime(a: number): number {
  return ((a << 1) ^ (a & 0x80 ? 0x1b : 0)) & 0xff;
}

function gmul(a: number, b: number): number {
  let result = 0;
  let x = a;
  let y = b;
  while (y) {
    if (y & 1) result ^= x;
    x = xtime(x);
    y >>= 1;
  }
  return result & 0xff;
}

const SBOX = new Uint8Array(256);
const INV_SBOX = new Uint8Array(256);

(function buildSBox() {
  let p = 1;
  let q = 1;
  do {
    // p *= 3 in GF(2^8)
    p = (p ^ ((p << 1) & 0xff) ^ (p & 0x80 ? 0x1b : 0)) & 0xff;
    // q /= 3 in GF(2^8)
    q ^= (q << 1) & 0xff;
    q ^= (q << 2) & 0xff;
    q ^= (q << 4) & 0xff;
    q &= 0xff;
    if (q & 0x80) q ^= 0x09;
    q &= 0xff;
    const rot = (v: number, n: number) => ((v << n) | (v >>> (8 - n))) & 0xff;
    const value = (q ^ rot(q, 1) ^ rot(q, 2) ^ rot(q, 3) ^ rot(q, 4) ^ 0x63) & 0xff;
    SBOX[p] = value;
    INV_SBOX[value] = p;
  } while (p !== 1);
  SBOX[0] = 0x63;
  INV_SBOX[0x63] = 0;
})();

const RCON = new Uint8Array([0x01, 0x02, 0x04, 0x08, 0x10, 0x20, 0x40, 0x80, 0x1b, 0x36]);

/** 11 round keys x 16 bytes = 176 bytes, for AES-128. */
export function expandKey128(key: ArrayLike<number>): Uint8Array {
  if (key.length !== 16) throw new Error(`AES-128 needs a 16-byte key, got ${key.length}`);
  const w = new Uint8Array(176);
  for (let i = 0; i < 16; i++) w[i] = key[i] & 0xff;
  for (let i = 16; i < 176; i += 4) {
    let t0 = w[i - 4];
    let t1 = w[i - 3];
    let t2 = w[i - 2];
    let t3 = w[i - 1];
    if (i % 16 === 0) {
      // RotWord + SubWord + Rcon
      const tmp = t0;
      t0 = SBOX[t1] ^ RCON[i / 16 - 1];
      t1 = SBOX[t2];
      t2 = SBOX[t3];
      t3 = SBOX[tmp];
    }
    w[i] = w[i - 16] ^ t0;
    w[i + 1] = w[i - 15] ^ t1;
    w[i + 2] = w[i - 14] ^ t2;
    w[i + 3] = w[i - 13] ^ t3;
  }
  return w;
}

function addRoundKey(state: Uint8Array, roundKeys: Uint8Array, round: number): void {
  const off = round * 16;
  for (let i = 0; i < 16; i++) state[i] ^= roundKeys[off + i];
}

function shiftRows(s: Uint8Array): void {
  let t = s[1]; s[1] = s[5]; s[5] = s[9]; s[9] = s[13]; s[13] = t;
  t = s[2]; s[2] = s[10]; s[10] = t;
  t = s[6]; s[6] = s[14]; s[14] = t;
  t = s[15]; s[15] = s[11]; s[11] = s[7]; s[7] = s[3]; s[3] = t;
}

function invShiftRows(s: Uint8Array): void {
  let t = s[13]; s[13] = s[9]; s[9] = s[5]; s[5] = s[1]; s[1] = t;
  t = s[2]; s[2] = s[10]; s[10] = t;
  t = s[6]; s[6] = s[14]; s[14] = t;
  t = s[3]; s[3] = s[7]; s[7] = s[11]; s[11] = s[15]; s[15] = t;
}

function mixColumns(s: Uint8Array): void {
  for (let c = 0; c < 16; c += 4) {
    const a0 = s[c], a1 = s[c + 1], a2 = s[c + 2], a3 = s[c + 3];
    s[c] = gmul(a0, 2) ^ gmul(a1, 3) ^ a2 ^ a3;
    s[c + 1] = a0 ^ gmul(a1, 2) ^ gmul(a2, 3) ^ a3;
    s[c + 2] = a0 ^ a1 ^ gmul(a2, 2) ^ gmul(a3, 3);
    s[c + 3] = gmul(a0, 3) ^ a1 ^ a2 ^ gmul(a3, 2);
  }
}

function invMixColumns(s: Uint8Array): void {
  for (let c = 0; c < 16; c += 4) {
    const a0 = s[c], a1 = s[c + 1], a2 = s[c + 2], a3 = s[c + 3];
    s[c] = gmul(a0, 14) ^ gmul(a1, 11) ^ gmul(a2, 13) ^ gmul(a3, 9);
    s[c + 1] = gmul(a0, 9) ^ gmul(a1, 14) ^ gmul(a2, 11) ^ gmul(a3, 13);
    s[c + 2] = gmul(a0, 13) ^ gmul(a1, 9) ^ gmul(a2, 14) ^ gmul(a3, 11);
    s[c + 3] = gmul(a0, 11) ^ gmul(a1, 13) ^ gmul(a2, 9) ^ gmul(a3, 14);
  }
}

/** Encrypt one 16-byte block with pre-expanded round keys. Returns a new array. */
export function encryptBlockWithSchedule(block: ArrayLike<number>, roundKeys: Uint8Array): Uint8Array {
  const s = new Uint8Array(16);
  for (let i = 0; i < 16; i++) s[i] = block[i] & 0xff;
  addRoundKey(s, roundKeys, 0);
  for (let round = 1; round < 10; round++) {
    for (let i = 0; i < 16; i++) s[i] = SBOX[s[i]];
    shiftRows(s);
    mixColumns(s);
    addRoundKey(s, roundKeys, round);
  }
  for (let i = 0; i < 16; i++) s[i] = SBOX[s[i]];
  shiftRows(s);
  addRoundKey(s, roundKeys, 10);
  return s;
}

/** Decrypt one 16-byte block with pre-expanded round keys. Returns a new array. */
export function decryptBlockWithSchedule(block: ArrayLike<number>, roundKeys: Uint8Array): Uint8Array {
  const s = new Uint8Array(16);
  for (let i = 0; i < 16; i++) s[i] = block[i] & 0xff;
  addRoundKey(s, roundKeys, 10);
  for (let round = 9; round >= 1; round--) {
    invShiftRows(s);
    for (let i = 0; i < 16; i++) s[i] = INV_SBOX[s[i]];
    addRoundKey(s, roundKeys, round);
    invMixColumns(s);
  }
  invShiftRows(s);
  for (let i = 0; i < 16; i++) s[i] = INV_SBOX[s[i]];
  addRoundKey(s, roundKeys, 0);
  return s;
}

export function aesEncryptBlock(block: ArrayLike<number>, key: ArrayLike<number>): Uint8Array {
  return encryptBlockWithSchedule(block, expandKey128(key));
}

export function aesDecryptBlock(block: ArrayLike<number>, key: ArrayLike<number>): Uint8Array {
  return decryptBlockWithSchedule(block, expandKey128(key));
}
