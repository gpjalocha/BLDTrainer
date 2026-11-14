/**
 * `CubeConnection`'s contract with the sessions above it — the two things the driver suites
 * cannot see, because they stop at the delegate.
 *
 * Both were shipped bugs, and both were invisible to every other test in this repo: the core
 * session suites drive a fake cube of their own, so they never observe what the REAL connection
 * emits. Nothing else pins these, which is the whole reason this file exists.
 *
 * GoCube is the vehicle simply because it is the least ceremonious driver — unencrypted, one
 * resolved move per notification, no handshake and no MAC.
 */

import { describe, expect, it } from 'vitest';
import { CubeConnection } from '../src/CubeConnection';
import type {
  CubeTransport, DiscoveredDevice, NotificationHandler, ScanOptions, TransportConnection,
  TransportService,
} from '../src/transport';

const SERVICE = '6e400001-b5a3-f393-e0a9-e50e24dcca9e';
const READ = '6e400003-b5a3-f393-e0a9-e50e24dcca9e';

/** `0x2a <len> <type> <payload...> <checksum> 0x0d 0x0a` — GoCube's framing. */
function moveFrame(code: number, direction: number): Uint8Array {
  return new Uint8Array([0x2a, 6, 1, code, direction, 0, 0x0d, 0x0a]);
}

const DEVICE: DiscoveredDevice = { id: 'dev-1', name: 'GoCube-TEST', mac: null };

class FakeTransport implements CubeTransport {
  readonly kind = 'web-bluetooth' as const;
  readonly providesMAC = false;
  readonly supportsScanning = false;
  /** Set once the driver subscribes; calling it delivers a notification. */
  notify: NotificationHandler | null = null;

  async isAvailable(): Promise<boolean> { return true; }
  async requestDevice(_options: ScanOptions): Promise<DiscoveredDevice | null> { return DEVICE; }

  async connect(_id: string, _onDisconnect: () => void): Promise<TransportConnection> {
    const services: TransportService[] = [{
      uuid: SERVICE,
      characteristics: [{
        service: SERVICE,
        characteristic: READ,
        properties: {
          read: false, write: false, writeWithoutResponse: false, notify: true, indicate: false,
        },
      }],
    }];
    return {
      device: DEVICE,
      isConnected: true,
      discoverServices: async () => services,
      subscribe: async (_s, _c, handler) => { this.notify = handler; },
      write: async () => {},
      read: async () => new Uint8Array(),
      disconnect: async () => {},
    };
  }
}

async function connected() {
  const transport = new FakeTransport();
  const connection = new CubeConnection({ transport });
  await connection.connect(DEVICE);
  return { transport, connection };
}

describe('move event timestamps', () => {
  it('are epoch SECONDS, the unit the sessions clock themselves in', async () => {
    // The sessions compute `memo = firstMoveTime - startTime` against `Date.now() / 1000`.
    // Emitting milliseconds here produced `DNF(28.80/1785771980871.26)` — the memo split was
    // simply a raw epoch value — and left `MoveShortcutDetector`'s 1.2 s gap unreachable, so
    // the cube gestures never fired. A unit test of the sessions cannot catch it; only this can.
    const { transport, connection } = await connected();
    const seen: number[] = [];
    connection.on('move', (e) => seen.push(e.timestamp));

    const before = Date.now() / 1000;
    transport.notify!(moveFrame(0, 0));
    const after = Date.now() / 1000;

    expect(seen.length).toBe(1);
    expect(seen[0]).toBeGreaterThanOrEqual(before);
    expect(seen[0]).toBeLessThanOrEqual(after);
  });

  it('advance in seconds between two moves, not milliseconds', async () => {
    const { transport, connection } = await connected();
    const seen: number[] = [];
    connection.on('move', (e) => seen.push(e.timestamp));
    transport.notify!(moveFrame(0, 0));
    await new Promise((r) => setTimeout(r, 30));
    transport.notify!(moveFrame(0, 0));
    // 30 ms of wall clock is 0.03 in seconds; in milliseconds it would be ~30.
    expect(seen[1]! - seen[0]!).toBeLessThan(1);
  });
});

describe('reset vs. assertion', () => {
  it('does not claim the cube is solved when the tracked state is merely re-anchored', async () => {
    // `resetCubeState` is called by training at the start of every pair — with the cube
    // emphatically not solved — and by the Solve tab's own recovery path. Emitting the
    // assertion from here made that recovery re-enter itself without bound: recovery reset the
    // state, the reset asserted solved, the assertion re-entered recovery. The stack blew,
    // React tore the tree down, and the app went blank on the second visit to the Solve tab.
    const { connection } = await connected();
    let assertions = 0;
    connection.on('cubeSolvedAssertion', () => { assertions++; });

    connection.resetCubeState();
    expect(assertions).toBe(0);
  });

  it('claims it when the user vouches for the physical cube', async () => {
    const { connection } = await connected();
    let assertions = 0;
    connection.on('cubeSolvedAssertion', () => { assertions++; });

    connection.assertCubeSolved();
    expect(assertions).toBe(1);
    expect(connection.cubeState.isSolved).toBe(true);
  });

  it('survives a listener that resets the state in response — the recursion that blew up', async () => {
    const { connection } = await connected();
    let assertions = 0;
    connection.on('cubeSolvedAssertion', () => {
      assertions++;
      // Exactly what `SolveSession.completeSolvedCubeRecovery` does.
      connection.resetCubeState();
    });

    expect(() => connection.assertCubeSolved()).not.toThrow();
    expect(assertions).toBe(1);
  });
});
