/**
 * Capacitor transport — the iOS and Android app shells, over native CoreBluetooth /
 * Android BLE via `@capacitor-community/bluetooth-le`.
 *
 * This is what gives the wrapped builds a Bluetooth story on iOS, where Web Bluetooth does
 * not exist. It also gives the Android build the peripheral's real MAC, which removes the
 * entire key-guessing path for MAC-derived protocols (Moyu, GAN) — see `providesMAC`.
 *
 * The plugin is imported dynamically so the hosted web build never has to bundle a native
 * plugin it cannot use.
 */

import {
  OperationQueue,
  normalizeUUID,
  type CubeTransport,
  type DiscoveredDevice,
  type NotificationHandler,
  type ScanOptions,
  type TransportConnection,
  type TransportService,
} from '../transport';

// MARK: - Minimal plugin typings (kept local so the package has no hard dependency)

interface BleDevice {
  deviceId: string;
  name?: string;
}

interface BleScanResult {
  device: BleDevice;
  localName?: string;
  rssi?: number;
  manufacturerData?: Record<string, DataView>;
}

interface BleCharacteristic {
  uuid: string;
  properties: {
    read?: boolean;
    write?: boolean;
    writeWithoutResponse?: boolean;
    notify?: boolean;
    indicate?: boolean;
  };
}

interface BleService {
  uuid: string;
  characteristics: BleCharacteristic[];
}

interface BleClientLike {
  initialize(options?: { androidNeverForLocation?: boolean }): Promise<void>;
  isEnabled(): Promise<boolean>;
  requestDevice(options: { namePrefix?: string; services?: string[]; optionalServices?: string[] }): Promise<BleDevice>;
  requestLEScan(
    options: { services?: string[]; namePrefix?: string; allowDuplicates?: boolean },
    callback: (result: BleScanResult) => void,
  ): Promise<void>;
  stopLEScan(): Promise<void>;
  connect(deviceId: string, onDisconnect?: (deviceId: string) => void): Promise<void>;
  disconnect(deviceId: string): Promise<void>;
  getServices(deviceId: string): Promise<BleService[]>;
  startNotifications(
    deviceId: string, service: string, characteristic: string, callback: (value: DataView) => void,
  ): Promise<void>;
  stopNotifications(deviceId: string, service: string, characteristic: string): Promise<void>;
  read(deviceId: string, service: string, characteristic: string): Promise<DataView>;
  write(deviceId: string, service: string, characteristic: string, value: DataView): Promise<void>;
  writeWithoutResponse(deviceId: string, service: string, characteristic: string, value: DataView): Promise<void>;
}

let cachedClient: BleClientLike | null = null;

async function loadClient(): Promise<BleClientLike> {
  if (cachedClient) return cachedClient;
  const mod = (await import(
    /* @vite-ignore */ '@capacitor-community/bluetooth-le'
  )) as unknown as { BleClient: BleClientLike };
  cachedClient = mod.BleClient;
  // `androidNeverForLocation` declares the scan is not used to derive location, which lets the
  // app drop ACCESS_FINE_LOCATION on Android 12+. Cube scanning genuinely is not location work.
  await cachedClient.initialize({ androidNeverForLocation: true });
  return cachedClient;
}

const MAC_SHAPE = /^([0-9A-Fa-f]{2}:){5}[0-9A-Fa-f]{2}$/;

function currentPlatform(): string {
  const cap = (globalThis as { Capacitor?: { getPlatform?: () => string } }).Capacitor;
  return cap?.getPlatform?.() ?? 'web';
}

/**
 * On Android the plugin's `deviceId` IS the peripheral's Bluetooth MAC; on iOS it is a
 * host-generated UUID. Checked by shape as well as by platform, so a plugin change that
 * altered the id format degrades to "no MAC" rather than to a confidently wrong one.
 */
function macFromDeviceId(deviceId: string): string | null {
  if (currentPlatform() !== 'android') return null;
  return MAC_SHAPE.test(deviceId) ? deviceId.toLowerCase() : null;
}

/** Re-attach the 2-byte little-endian company id, matching CoreBluetooth's raw blob layout. */
function flattenManufacturerData(map: Record<string, DataView> | undefined): Uint8Array | undefined {
  if (!map) return undefined;
  const ids = Object.keys(map).map(Number).filter((n) => Number.isFinite(n)).sort((a, b) => a - b);
  if (ids.length === 0) return undefined;
  const parts: Uint8Array[] = [];
  for (const id of ids) {
    const view = map[String(id)];
    const out = new Uint8Array(2 + view.byteLength);
    out[0] = id & 0xff;
    out[1] = (id >> 8) & 0xff;
    for (let i = 0; i < view.byteLength; i++) out[2 + i] = view.getUint8(i);
    parts.push(out);
  }
  const merged = new Uint8Array(parts.reduce((n, p) => n + p.length, 0));
  let offset = 0;
  for (const p of parts) {
    merged.set(p, offset);
    offset += p.length;
  }
  return merged;
}

function toUint8(view: DataView): Uint8Array {
  return new Uint8Array(view.buffer.slice(view.byteOffset, view.byteOffset + view.byteLength));
}

function toDataView(bytes: Uint8Array): DataView {
  const copy = bytes.slice();
  return new DataView(copy.buffer);
}

class CapacitorConnection implements TransportConnection {
  private readonly queue = new OperationQueue();
  private services: TransportService[] | null = null;
  private readonly subscriptions: Array<{ service: string; characteristic: string }> = [];
  private connected = true;

  constructor(
    private readonly client: BleClientLike,
    public device: DiscoveredDevice,
  ) {}

  get isConnected(): boolean {
    return this.connected;
  }

  markDisconnected(): void {
    this.connected = false;
  }

  async discoverServices(): Promise<TransportService[]> {
    if (this.services) return this.services;
    return this.queue.run(async () => {
      const raw = await this.client.getServices(this.device.id);
      this.services = raw.map((s) => ({
        uuid: normalizeUUID(s.uuid),
        characteristics: (s.characteristics ?? []).map((c) => ({
          service: normalizeUUID(s.uuid),
          characteristic: normalizeUUID(c.uuid),
          properties: {
            read: c.properties?.read ?? false,
            write: c.properties?.write ?? false,
            writeWithoutResponse: c.properties?.writeWithoutResponse ?? false,
            notify: c.properties?.notify ?? false,
            indicate: c.properties?.indicate ?? false,
          },
        })),
      }));
      return this.services;
    });
  }

  async subscribe(service: string, characteristic: string, handler: NotificationHandler): Promise<void> {
    await this.queue.run(async () => {
      await this.client.startNotifications(
        this.device.id, normalizeUUID(service), normalizeUUID(characteristic),
        (value) => handler(toUint8(value)),
      );
      this.subscriptions.push({ service, characteristic });
    });
  }

  async write(service: string, characteristic: string, value: Uint8Array, withResponse: boolean): Promise<void> {
    await this.queue.run(async () => {
      const args: [string, string, string, DataView] = [
        this.device.id, normalizeUUID(service), normalizeUUID(characteristic), toDataView(value),
      ];
      if (withResponse) await this.client.write(...args);
      else await this.client.writeWithoutResponse(...args);
    });
  }

  async read(service: string, characteristic: string): Promise<Uint8Array> {
    return this.queue.run(async () => {
      const view = await this.client.read(this.device.id, normalizeUUID(service), normalizeUUID(characteristic));
      return toUint8(view);
    });
  }

  async disconnect(): Promise<void> {
    for (const sub of this.subscriptions.splice(0)) {
      await this.client
        .stopNotifications(this.device.id, normalizeUUID(sub.service), normalizeUUID(sub.characteristic))
        .catch(() => undefined);
    }
    this.connected = false;
    await this.client.disconnect(this.device.id).catch(() => undefined);
  }
}

export class CapacitorBleTransport implements CubeTransport {
  readonly kind = 'capacitor' as const;
  readonly supportsScanning = true;

  /**
   * Android hands over the real MAC as the device id; iOS does not. Reading it at construction
   * time is fine — a Capacitor app does not change platform mid-run.
   */
  readonly providesMAC = currentPlatform() === 'android';

  private readonly seen = new Map<string, DiscoveredDevice>();
  private connection: CapacitorConnection | null = null;

  async isAvailable(): Promise<boolean> {
    try {
      const client = await loadClient();
      return await client.isEnabled();
    } catch {
      return false;
    }
  }

  async requestDevice(options: ScanOptions): Promise<DiscoveredDevice | null> {
    const client = await loadClient();
    try {
      // The plugin's picker takes a single namePrefix, so a multi-brand pick falls back to a
      // service-filtered list. `startScan` is the path the app actually uses on native.
      const device = await client.requestDevice({
        namePrefix: options.namePrefixes.length === 1 ? options.namePrefixes[0] : undefined,
        optionalServices: options.optionalServices.map(normalizeUUID),
      });
      const discovered: DiscoveredDevice = {
        id: device.deviceId,
        name: device.name ?? null,
        mac: macFromDeviceId(device.deviceId),
      };
      this.seen.set(discovered.id, discovered);
      return discovered;
    } catch {
      return null;
    }
  }

  async startScan(
    options: ScanOptions,
    onDevice: (device: DiscoveredDevice) => void,
  ): Promise<() => Promise<void>> {
    const client = await loadClient();
    const prefixes = options.namePrefixes.map((p) => p.toUpperCase());

    await client.requestLEScan(
      {
        // Deliberately unfiltered by service: some cubes omit their primary service from the
        // advertising packet and only surface after a slow fallback when a filter is applied.
        // Duplicates are on because manufacturer data — and so a MAC — does not necessarily
        // ride in the first advertising report.
        allowDuplicates: true,
      },
      (result) => {
        const name = result.device.name ?? result.localName ?? null;
        if (!name) return;
        if (prefixes.length && !prefixes.some((p) => name.toUpperCase().startsWith(p))) return;

        const previous = this.seen.get(result.device.deviceId);
        const manufacturerData = flattenManufacturerData(result.manufacturerData) ?? previous?.manufacturerData;
        const device: DiscoveredDevice = {
          id: result.device.deviceId,
          name,
          rssi: result.rssi,
          manufacturerData,
          mac: macFromDeviceId(result.device.deviceId),
        };
        this.seen.set(device.id, device);
        onDevice(device);
      },
    );

    return async () => {
      await client.stopLEScan().catch(() => undefined);
    };
  }

  async connect(deviceId: string, onDisconnect: () => void): Promise<TransportConnection> {
    const client = await loadClient();
    await client.connect(deviceId, () => {
      this.connection?.markDisconnected();
      onDisconnect();
    });
    const known = this.seen.get(deviceId);
    const connection = new CapacitorConnection(client, {
      id: deviceId,
      name: known?.name ?? null,
      manufacturerData: known?.manufacturerData,
      mac: known?.mac ?? macFromDeviceId(deviceId),
    });
    this.connection = connection;
    return connection;
  }
}
