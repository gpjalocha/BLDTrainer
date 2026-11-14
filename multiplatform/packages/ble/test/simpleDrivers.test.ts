/**
 * GoCube, Moyu MHC and Qiyi: the three drivers whose packet formats are simple enough to
 * synthesise end to end.
 *
 * None of these has been verified against real hardware in either the Swift app or here, so what
 * these tests pin is the decode logic against the documented layout — the framing, the axis
 * mappings, the threshold rule, the CRC. That catches a transcription slip, which is the likely
 * failure mode; it cannot catch a wrong reading of the protocol itself.
 */

import { describe, expect, it } from 'vitest';
import { GoCubeDriver } from '../src/drivers/goCube';
import { MoyuMHCCubeDriver } from '../src/drivers/moyuMHC';
import { QiyiCubeDriver, crc16Modbus, qiyiMACFromDeviceName } from '../src/drivers/qiyi';
import type { CubeDriverDelegate, DriverContext } from '../src/drivers/types';

class Recorder implements CubeDriverDelegate {
  allMoves: number[] = [];
  battery: number[] = [];
  logs: string[] = [];
  readonly verboseLogging = false;
  didDecodeMoves(w: number[]): void { this.allMoves.push(...w); }
  didUpdateBattery(l: number): void { this.battery.push(l); }
  didUpdateGyroEnabled(): void {}
  requestsGyroDisablePrompt(): void {}
  needsManualMAC(): void {}
  didConfirmMAC(): void {}
  requestsStateReset(): void {}
  log(m: string): void { this.logs.push(m); }
}

const context: DriverContext = {
  device: { id: 'x', name: 'test', manufacturerData: undefined, mac: null },
  platformMAC: null,
  subscribe: async () => {},
  write: async () => {},
  read: async () => new Uint8Array(),
};

/** wcaIndex for a move string, in the canonical F,B,U,D,L,R pair order. */
function wca(move: string): number {
  const pair: Record<string, number> = { F: 0, B: 1, U: 2, D: 3, L: 4, R: 5 };
  return pair[move[0]!]! * 2 + (move.endsWith("'") ? 1 : 0);
}

describe('GoCube', () => {
  /** `0x2a <len> <type> <payload...> <checksum> 0x0d 0x0a` */
  function frame(type: number, payload: number[]): number[] {
    return [0x2a, payload.length + 4, type, ...payload, 0, 0x0d, 0x0a];
  }

  function makeDriver() {
    const driver = new GoCubeDriver();
    const delegate = new Recorder();
    driver.attach(context, delegate);
    return { driver, delegate };
  }

  it('decodes one move per payload pair', () => {
    const { driver, delegate } = makeDriver();
    // GoCube's own axis order is [5,2,0,3,1,4] onto "URFDLB"; code 0 is therefore axis 5 = B.
    driver.parsePacket(frame(1, [0, 0]));
    expect(delegate.allMoves).toEqual([wca('B')]);
  });

  it('decodes the direction bit', () => {
    const { driver, delegate } = makeDriver();
    driver.parsePacket(frame(1, [1, 0])); // code 0, direction 1 -> B'
    expect(delegate.allMoves).toEqual([wca("B'")]);
  });

  it('decodes several moves in one frame', () => {
    const { driver, delegate } = makeDriver();
    driver.parsePacket(frame(1, [0, 0, 2, 0, 4, 0]));
    // codes 0,1,2 -> axes 5,2,0 -> B, F, U
    expect(delegate.allMoves).toEqual([wca('B'), wca('F'), wca('U')]);
  });

  it('drops an out-of-range move byte instead of trapping', () => {
    const { driver, delegate } = makeDriver();
    driver.parsePacket(frame(1, [0xfe, 0]));
    expect(delegate.allMoves).toEqual([]);
    expect(delegate.logs.some((l) => l.includes('out of range'))).toBe(true);
  });

  it('reports battery', () => {
    const { driver, delegate } = makeDriver();
    driver.parsePacket(frame(5, [87]));
    expect(delegate.battery).toEqual([87]);
  });

  it('ignores a frame without the right header or trailer', () => {
    const { driver, delegate } = makeDriver();
    driver.parsePacket([0x2b, 5, 1, 0, 0, 0x0d, 0x0a]);
    driver.parsePacket([0x2a, 5, 1, 0, 0, 0x0d, 0x0b]);
    expect(delegate.allMoves).toEqual([]);
  });
});

describe('Moyu MHC', () => {
  function makeDriver() {
    const driver = new MoyuMHCCubeDriver();
    const delegate = new Recorder();
    driver.attach(context, delegate);
    return { driver, delegate };
  }

  /** `<count> [6 bytes per move: 4 unused, face, angle-delta]` */
  function frame(moves: { face: number; delta: number }[]): number[] {
    const out = [moves.length];
    for (const m of moves) out.push(0, 0, 0, 0, m.face, m.delta);
    return out;
  }

  it('emits nothing until the rotation crosses the half-turn boundary', () => {
    const { driver, delegate } = makeDriver();
    // Face 0 maps to axis 3 = D. A delta of 36*4 = 144 lands exactly on 4 — no crossing yet.
    driver.parsePacket(frame([{ face: 0, delta: 144 }]));
    expect(delegate.allMoves).toEqual([]);
  });

  it('emits a clockwise move when the angle crosses upward', () => {
    const { driver, delegate } = makeDriver();
    driver.parsePacket(frame([{ face: 0, delta: 180 }])); // 0 -> 5, crosses 4/5 upward
    expect(delegate.allMoves).toEqual([wca('D')]);
  });

  /**
   * KNOWN GAP, inherited from the Swift driver and pinned here deliberately.
   *
   * The CCW branch fires only when `prevRot >= 5 && curRot <= 4`, but `curRot = prevRot + dir`
   * and `dir = round(byte / 36)` is never negative for a `UInt8`, so `curRot >= prevRot` always
   * — the downward crossing is unreachable as transcribed, and this driver can only ever emit
   * clockwise moves.
   *
   * The likely cause is that the angle-delta byte is SIGNED on the wire (two's complement), and
   * both this port and the Swift original read it unsigned. Left as-is rather than guessed at:
   * neither implementation has ever met the hardware, and changing the sign interpretation on a
   * hunch would trade a knowable bug for an unknowable one. This test documents the behaviour so
   * a fix is a visible change rather than a silent one.
   */
  it('only ever crosses upward as transcribed, so CCW never fires (known gap)', () => {
    const { driver, delegate } = makeDriver();
    driver.parsePacket(frame([{ face: 0, delta: 180 }])); // 0 -> 5, crosses upward: CW
    driver.parsePacket(frame([{ face: 0, delta: 216 }])); // 5 + 6 = 11, wraps to 2: no crossing
    expect(delegate.allMoves).toEqual([wca('D')]);
  });

  it('ignores an out-of-range face', () => {
    const { driver, delegate } = makeDriver();
    driver.parsePacket(frame([{ face: 9, delta: 180 }]));
    expect(delegate.allMoves).toEqual([]);
  });

  it('ignores a truncated packet', () => {
    const { driver, delegate } = makeDriver();
    driver.parsePacket([2, 0, 0, 0, 0, 0, 180]); // claims 2 moves, carries 1
    expect(delegate.allMoves).toEqual([]);
  });

  it('resets its angle ledger on clear', () => {
    const { driver, delegate } = makeDriver();
    driver.parsePacket(frame([{ face: 0, delta: 180 }]));
    driver.clear();
    driver.attach(context, delegate);
    // Starting from 0 again, the same packet crosses upward again rather than reading as a wrap.
    driver.parsePacket(frame([{ face: 0, delta: 180 }]));
    expect(delegate.allMoves).toEqual([wca('D'), wca('D')]);
  });
});

describe('Qiyi', () => {
  it('derives the MAC from a well-formed device name', () => {
    expect(qiyiMACFromDeviceName('QY-QYSC-A-1F2B')).toBe('CC:A3:00:00:1F:2B');
    expect(qiyiMACFromDeviceName('XMD-TornadoV4-i-X-00AB')).toBe('CC:A3:00:00:00:AB');
  });

  it('returns null for a name that does not match', () => {
    expect(qiyiMACFromDeviceName('QY-QYSC-A-1f2b')).toBeNull(); // lowercase hex
    expect(qiyiMACFromDeviceName('QY-QYSC-1F2B')).toBeNull();
    expect(qiyiMACFromDeviceName('GAN-1234')).toBeNull();
  });

  it('computes a CRC that validates its own frame', () => {
    // The driver's check is `crc16Modbus(message) === 0`, which holds exactly when the two CRC
    // bytes are appended little-endian.
    const body = [0xfe, 0x09, 0x03, 1, 2, 3, 4];
    const crc = crc16Modbus(body);
    const framed = [...body, crc & 0xff, crc >> 8];
    expect(crc16Modbus(framed)).toBe(0);
  });

  it('rejects a packet whose CRC does not check out', () => {
    const driver = new QiyiCubeDriver();
    const delegate = new Recorder();
    driver.attach(context, delegate);
    // 16 bytes of noise: decryption succeeds (ECB always does), the CRC will not.
    driver.parsePacket(new Uint8Array(16).fill(0x5a));
    expect(delegate.allMoves).toEqual([]);
    expect(delegate.logs.some((l) => l.includes('CRC'))).toBe(true);
  });
});
