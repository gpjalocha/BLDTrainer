/**
 * Port of `BLDTrainer/Services/BluetoothManager.swift` — the single owner of the connection,
 * the tracked cube state, and the move stream.
 *
 * As in Swift, this class knows no cube-brand protocol details: those live behind
 * `CubeDriver`. It picks a driver from the BLE device-name prefix, applies the
 * WCA -> user-orientation face mapping centrally, and publishes decoded moves.
 *
 * Deliberately framework-free: no React, no Combine equivalent, just a small emitter. The UI
 * layer subscribes. Keeping it this way is what lets the same object be driven from a test,
 * from a Web Worker, or from a future headless tool.
 */

import { CubeState, DEFAULT_ORIENTATION, type CubeOrientation } from '@bld/core';
import { descriptorForName, scanOptionsForAllDrivers } from './registry';
import { LocalStorageMacStore, type MacStore } from './macStore';
import {
  uuidsEqual,
  type CubeTransport,
  type DiscoveredDevice,
  type TransportConnection,
  type TransportService,
} from './transport';
import type { CubeDriver, CubeDriverDelegate, DriverContext } from './drivers/types';

export interface CubeMoveEvent {
  /** 0-11, WCA orientation (F F' B B' U U' D D' L L' R R'). */
  readonly wcaIndex: number;
  /** The same move written in the user's solving orientation. */
  readonly moveString: string;
  /**
   * Epoch **seconds** — the same scale the training and solve sessions clock themselves on
   * (Swift's `Date().timeIntervalSince1970`), NOT `Date.now()` milliseconds.
   *
   * This was a shipped bug: the sessions compute `memo = firstMoveTime - startTime` with
   * `startTime` in seconds, so a millisecond timestamp here made every memo split come out as
   * a raw epoch value (`DNF(28.80/1785771980871.26)`) and every recorded move time nonsense.
   * `MoveShortcutDetector.maxGap` is in seconds too, so the cube gestures never fired either.
   */
  readonly timestamp: number;
}

export type ConnectionState =
  | { status: 'disconnected' }
  | { status: 'scanning' }
  | { status: 'connecting'; device: DiscoveredDevice }
  | { status: 'connected'; device: DiscoveredDevice }
  | { status: 'error'; message: string };

export interface CubeConnectionEvents {
  move: CubeMoveEvent;
  cubeState: CubeState;
  connectionState: ConnectionState;
  battery: number;
  gyroEnabled: boolean;
  gyroPrompt: void;
  macEntryRequested: { suggested: string | null; required: boolean };
  log: string;
  devices: DiscoveredDevice[];
  /**
   * Raised ONLY by `assertCubeSolved` — the user declaring the physical cube solved. A plain
   * `resetCubeState` re-anchor is not this, and must never emit it (see `resetCubeState`).
   */
  cubeSolvedAssertion: void;
}

type Listener<T> = (payload: T) => void;

// No `extends Record<string, unknown>` constraint: an interface has no implicit index
// signature, so constraining to a Record would reject `CubeConnectionEvents` outright.
// `keyof Events` is all this needs.
class Emitter<Events> {
  // Untyped inside, fully typed at the boundary: a mapped-type store indexed by a generic key
  // fights the compiler for no benefit, and the two public signatures are what callers see.
  private readonly listeners = new Map<keyof Events, Set<(payload: never) => void>>();

  on<K extends keyof Events>(event: K, listener: Listener<Events[K]>): () => void {
    let set = this.listeners.get(event);
    if (!set) {
      set = new Set();
      this.listeners.set(event, set);
    }
    const entry = listener as (payload: never) => void;
    set.add(entry);
    return () => {
      this.listeners.get(event)?.delete(entry);
    };
  }

  emit<K extends keyof Events>(event: K, payload: Events[K]): void {
    const set = this.listeners.get(event);
    if (!set) return;
    // Copy first: a listener that unsubscribes during dispatch must not perturb the iteration.
    for (const listener of [...set]) (listener as (p: Events[K]) => void)(payload);
  }
}

export interface CubeConnectionOptions {
  transport: CubeTransport;
  macStore?: MacStore;
  /** Read live so an orientation change in Settings applies to the very next move. */
  getOrientation?: () => CubeOrientation;
  getVerboseLogging?: () => boolean;
}

export class CubeConnection {
  private readonly emitter = new Emitter<CubeConnectionEvents>();
  private readonly transport: CubeTransport;
  private readonly macStore: MacStore;
  private readonly getOrientation: () => CubeOrientation;
  private readonly getVerboseLogging: () => boolean;

  private connection: TransportConnection | null = null;
  private driver: CubeDriver | null = null;
  private stopScan: (() => Promise<void>) | null = null;
  private scanTimer: ReturnType<typeof setTimeout> | null = null;

  private _state: ConnectionState = { status: 'disconnected' };
  private _cubeState = CubeState.solved();
  private _moveCount = 0;
  private _lastMove: CubeMoveEvent | null = null;
  private _battery = 100;
  private _gyroEnabled = false;
  private _devices: DiscoveredDevice[] = [];
  private _macEntryRequired = false;

  /** Scan bound, matching the Swift 30 s timeout. An unbounded scan keeps the radio hot. */
  static readonly SCAN_TIMEOUT_MS = 30_000;

  constructor(options: CubeConnectionOptions) {
    this.transport = options.transport;
    this.macStore = options.macStore ?? new LocalStorageMacStore();
    this.getOrientation = options.getOrientation ?? (() => DEFAULT_ORIENTATION);
    this.getVerboseLogging = options.getVerboseLogging ?? (() => false);
  }

  // MARK: - Observable surface

  on = <K extends keyof CubeConnectionEvents>(
    event: K,
    listener: Listener<CubeConnectionEvents[K]>,
  ): (() => void) => this.emitter.on(event, listener);

  get state(): ConnectionState { return this._state; }
  get cubeState(): CubeState { return this._cubeState; }
  get moveCount(): number { return this._moveCount; }
  get lastMove(): CubeMoveEvent | null { return this._lastMove; }
  get battery(): number { return this._battery; }
  get gyroEnabled(): boolean { return this._gyroEnabled; }
  get devices(): readonly DiscoveredDevice[] { return this._devices; }
  get isConnected(): boolean { return this._state.status === 'connected'; }
  get supportsGyro(): boolean { return this.driver?.supportsGyro ?? false; }
  get usesManualMAC(): boolean { return this.driver?.usesManualMAC ?? false; }
  get macEntryIsRequired(): boolean { return this._macEntryRequired; }
  /** Whether this platform can list devices, or the UI must offer a chooser button instead. */
  get supportsScanning(): boolean { return this.transport.supportsScanning; }

  private setState(state: ConnectionState): void {
    this._state = state;
    this.emitter.emit('connectionState', state);
  }

  private log(message: string): void {
    this.emitter.emit('log', message);
  }

  // MARK: - Discovery

  async isAvailable(): Promise<boolean> {
    return this.transport.isAvailable();
  }

  /**
   * Start a bounded scan on platforms that support one. Web Bluetooth cannot enumerate, so the
   * web build calls `chooseDevice()` instead — see `supportsScanning`.
   */
  async startScanning(): Promise<void> {
    if (!this.transport.startScan) {
      throw new Error('This platform cannot scan; use chooseDevice() instead.');
    }
    await this.stopScanning();
    this._devices = [];
    this.emitter.emit('devices', this._devices);
    this.setState({ status: 'scanning' });
    this.log('Scanning for cubes…');

    this.stopScan = await this.transport.startScan(
      scanOptionsForAllDrivers(CubeConnection.SCAN_TIMEOUT_MS),
      (device) => {
        if (!descriptorForName(device.name)) return;
        // Merge rather than replace: manufacturer data does not necessarily ride in the first
        // advertising report, so a cube can be discovered with no MAC and volunteer one later.
        const index = this._devices.findIndex((d) => d.id === device.id);
        const merged: DiscoveredDevice = index >= 0
          ? { ...this._devices[index], ...device, manufacturerData: device.manufacturerData ?? this._devices[index].manufacturerData }
          : device;
        if (index >= 0) this._devices[index] = merged;
        else this._devices = [...this._devices, merged];
        this.emitter.emit('devices', [...this._devices]);
      },
    );

    this.scanTimer = setTimeout(() => {
      void this.stopScanning();
      if (this._devices.length === 0) {
        this.setState({ status: 'error', message: 'No cube found.' });
      } else if (this._state.status === 'scanning') {
        this.setState({ status: 'disconnected' });
      }
    }, CubeConnection.SCAN_TIMEOUT_MS);
  }

  async stopScanning(): Promise<void> {
    if (this.scanTimer) {
      clearTimeout(this.scanTimer);
      this.scanTimer = null;
    }
    const stop = this.stopScan;
    this.stopScan = null;
    await stop?.();
  }

  /** The Web Bluetooth path: hand the platform chooser to the user and connect to their pick. */
  async chooseDevice(): Promise<DiscoveredDevice | null> {
    const device = await this.transport.requestDevice(scanOptionsForAllDrivers());
    if (device) {
      this._devices = [device];
      this.emitter.emit('devices', [...this._devices]);
    }
    return device;
  }

  // MARK: - Connection

  async connect(device: DiscoveredDevice): Promise<void> {
    await this.stopScanning();

    const descriptor = descriptorForName(device.name);
    if (!descriptor) {
      this.setState({ status: 'error', message: `Unsupported cube: ${device.name ?? 'unnamed device'}` });
      return;
    }

    this.setState({ status: 'connecting', device });
    this.log(`Connecting to ${device.name} (driver ${descriptor.id})…`);

    let connection: TransportConnection;
    try {
      connection = await this.transport.connect(device.id, () => this.handleDisconnect());
    } catch (err) {
      this.setState({ status: 'error', message: err instanceof Error ? err.message : String(err) });
      return;
    }
    this.connection = connection;

    const driver = descriptor.create();
    this.driver = driver;
    driver.attach(this.driverContext(connection), this.driverDelegate(connection));
    if (device.name) driver.setDeviceName(device.name);
    driver.setStoredMAC(this.macStore.get(device.id));
    driver.setAdvertisementManufacturerData(device.manufacturerData);

    const services = await connection.discoverServices();
    this.logServices(services, descriptor.serviceUUIDs);

    this.setState({ status: 'connected', device: connection.device });
    await driver.start(services);
  }

  private driverContext(connection: TransportConnection): DriverContext {
    return {
      device: connection.device,
      platformMAC: this.transport.providesMAC ? connection.device.mac ?? null : null,
      subscribe: (s, c, h) => connection.subscribe(s, c, h),
      write: (s, c, v, r) => connection.write(s, c, v, r),
      read: (s, c) => connection.read(s, c),
    };
  }

  private driverDelegate(connection: TransportConnection): CubeDriverDelegate {
    const self = this;
    return {
      get verboseLogging() { return self.getVerboseLogging(); },
      didDecodeMoves: (wcaIndices) => self.applyDecodedMoves(wcaIndices),
      didUpdateBattery: (level) => {
        self._battery = level;
        self.emitter.emit('battery', level);
      },
      didUpdateGyroEnabled: (enabled) => {
        self._gyroEnabled = enabled;
        self.emitter.emit('gyroEnabled', enabled);
      },
      requestsGyroDisablePrompt: () => self.emitter.emit('gyroPrompt', undefined),
      needsManualMAC: (suggested) => {
        self._macEntryRequired = true;
        self.emitter.emit('macEntryRequested', { suggested, required: true });
      },
      didConfirmMAC: (mac) => {
        self.macStore.set(connection.device.id, mac);
        self.log(`Stored confirmed MAC ${mac} for this cube`);
      },
      requestsStateReset: () => self.resetCubeState(),
      log: (message) => self.log(message),
    };
  }

  /**
   * Log every service and characteristic, and note which are the driver's own.
   *
   * The Swift build additionally READS every readable characteristic on auxiliary services,
   * hunting for a MAC in Device Information. That dump is far less useful here: on Android the
   * platform hands over the real MAC directly, and on the web every service must be declared
   * in `optionalServices` before it can even be accessed. Kept as structure-only logging.
   */
  private logServices(services: TransportService[], driverServices: readonly string[]): void {
    for (const service of services) {
      const own = driverServices.some((u) => uuidsEqual(u, service.uuid));
      this.log(`Service ${service.uuid}${own ? ' (driver)' : ' (auxiliary)'}`);
      for (const c of service.characteristics) {
        const props = Object.entries(c.properties).filter(([, v]) => v).map(([k]) => k).join(',');
        this.log(`  char ${c.characteristic} [${props || 'none'}]`);
      }
    }
  }

  /**
   * Apply a packet's worth of decoded moves.
   *
   * Ordering is load-bearing and matches the Swift implementation: the tracked state is
   * mutated BEFORE each move's event is emitted, and one event fires per move rather than one
   * per packet. Solve mode's phase logic depends on both — a subscriber that sees an event
   * must be able to trust that the state already includes it.
   */
  private applyDecodedMoves(wcaIndices: number[]): void {
    const orientation = this.getOrientation();
    // Seconds, not milliseconds — see `CubeMoveEvent.timestamp`.
    const timestamp = Date.now() / 1000;
    for (const wcaIndex of wcaIndices) {
      if (wcaIndex < 0 || wcaIndex > 11) continue;
      const face = orientation.wcaPairToFace[wcaIndex >> 1];
      const power = (wcaIndex & 1) === 1 ? 2 : 0; // odd = counter-clockwise
      this._cubeState.applyMove(face, power);
      this._moveCount += 1;
      const event: CubeMoveEvent = {
        wcaIndex,
        moveString: orientation.userMoves[wcaIndex],
        timestamp,
      };
      this._lastMove = event;
      this.emitter.emit('move', event);
    }
    this.emitter.emit('cubeState', this._cubeState);
  }

  // MARK: - State control

  /**
   * Re-anchor the tracked state to solved.
   *
   * Deliberately does NOT emit `cubeSolvedAssertion`: a re-anchor is not a claim about the
   * physical cube. Training calls this at the start of every pair with the cube emphatically
   * not solved, and the Solve tab's own recovery path calls it too — which made emitting the
   * assertion here unbounded recursion (`completeSolvedCubeRecovery` → `resetCubeState` →
   * assertion → `completeSolvedCubeRecovery` → …). That blew the stack, React tore the whole
   * tree down, and the app went blank. Only `assertCubeSolved` speaks for the physical cube.
   */
  resetCubeState(): void {
    this._cubeState = CubeState.solved();
    this._moveCount = 0;
    this.emitter.emit('cubeState', this._cubeState);
  }

  /** Restore a state from an external ledger (the solve tab's off-tab move tracking). */
  restoreCubeState(state: CubeState): void {
    this._cubeState = state.clone();
    this.emitter.emit('cubeState', this._cubeState);
  }

  /**
   * The user asserts the physical cube is solved, without a move stream proving it
   * (ConnectView's "Reset cube"). Stronger than `resetCubeState`, and the only thing ledger-
   * keeping listeners may re-anchor on.
   */
  assertCubeSolved(): void {
    this.resetCubeState();
    this.emitter.emit('cubeSolvedAssertion', undefined);
  }

  setGyroscopeEnabled(enabled: boolean): void {
    this.driver?.setGyroscopeEnabled(enabled);
  }

  requestBattery(): void {
    this.driver?.requestBattery();
  }

  submitManualMAC(mac: string): void {
    this._macEntryRequired = false;
    const device = this._state.status === 'connected' ? this._state.device : null;
    if (device) this.macStore.set(device.id, mac);
    this.driver?.provideManualMAC(mac);
  }

  /** Clear the stored MAC and re-prompt — for when an entry turns out to be wrong. */
  forceManualMACEntry(): void {
    const device = this._state.status === 'connected' ? this._state.device : null;
    if (device) this.macStore.clear(device.id);
    this._macEntryRequired = false;
    this.emitter.emit('macEntryRequested', { suggested: null, required: false });
  }

  async disconnect(): Promise<void> {
    await this.stopScanning();
    const connection = this.connection;
    this.connection = null;
    await connection?.disconnect();
    this.handleDisconnect();
  }

  private handleDisconnect(): void {
    this.driver?.clear();
    this.driver = null;
    this.connection = null;
    this._gyroEnabled = false;
    this._macEntryRequired = false;
    this.setState({ status: 'disconnected' });
    this.log('Disconnected');
  }
}
