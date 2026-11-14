/**
 * Per-peripheral MAC persistence — the counterpart of `BluetoothManager.storedMAC(for:)`.
 *
 * A MAC that has been PROVEN (or typed by the user) is remembered so the next connection
 * starts from a known key rather than repeating the candidate search. Keyed by the platform's
 * device id, which is stable per install on every platform but is NOT portable between them —
 * which is why this is deliberately excluded from backup export.
 */
export interface MacStore {
  get(deviceId: string): string | null;
  set(deviceId: string, mac: string): void;
  clear(deviceId: string): void;
}

const PREFIX = 'cubeMAC.';

export class LocalStorageMacStore implements MacStore {
  private readonly memory = new Map<string, string>();

  private get storage(): Storage | null {
    try {
      return globalThis.localStorage ?? null;
    } catch {
      // Storage can throw outright in a partitioned or blocked context.
      return null;
    }
  }

  get(deviceId: string): string | null {
    return this.storage?.getItem(PREFIX + deviceId) ?? this.memory.get(deviceId) ?? null;
  }

  set(deviceId: string, mac: string): void {
    this.memory.set(deviceId, mac);
    try {
      this.storage?.setItem(PREFIX + deviceId, mac);
    } catch {
      // Quota or private-mode failures fall back to the in-memory copy for this session.
    }
  }

  clear(deviceId: string): void {
    this.memory.delete(deviceId);
    try {
      this.storage?.removeItem(PREFIX + deviceId);
    } catch {
      // ignore
    }
  }
}
