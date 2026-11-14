/**
 * Web Bluetooth transport — Chrome/Edge on desktop and Android.
 *
 * Not available in Safari or on iOS (every iOS browser is WebKit, which has never shipped
 * Web Bluetooth). The iOS and Android app builds use `CapacitorBleTransport` instead; this
 * one backs the hosted web build only.
 *
 * Types are declared locally rather than pulled from `@types/web-bluetooth` so the package
 * has no ambient dependency — the surface used here is small and stable.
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

// MARK: - Minimal Web Bluetooth typings

interface WBCharacteristic {
  uuid: string;
  properties: {
    read: boolean;
    write: boolean;
    writeWithoutResponse: boolean;
    notify: boolean;
    indicate: boolean;
  };
  value?: DataView;
  readValue(): Promise<DataView>;
  writeValueWithResponse(value: BufferSource): Promise<void>;
  writeValueWithoutResponse(value: BufferSource): Promise<void>;
  startNotifications(): Promise<WBCharacteristic>;
  stopNotifications(): Promise<WBCharacteristic>;
  addEventListener(type: 'characteristicvaluechanged', listener: (ev: Event) => void): void;
  removeEventListener(type: 'characteristicvaluechanged', listener: (ev: Event) => void): void;
}

interface WBService {
  uuid: string;
  getCharacteristics(): Promise<WBCharacteristic[]>;
}

interface WBServer {
  connected: boolean;
  connect(): Promise<WBServer>;
  disconnect(): void;
  getPrimaryServices(): Promise<WBService[]>;
}

interface WBAdvertisementEvent extends Event {
  manufacturerData?: Map<number, DataView>;
  rssi?: number;
}

interface WBDevice {
  id: string;
  name?: string;
  gatt?: WBServer;
  watchAdvertisements?(options?: { signal?: AbortSignal }): Promise<void>;
  addEventListener(type: string, listener: (ev: Event) => void): void;
  removeEventListener(type: string, listener: (ev: Event) => void): void;
}

interface WBRequestOptions {
  filters?: Array<{ namePrefix?: string; services?: string[] }>;
  optionalServices?: string[];
  optionalManufacturerData?: number[];
  acceptAllDevices?: boolean;
}

interface WBBluetooth {
  getAvailability(): Promise<boolean>;
  requestDevice(options: WBRequestOptions): Promise<WBDevice>;
}

function bluetooth(): WBBluetooth | null {
  const nav = globalThis.navigator as unknown as { bluetooth?: WBBluetooth } | undefined;
  return nav?.bluetooth ?? null;
}

/**
 * Re-attach the 2-byte little-endian company identifier that Web Bluetooth strips into the
 * map key, so `manufacturerData` has CoreBluetooth's layout on every platform and
 * `macFromManufacturerData` needs no per-platform branch.
 */
function flattenManufacturerData(map: Map<number, DataView> | undefined): Uint8Array | undefined {
  if (!map || map.size === 0) return undefined;
  // A cube advertises one structure; if several are present, concatenate in id order so the
  // result is at least deterministic (CoreBluetooth concatenates too).
  const parts: Uint8Array[] = [];
  for (const id of [...map.keys()].sort((a, b) => a - b)) {
    const view = map.get(id)!;
    const out = new Uint8Array(2 + view.byteLength);
    out[0] = id & 0xff;
    out[1] = (id >> 8) & 0xff;
    for (let i = 0; i < view.byteLength; i++) out[2 + i] = view.getUint8(i);
    parts.push(out);
  }
  const total = parts.reduce((n, p) => n + p.length, 0);
  const merged = new Uint8Array(total);
  let offset = 0;
  for (const p of parts) {
    merged.set(p, offset);
    offset += p.length;
  }
  return merged;
}

class WebBluetoothConnection implements TransportConnection {
  private readonly queue = new OperationQueue();
  private readonly chars = new Map<string, WBCharacteristic>();
  private readonly listeners = new Map<string, (ev: Event) => void>();
  private services: TransportService[] | null = null;
  private raw: WBService[] = [];

  constructor(
    private readonly wbDevice: WBDevice,
    private readonly server: WBServer,
    public device: DiscoveredDevice,
  ) {}

  get isConnected(): boolean {
    return this.server.connected;
  }

  private static key(service: string, characteristic: string): string {
    return `${normalizeUUID(service)}/${normalizeUUID(characteristic)}`;
  }

  async discoverServices(): Promise<TransportService[]> {
    if (this.services) return this.services;
    return this.queue.run(async () => {
      this.raw = await this.server.getPrimaryServices();
      const out: TransportService[] = [];
      for (const service of this.raw) {
        let characteristics: WBCharacteristic[] = [];
        try {
          characteristics = await service.getCharacteristics();
        } catch {
          // A service the page never declared in `optionalServices` throws on access. That is
          // a normal outcome of the auxiliary-service dump, not a failure worth aborting for.
          characteristics = [];
        }
        for (const c of characteristics) {
          this.chars.set(WebBluetoothConnection.key(service.uuid, c.uuid), c);
        }
        out.push({
          uuid: normalizeUUID(service.uuid),
          characteristics: characteristics.map((c) => ({
            service: normalizeUUID(service.uuid),
            characteristic: normalizeUUID(c.uuid),
            properties: {
              read: c.properties.read,
              write: c.properties.write,
              writeWithoutResponse: c.properties.writeWithoutResponse,
              notify: c.properties.notify,
              indicate: c.properties.indicate,
            },
          })),
        });
      }
      this.services = out;
      return out;
    });
  }

  private characteristic(service: string, characteristic: string): WBCharacteristic {
    const c = this.chars.get(WebBluetoothConnection.key(service, characteristic));
    if (!c) throw new Error(`characteristic ${characteristic} not found on ${service}`);
    return c;
  }

  async subscribe(service: string, characteristic: string, handler: NotificationHandler): Promise<void> {
    await this.queue.run(async () => {
      const c = this.characteristic(service, characteristic);
      const listener = (ev: Event) => {
        const target = ev.target as unknown as WBCharacteristic;
        const value = target.value;
        if (!value) return;
        handler(new Uint8Array(value.buffer, value.byteOffset, value.byteLength));
      };
      c.addEventListener('characteristicvaluechanged', listener);
      this.listeners.set(WebBluetoothConnection.key(service, characteristic), listener);
      // Resolves once the CCCD write has completed, which is the contract the Moyu handshake
      // relies on — see `TransportConnection.subscribe`.
      await c.startNotifications();
    });
  }

  async write(service: string, characteristic: string, value: Uint8Array, withResponse: boolean): Promise<void> {
    await this.queue.run(async () => {
      const c = this.characteristic(service, characteristic);
      // Honour what the cube advertises: a withResponse write to a characteristic that only
      // declares writeWithoutResponse is rejected (and silently dropped by CoreBluetooth).
      const useResponse = withResponse && c.properties.write;
      const buffer = value.slice().buffer;
      if (useResponse) await c.writeValueWithResponse(buffer);
      else await c.writeValueWithoutResponse(buffer);
    });
  }

  async read(service: string, characteristic: string): Promise<Uint8Array> {
    return this.queue.run(async () => {
      const view = await this.characteristic(service, characteristic).readValue();
      return new Uint8Array(view.buffer, view.byteOffset, view.byteLength);
    });
  }

  async disconnect(): Promise<void> {
    for (const [key, listener] of this.listeners) {
      const c = this.chars.get(key);
      c?.removeEventListener('characteristicvaluechanged', listener);
    }
    this.listeners.clear();
    if (this.server.connected) this.server.disconnect();
  }
}

export class WebBluetoothTransport implements CubeTransport {
  readonly kind = 'web-bluetooth' as const;
  /** Web Bluetooth never exposes a MAC — `navigator.bluetooth` device ids are origin-scoped hashes. */
  readonly providesMAC = false;
  /**
   * `navigator.bluetooth.requestLEScan()` is behind a flag in every shipping browser, so the
   * web build uses the chooser rather than a scan list. This is a UX difference the Connect
   * screen branches on, not something to paper over.
   */
  readonly supportsScanning = false;

  private readonly devices = new Map<string, WBDevice>();
  private readonly advertisementData = new Map<string, Uint8Array>();

  async isAvailable(): Promise<boolean> {
    const bt = bluetooth();
    if (!bt) return false;
    try {
      return await bt.getAvailability();
    } catch {
      return false;
    }
  }

  async requestDevice(options: ScanOptions): Promise<DiscoveredDevice | null> {
    const bt = bluetooth();
    if (!bt) throw new Error('Web Bluetooth is not available in this browser.');

    let device: WBDevice;
    try {
      device = await bt.requestDevice({
        filters: options.namePrefixes.map((namePrefix) => ({ namePrefix })),
        optionalServices: options.optionalServices.map(normalizeUUID),
        // Without this the page receives no manufacturer data at all, and with it the MAC a
        // Moyu/GAN cube advertises becomes readable — the only measured key source on the web.
        optionalManufacturerData: [...options.manufacturerCompanyIds],
      });
    } catch (err) {
      // The chooser being dismissed is a NotFoundError, which is a cancel, not a failure.
      if (err instanceof Error && err.name === 'NotFoundError') return null;
      throw err;
    }

    this.devices.set(device.id, device);
    await this.captureAdvertisement(device);

    return {
      id: device.id,
      name: device.name ?? null,
      manufacturerData: this.advertisementData.get(device.id),
      mac: null,
    };
  }

  /**
   * Listen for one advertisement to pick up manufacturer data.
   *
   * Best-effort and deliberately time-boxed: `watchAdvertisements` is not implemented
   * everywhere, and a cube that advertises no manufacturer data would otherwise hang the
   * connect flow waiting for something that will never arrive. A missing MAC is recoverable
   * (the driver falls back to guessing, then to asking); a stalled connect is not.
   */
  private async captureAdvertisement(device: WBDevice, timeoutMs = 3000): Promise<void> {
    if (typeof device.watchAdvertisements !== 'function') return;
    const controller = new AbortController();
    const done = new Promise<void>((resolve) => {
      const onAdvertisement = (ev: Event) => {
        const data = flattenManufacturerData((ev as WBAdvertisementEvent).manufacturerData);
        if (data) this.advertisementData.set(device.id, data);
        device.removeEventListener('advertisementreceived', onAdvertisement);
        resolve();
      };
      device.addEventListener('advertisementreceived', onAdvertisement);
      setTimeout(() => {
        device.removeEventListener('advertisementreceived', onAdvertisement);
        resolve();
      }, timeoutMs);
    });
    try {
      await device.watchAdvertisements({ signal: controller.signal });
      await done;
    } catch {
      // Unsupported or refused — fall through with no manufacturer data.
    } finally {
      controller.abort();
    }
  }

  async connect(deviceId: string, onDisconnect: () => void): Promise<TransportConnection> {
    const device = this.devices.get(deviceId);
    if (!device?.gatt) throw new Error('unknown device — call requestDevice first');

    const handler = () => onDisconnect();
    device.addEventListener('gattserverdisconnected', handler);

    const server = await device.gatt.connect();
    return new WebBluetoothConnection(device, server, {
      id: device.id,
      name: device.name ?? null,
      manufacturerData: this.advertisementData.get(device.id),
      mac: null,
    });
  }
}
