/**
 * The one seam that makes a single driver set run on three runtimes.
 *
 * Drivers never touch Web Bluetooth or Capacitor directly; they talk to a `CubeConnection`,
 * which talks to a `CubeTransport`. Two implementations exist:
 *
 *   - `WebBluetoothTransport`  — browsers (Chrome/Edge on desktop and Android).
 *   - `CapacitorBleTransport`  — the iOS and Android app shells, via native CoreBluetooth /
 *                                Android BLE. This is what gives the wrapped builds a BLE
 *                                story on iOS, where Web Bluetooth does not exist at all.
 *
 * Three platform differences are modelled explicitly rather than hidden, because each one
 * changes real behaviour upstream:
 *
 *   1. `providesMAC` — Android hands over the peripheral's real Bluetooth MAC. iOS and Web
 *      Bluetooth never do. When it IS available the Moyu/GAN key-guessing machinery is
 *      skipped entirely, which is the single biggest reliability difference between builds.
 *   2. `supportsScanning` — Web Bluetooth cannot enumerate; `requestDevice` opens a
 *      browser-drawn chooser and returns exactly one device. Native can run a real scan and
 *      feed a list. The UI offers a scan list where it can and a "Choose cube…" button where
 *      it cannot.
 *   3. `manufacturerCompanyIds` — a web page only receives manufacturer data for company ids
 *      it declared up front, so the ids a driver cares about have to be known before scanning.
 *      Native platforms hand over the whole blob regardless.
 */

export interface DiscoveredDevice {
  /** Platform-stable handle to pass back to `connect`. Not a MAC and not portable across platforms. */
  readonly id: string;
  readonly name: string | null;
  readonly rssi?: number;
  /**
   * Manufacturer-specific data INCLUDING the 2-byte little-endian company identifier prefix,
   * normalised to CoreBluetooth's layout on every platform (Web Bluetooth splits the company
   * id into a map key, so the web transport re-prepends it). Undefined when none was seen.
   */
  readonly manufacturerData?: Uint8Array;
  /** The peripheral's real Bluetooth MAC — Android only, null everywhere else. */
  readonly mac?: string | null;
}

export interface TransportCharacteristic {
  readonly service: string;
  readonly characteristic: string;
  readonly properties: {
    read: boolean;
    write: boolean;
    writeWithoutResponse: boolean;
    notify: boolean;
    indicate: boolean;
  };
}

export interface TransportService {
  readonly uuid: string;
  readonly characteristics: TransportCharacteristic[];
}

export type NotificationHandler = (value: Uint8Array) => void;

export interface TransportConnection {
  readonly device: DiscoveredDevice;
  readonly isConnected: boolean;

  /** All services and their characteristics. Used for driver selection and the auxiliary dump. */
  discoverServices(): Promise<TransportService[]>;

  /**
   * Subscribe to notifications. Resolves only once the subscription is actually in effect —
   * on both platforms this is a CCCD write with its own round trip, and the Moyu handshake
   * depends on not being sent inside that window (a reply landing before the subscription
   * takes effect is delivered to nobody, losing the packet that anchors the move counter).
   */
  subscribe(service: string, characteristic: string, handler: NotificationHandler): Promise<void>;

  write(service: string, characteristic: string, value: Uint8Array, withResponse: boolean): Promise<void>;

  read(service: string, characteristic: string): Promise<Uint8Array>;

  disconnect(): Promise<void>;
}

export interface ScanOptions {
  /** Device-name prefixes to accept, from the driver registry. Case-insensitive. */
  readonly namePrefixes: readonly string[];
  /** Every service UUID any driver might need access to. Web Bluetooth requires this up front. */
  readonly optionalServices: readonly string[];
  /**
   * Company identifiers whose manufacturer data the app wants. Web Bluetooth delivers
   * manufacturer data only for ids declared here; native platforms ignore this.
   *
   * Note 0x0000 (an unbound Moyu cube) — Chromium rejected that id until v130.
   */
  readonly manufacturerCompanyIds: readonly number[];
  readonly timeoutMs?: number;
}

export interface CubeTransport {
  readonly kind: 'web-bluetooth' | 'capacitor';
  /** Whether `DiscoveredDevice.mac` is populated on this platform (Android: yes). */
  readonly providesMAC: boolean;
  /** Whether `startScan` works, or the UI must fall back to `requestDevice`'s chooser. */
  readonly supportsScanning: boolean;

  isAvailable(): Promise<boolean>;

  /** Ask the platform to let the user pick one device. Resolves null if they cancelled. */
  requestDevice(options: ScanOptions): Promise<DiscoveredDevice | null>;

  /**
   * Run a real scan, reporting devices as they are seen. Only defined when
   * `supportsScanning`. Reports duplicates: manufacturer data does not necessarily ride in
   * the first advertising packet, so a cube can be discovered with no MAC and only volunteer
   * one on a later report.
   */
  startScan?(options: ScanOptions, onDevice: (device: DiscoveredDevice) => void): Promise<() => Promise<void>>;

  connect(deviceId: string, onDisconnect: () => void): Promise<TransportConnection>;
}

/**
 * A strictly serial operation queue.
 *
 * Android's GATT stack allows exactly one outstanding operation per connection — issue a read
 * while a descriptor write is in flight and the second callback simply never arrives, which
 * presents as an intermittent hang rather than an error. Both transports funnel through this
 * so the behaviour is identical everywhere and the failure mode cannot appear on one platform
 * only.
 */
export class OperationQueue {
  private tail: Promise<unknown> = Promise.resolve();

  run<T>(op: () => Promise<T>): Promise<T> {
    const result = this.tail.then(op, op);
    // Keep the chain alive even when an operation rejects, or one failure stalls everything after.
    this.tail = result.catch(() => undefined);
    return result;
  }
}

/** Normalise a UUID for comparison: lowercase, and 16-bit shorthand expanded to the full form. */
export function normalizeUUID(uuid: string): string {
  const u = uuid.toLowerCase().replace(/[{}]/g, '');
  if (u.length === 4) return `0000${u}-0000-1000-8000-00805f9b34fb`;
  if (u.length === 8) return `${u}-0000-1000-8000-00805f9b34fb`;
  return u;
}

export function uuidsEqual(a: string, b: string): boolean {
  return normalizeUUID(a) === normalizeUUID(b);
}
