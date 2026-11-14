/**
 * Synchronous key-value persistence — the web/native stand-in for `UserDefaults`.
 *
 * Settings are read during the first render (the orientation tables and lettering scheme are
 * needed before anything can be drawn), so this layer is deliberately synchronous.
 * `localStorage` is available in every target: browsers, the Capacitor WebView on iOS, and
 * the Android WebView. Bulk data (times, solves) does NOT come through here — it is far too
 * big for the ~5 MB localStorage budget and lives in IndexedDB (see `storage/kv.ts`).
 */
export interface SyncKV {
  get(key: string): string | null;
  set(key: string, value: string): void;
  remove(key: string): void;
}

/** In-memory store — the fallback in Node (tests, SSR) and when localStorage is unavailable. */
export function memoryKV(seed: Record<string, string> = {}): SyncKV {
  const map = new Map<string, string>(Object.entries(seed));
  return {
    get: (k) => map.get(k) ?? null,
    set: (k, v) => void map.set(k, v),
    remove: (k) => void map.delete(k),
  };
}

/**
 * localStorage, or an in-memory store when it is missing or blocked. Safari in private mode
 * historically threw on `setItem` rather than failing quietly, and a settings write must never
 * be the thing that takes the app down.
 */
export function defaultKV(): SyncKV {
  try {
    if (typeof localStorage === 'undefined') return memoryKV();
    const probe = '__bld_probe__';
    localStorage.setItem(probe, '1');
    localStorage.removeItem(probe);
  } catch {
    return memoryKV();
  }
  return {
    get: (k) => localStorage.getItem(k),
    set: (k, v) => {
      try { localStorage.setItem(k, v); } catch { /* quota / private mode — keep running */ }
    },
    remove: (k) => {
      try { localStorage.removeItem(k); } catch { /* ignore */ }
    },
  };
}
