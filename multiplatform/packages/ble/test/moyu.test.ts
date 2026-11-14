/**
 * Port of `BLDTrainerTests/MoyuCubeDriverTests.swift`.
 *
 * These need no hardware: a Moyu key is derivable from a MAC alone, so a plaintext packet can
 * be encrypted with the very key the driver derives. Each block below pins an invariant that
 * was, at some point, a real shipped bug.
 */

import { afterEach, describe, expect, it } from 'vitest';
import { MoyuCubeDriver } from '../src/drivers/moyu';
import {
  MockContext,
  MockDelegate,
  batteryPacket,
  encryptFor,
  infoPacket,
  makeDevice,
  movePacket,
  noisePacket,
  SOLVED_FACELETS,
  statusPacket,
} from './helpers';
import type { DiscoveredDevice } from '../src/transport';

const DEVICE_NAME = 'WCU_MY32_1FB0';
/** Candidate 0 for this device name: the active prefix plus the name-derived suffix. */
const DEFAULT_MAC = 'cf:30:16:00:1f:b0';
/** A non-default candidate (index 2 in the list) — the prefix-discovery target. */
const FOREIGN_MAC = 'cf:30:16:02:1f:b0';
/** A MAC no candidate can produce from the device name. */
const UNREACHABLE_MAC = 'aa:bb:cc:dd:ee:ff';

const live: MoyuCubeDriver[] = [];

function makeDriver(deviceOverrides: Partial<DiscoveredDevice> = {}, platformMAC: string | null = null) {
  const delegate = new MockDelegate();
  const device = makeDevice({ name: DEVICE_NAME, ...deviceOverrides });
  const context = new MockContext(device, platformMAC);
  const driver = new MoyuCubeDriver();
  live.push(driver);
  driver.attach(context, delegate);
  return { driver, delegate, context };
}

afterEach(() => {
  // Every driver cancels its pending handshake retries, or a timer outlives the test file.
  for (const d of live.splice(0)) d.clear();
});

describe('key confirmation gate', () => {
  it('reports moves from the very first turn, before the key is confirmed', () => {
    const { driver, delegate } = makeDriver();
    driver.parsePacket(encryptFor(DEFAULT_MAC, movePacket(10, [4, 3, 2, 1, 0])));
    driver.parsePacket(encryptFor(DEFAULT_MAC, movePacket(11, [7, 4, 3, 2, 1])));
    expect(delegate.flatMoves).toEqual([7]);
  });

  it('reports moves even when nothing ever answers the handshake', () => {
    const { driver, delegate } = makeDriver();
    // No status/info reply at all — only move packets, which is the "cube streams but never
    // answers" case. Reading must not be gated on the key being proven.
    driver.parsePacket(encryptFor(DEFAULT_MAC, movePacket(1, [0, 0, 0, 0, 0])));
    driver.parsePacket(encryptFor(DEFAULT_MAC, movePacket(2, [5, 0, 0, 0, 0])));
    driver.parsePacket(encryptFor(DEFAULT_MAC, movePacket(3, [9, 5, 0, 0, 0])));
    expect(delegate.flatMoves).toEqual([5, 9]);
  });

  it('suppresses UI-triggered writes until the key is proven', async () => {
    const { driver, context, delegate } = makeDriver();
    driver.requestBattery();
    driver.setGyroscopeEnabled(false);
    await Promise.resolve();
    expect(context.writes).toHaveLength(0);
    expect(delegate.logs.some((l) => l.includes('Write suppressed'))).toBe(true);
    // A suppressed gyro write must not leave the UI claiming the gyroscope changed.
    expect(delegate.gyroStates).toHaveLength(0);
  });

  it('allows UI-triggered writes once the key is proven', async () => {
    const { driver, context } = makeDriver();
    driver.parsePacket(encryptFor(DEFAULT_MAC, statusPacket({ facelets: SOLVED_FACELETS })));
    driver.requestBattery();
    await Promise.resolve();
    await Promise.resolve();
    expect(context.writes.length).toBeGreaterThan(0);
  });

  it('never confirms a key from 4000 random packets', () => {
    const { driver, delegate } = makeDriver();
    for (let i = 0; i < 4000; i++) driver.parsePacket(noisePacket(i + 1));
    expect(delegate.confirmedMACs).toHaveLength(0);
  });

  it('warns and asks for a MAC once enough packets decode to noise', () => {
    const { driver, delegate } = makeDriver();
    for (let i = 0; i < 200; i++) driver.parsePacket(noisePacket(i + 1));
    expect(delegate.logs.some((l) => l.includes('decoded to noise'))).toBe(true);
    expect(delegate.manualMACRequests).toHaveLength(1);
  });
});

describe('handshake-reply confirmation', () => {
  it('proves the key from a single status packet carrying a valid cube state', () => {
    const { driver, delegate } = makeDriver();
    driver.parsePacket(encryptFor(DEFAULT_MAC, statusPacket({ facelets: SOLVED_FACELETS })));
    expect(delegate.confirmedMACs).toEqual([DEFAULT_MAC]);
  });

  it('proves the key from a single info packet carrying the cube’s own name', () => {
    const { driver, delegate } = makeDriver();
    driver.parsePacket(encryptFor(DEFAULT_MAC, infoPacket(DEVICE_NAME.slice(0, 8))));
    expect(delegate.confirmedMACs).toEqual([DEFAULT_MAC]);
  });

  it('proves nothing from a status packet whose facelets are not a cube', () => {
    const { driver, delegate } = makeDriver();
    // All-zero facelets: right type, impossible contents.
    driver.parsePacket(encryptFor(DEFAULT_MAC, statusPacket()));
    expect(delegate.confirmedMACs).toHaveLength(0);
  });

  it('proves nothing from an info packet carrying the wrong name', () => {
    const { driver, delegate } = makeDriver();
    driver.parsePacket(encryptFor(DEFAULT_MAC, infoPacket('WCU_XXXX')));
    expect(delegate.confirmedMACs).toHaveLength(0);
  });

  it('proves nothing from a battery packet, whatever it carries', () => {
    const { driver, delegate } = makeDriver();
    for (let level = 0; level < 100; level++) {
      driver.parsePacket(encryptFor(DEFAULT_MAC, batteryPacket(level)));
    }
    expect(delegate.confirmedMACs).toHaveLength(0);
    expect(delegate.batteries.length).toBeGreaterThan(0);
  });

  it('proves the key from two consistent move packets', () => {
    const { driver, delegate } = makeDriver();
    driver.parsePacket(encryptFor(DEFAULT_MAC, movePacket(10, [4, 3, 2, 1, 0])));
    driver.parsePacket(encryptFor(DEFAULT_MAC, movePacket(11, [7, 4, 3, 2, 1])));
    expect(delegate.confirmedMACs).toEqual([DEFAULT_MAC]);
  });
});

describe('prefix discovery', () => {
  it('adopts a non-default candidate, re-anchors, and decodes the following moves', () => {
    const { driver, delegate } = makeDriver();
    // The cube is really on FOREIGN_MAC, which is candidate 2 rather than 0. Its status reply
    // carries the cube's live move counter — the same counter its move packets use, so the
    // numbers here have to be consistent with each other the way real hardware's are.
    driver.parsePacket(encryptFor(FOREIGN_MAC, statusPacket({ facelets: SOLVED_FACELETS, moveCnt: 20 })));

    expect(delegate.confirmedMACs).toEqual([FOREIGN_MAC]);
    // Adopting a candidate other than 0 means everything decoded so far was noise, so the
    // tracked state must be re-anchored rather than trusted.
    expect(delegate.stateResets).toBe(1);
    // Re-anchoring dropped the baseline, and the status reply immediately re-established it —
    // WITHOUT consuming a move. That is the whole reason the handshake is sent before the key
    // is confirmed: without this reply the baseline could only come from the first move packet,
    // which would swallow that move.
    expect(delegate.flatMoves).toEqual([]);

    driver.parsePacket(encryptFor(FOREIGN_MAC, movePacket(21, [3, 1, 1, 1, 1])));
    driver.parsePacket(encryptFor(FOREIGN_MAC, movePacket(23, [6, 4, 3, 1, 1])));
    expect(delegate.flatMoves).toEqual([3, 4, 6]);
  });

  it('encrypts subsequent writes with the adopted key', async () => {
    const { driver, context } = makeDriver();
    driver.parsePacket(encryptFor(FOREIGN_MAC, statusPacket({ facelets: SOLVED_FACELETS })));
    context.writes = [];
    driver.requestBattery();
    await Promise.resolve();
    await Promise.resolve();

    expect(context.writes.length).toBeGreaterThan(0);
    // Decrypting the ciphertext under the adopted key must give back the plain opcode.
    const { MoyuCipher } = await import('../src/crypto/moyuCipher.js');
    const decoded = MoyuCipher.fromMAC(FOREIGN_MAC)!.decrypt(context.writes[0].value)!;
    expect(decoded[0]).toBe(164);
  });

  it('is never talked out of a prefix that is already right', () => {
    const { driver, delegate } = makeDriver();
    driver.parsePacket(encryptFor(DEFAULT_MAC, statusPacket({ facelets: SOLVED_FACELETS })));
    expect(delegate.confirmedMACs).toEqual([DEFAULT_MAC]);
    // Candidate 0 was right, so nothing decoded so far is suspect and nothing re-anchors.
    expect(delegate.stateResets).toBe(0);
  });
});

describe('MAC sources', () => {
  it('reaches a MAC no candidate could produce, from the advertisement', () => {
    // Manufacturer data: 2-byte company id, then the MAC little-endian.
    const macBytes = [0xaa, 0xbb, 0xcc, 0xdd, 0xee, 0xff];
    const manufacturerData = Uint8Array.from([0x00, 0x00, ...macBytes.slice().reverse()]);
    const { driver, delegate } = makeDriver({ manufacturerData });

    driver.parsePacket(encryptFor(UNREACHABLE_MAC, statusPacket({ facelets: SOLVED_FACELETS })));
    expect(delegate.confirmedMACs).toEqual([UNREACHABLE_MAC]);
  });

  it('uses the platform-reported MAC when the transport provides one (Android)', () => {
    // This is the path that makes the Android build skip key discovery entirely: the MAC is
    // measured by the OS, not guessed, so candidate 0 is simply correct.
    const { driver, delegate } = makeDriver({}, UNREACHABLE_MAC);
    driver.parsePacket(encryptFor(UNREACHABLE_MAC, statusPacket({ facelets: SOLVED_FACELETS })));
    expect(delegate.confirmedMACs).toEqual([UNREACHABLE_MAC]);
    // Candidate 0 was right first time, so no re-anchor.
    expect(delegate.stateResets).toBe(0);
  });

  it('prefers a stored MAC over the platform one, then falls back to it', () => {
    const stored = '11:22:33:44:55:66';
    const { driver, delegate } = makeDriver({}, UNREACHABLE_MAC);
    driver.setStoredMAC(stored);
    // The stored MAC leads, but the cube is really on the platform MAC — the oracle settles it.
    driver.parsePacket(encryptFor(UNREACHABLE_MAC, statusPacket({ facelets: SOLVED_FACELETS })));
    expect(delegate.confirmedMACs).toEqual([UNREACHABLE_MAC]);
    expect(delegate.stateResets).toBe(1);
  });

  it('re-keys from a manually entered MAC mid-connection', () => {
    const { driver, delegate } = makeDriver();
    driver.provideManualMAC(UNREACHABLE_MAC.toUpperCase().replace(/:/g, ''));
    driver.parsePacket(encryptFor(UNREACHABLE_MAC, statusPacket({ facelets: SOLVED_FACELETS })));
    expect(delegate.confirmedMACs).toEqual([UNREACHABLE_MAC]);
  });

  it('reports an unparseable manual MAC rather than silently ignoring it', () => {
    const { driver, delegate } = makeDriver();
    driver.provideManualMAC('not-a-mac');
    expect(delegate.logs.some((l) => l.includes('Could not parse MAC'))).toBe(true);
  });
});

describe('move packet reconciliation', () => {
  it('returns the moves an invalid-slot packet described in the next packet’s diff', () => {
    const { driver, delegate } = makeDriver();
    driver.parsePacket(encryptFor(DEFAULT_MAC, movePacket(10, [4, 3, 2, 1, 0])));
    // Slot 4 is >= 12: the packet is not trusted, and crucially the baseline must not advance.
    driver.parsePacket(encryptFor(DEFAULT_MAC, movePacket(11, [7, 4, 3, 2, 15])));
    expect(delegate.flatMoves).toEqual([]);
    // The next good packet's diff is 2, so the skipped move comes back with the new one.
    driver.parsePacket(encryptFor(DEFAULT_MAC, movePacket(12, [9, 7, 4, 3, 2])));
    expect(delegate.flatMoves).toEqual([7, 9]);
  });

  it('does not let an invalid packet become the baseline', () => {
    const { driver, delegate } = makeDriver();
    // A cube whose buffer fills gradually after connecting sends exactly this first.
    driver.parsePacket(encryptFor(DEFAULT_MAC, movePacket(5, [3, 15, 15, 15, 15])));
    expect(delegate.flatMoves).toEqual([]);
    driver.parsePacket(encryptFor(DEFAULT_MAC, movePacket(6, [8, 3, 0, 0, 0])));
    // That second packet is the first trustworthy one, so it anchors and emits nothing.
    expect(delegate.flatMoves).toEqual([]);
    driver.parsePacket(encryptFor(DEFAULT_MAC, movePacket(7, [2, 8, 3, 0, 0])));
    expect(delegate.flatMoves).toEqual([2]);
  });

  it('emits nothing for a repeated move counter', () => {
    const { driver, delegate } = makeDriver();
    driver.parsePacket(encryptFor(DEFAULT_MAC, movePacket(10, [4, 3, 2, 1, 0])));
    driver.parsePacket(encryptFor(DEFAULT_MAC, movePacket(10, [4, 3, 2, 1, 0])));
    expect(delegate.flatMoves).toEqual([]);
  });

  it('recovers up to five moves from one packet, oldest first', () => {
    const { driver, delegate } = makeDriver();
    driver.parsePacket(encryptFor(DEFAULT_MAC, movePacket(10, [0, 0, 0, 0, 0])));
    driver.parsePacket(encryptFor(DEFAULT_MAC, movePacket(15, [5, 4, 3, 2, 1])));
    expect(delegate.flatMoves).toEqual([1, 2, 3, 4, 5]);
  });

  it('caps at five and says so when more than five moves were missed', () => {
    const { driver, delegate } = makeDriver();
    driver.parsePacket(encryptFor(DEFAULT_MAC, movePacket(10, [0, 0, 0, 0, 0])));
    driver.parsePacket(encryptFor(DEFAULT_MAC, movePacket(18, [5, 4, 3, 2, 1])));
    expect(delegate.flatMoves).toEqual([1, 2, 3, 4, 5]);
    expect(delegate.logs.some((l) => l.includes('cannot recover all missed moves'))).toBe(true);
  });

  it('handles the move counter wrapping past 255', () => {
    const { driver, delegate } = makeDriver();
    driver.parsePacket(encryptFor(DEFAULT_MAC, movePacket(254, [0, 0, 0, 0, 0])));
    driver.parsePacket(encryptFor(DEFAULT_MAC, movePacket(1, [6, 5, 4, 0, 0])));
    expect(delegate.flatMoves).toEqual([4, 5, 6]);
  });
});

describe('battery and gyro', () => {
  it('reports a battery level from a type-164 packet', () => {
    const { driver, delegate } = makeDriver();
    driver.parsePacket(encryptFor(DEFAULT_MAC, batteryPacket(83)));
    expect(delegate.batteries).toEqual([83]);
  });

  it('does not raise the gyro prompt while the key is unconfirmed', () => {
    const { driver, delegate } = makeDriver();
    const gyro = new Array(20).fill(0);
    gyro[0] = 171;
    driver.parsePacket(encryptFor(DEFAULT_MAC, gyro));
    // Answering the prompt writes to the cube, so it waits for the key like every other write.
    expect(delegate.gyroPrompts).toBe(0);
    expect(delegate.gyroStates).toEqual([true]);
  });

  it('raises the gyro prompt once the key is confirmed, and only once', () => {
    const { driver, delegate } = makeDriver();
    driver.parsePacket(encryptFor(DEFAULT_MAC, statusPacket({ facelets: SOLVED_FACELETS })));
    const gyro = new Array(20).fill(0);
    gyro[0] = 171;
    driver.parsePacket(encryptFor(DEFAULT_MAC, gyro));
    driver.parsePacket(encryptFor(DEFAULT_MAC, gyro));
    expect(delegate.gyroPrompts).toBe(1);
  });
});
