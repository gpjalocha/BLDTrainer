/**
 * Port of the `CubeDriver` / `CubeDriverDelegate` protocols in
 * `BLDTrainer/Services/CubeDrivers/CubeDriver.swift`.
 *
 * A driver owns one cube protocol: its service/characteristic UUIDs, its key derivation, its
 * packet parsing. It never touches a transport directly — `CubeConnection` hands it a
 * `DriverContext`, so the same driver runs unchanged over Web Bluetooth and over native BLE.
 */

import type { DiscoveredDevice, TransportService } from '../transport';

/**
 * Several protocols (GAN, GoCube, Qiyi, old Moyu MHC) decode moves as an axis in "URFDLB"
 * order plus a CW/CCW bit. This converts that to the canonical wcaIndex (0-11, FBUDLR pair
 * order) used throughout the app — centralised because it is transcribed per protocol and
 * easy to get subtly wrong if duplicated.
 */
export const AXIS_TO_FBUDLR_PAIR = [2, 5, 0, 3, 4, 1] as const;

export function wcaIndexForAxis(axis: number, pow: number): number {
  return AXIS_TO_FBUDLR_PAIR[axis] * 2 + pow;
}

export interface CubeDriverDelegate {
  /** wcaIndices in canonical 0-11 WCA pair order (F F' B B' U U' D D' L L' R R'), oldest first. */
  didDecodeMoves(wcaIndices: number[]): void;
  didUpdateBattery(level: number): void;
  didUpdateGyroEnabled(enabled: boolean): void;
  /** The gyroscope is on and the UI should offer turning it off. Fired once per connection. */
  requestsGyroDisablePrompt(): void;
  /**
   * The driver could not derive its key and needs the user to type the cube's MAC.
   * `suggested` is a best-effort prefill, never trusted automatically.
   */
  needsManualMAC(suggested: string | null): void;
  /** A MAC has been PROVEN by inbound packets — remember it for this peripheral. */
  didConfirmMAC(mac: string): void;
  /** Moves reported so far were decoded under the wrong key; re-anchor the tracked state. */
  requestsStateReset(): void;
  log(message: string): void;
  /**
   * Whether per-packet tracing is on. Drivers MUST check this before building any per-packet
   * log string — a hex dump on the notification path is a measurable battery cost at
   * gyroscope packet rates.
   */
  readonly verboseLogging: boolean;
}

/** What `CubeConnection` gives a driver so it can talk to the cube without knowing the transport. */
export interface DriverContext {
  readonly device: DiscoveredDevice;
  /**
   * The peripheral's real Bluetooth MAC when the platform provides it (Android only).
   * Measured fact, not a guess — this is what lets the Android build skip key discovery.
   */
  readonly platformMAC: string | null;
  subscribe(service: string, characteristic: string, handler: (value: Uint8Array) => void): Promise<void>;
  write(service: string, characteristic: string, value: Uint8Array, withResponse: boolean): Promise<void>;
  read(service: string, characteristic: string): Promise<Uint8Array>;
}

export interface CubeDriver {
  readonly supportsGyro: boolean;
  readonly usesManualMAC: boolean;

  attach(context: DriverContext, delegate: CubeDriverDelegate): void;
  setDeviceName(name: string): void;
  /** Manufacturer-data blob INCLUDING the 2-byte company id, as CoreBluetooth provides it. */
  setAdvertisementManufacturerData(data: Uint8Array | undefined): void;
  /** A MAC established on a previous connection — typed by the user, or previously proven. */
  setStoredMAC(mac: string | null): void;
  /** The user typed a MAC while connected. Re-key and restart the handshake. */
  provideManualMAC(mac: string): void;

  /** Called once services are known: the driver subscribes and starts its handshake. */
  start(services: TransportService[]): Promise<void>;

  /**
   * Decrypt + dispatch one raw on-the-wire packet. The single entry point tying packet bytes
   * to delegate callbacks, with no transport dependency — this is what tests call directly
   * with captured or synthesised bytes.
   */
  parsePacket(raw: Uint8Array | number[]): void;

  requestBattery(): void;
  /** No-op for drivers where `supportsGyro` is false. */
  setGyroscopeEnabled(enabled: boolean): void;
  /** Reset per-connection state and cancel every pending timer. */
  clear(): void;
}

/**
 * Static metadata about a driver, used to pick one before connecting and to build the scan
 * options. TypeScript interfaces cannot carry statics, so this is a separate descriptor.
 */
export interface CubeDriverDescriptor {
  readonly id: string;
  /** Device-name prefixes (case-insensitive) this driver claims. */
  readonly namePrefixes: readonly string[];
  /** Every BLE service UUID this driver can talk to (one per hardware generation). */
  readonly serviceUUIDs: readonly string[];
  /**
   * Manufacturer-data company ids worth requesting for this cube. Web Bluetooth delivers
   * manufacturer data only for declared ids; on native this is ignored.
   */
  readonly manufacturerCompanyIds: readonly number[];
  create(): CubeDriver;
}

/** A cancellable timer set, so `clear()` can never leave a retry firing into a dead connection. */
export class TimerSet {
  private timers = new Set<ReturnType<typeof setTimeout>>();

  after(ms: number, fn: () => void): void {
    const id = setTimeout(() => {
      this.timers.delete(id);
      fn();
    }, ms);
    this.timers.add(id);
  }

  clear(): void {
    for (const id of this.timers) clearTimeout(id);
    this.timers.clear();
  }
}
