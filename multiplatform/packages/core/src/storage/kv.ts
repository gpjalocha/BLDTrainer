/**
 * Asynchronous blob storage — the web/native stand-in for the JSON files the Swift app keeps
 * in `Documents/` (`bld_times.json`, `solve_times.json`, ...).
 *
 * IndexedDB is the backing store on every target: browsers, the iOS Capacitor WebView and the
 * Android one all have it, with a quota measured in hundreds of megabytes rather than
 * localStorage's ~5 MB. A solve history with raw move streams passes 5 MB well inside a year of
 * daily use, so localStorage is only the degraded fallback (private-mode Safari, exotic
 * embedded webviews), and memory is the last resort so tests and SSR still run.
 */

export interface AsyncKV {
  get(key: string): Promise<string | null>;
  set(key: string, value: string): Promise<void>;
  remove(key: string): Promise<void>;
}

const DB_NAME = 'bldtrainer';
const STORE = 'blobs';

function openDB(): Promise<IDBDatabase> {
  return new Promise((resolve, reject) => {
    const req = indexedDB.open(DB_NAME, 1);
    req.onupgradeneeded = () => {
      if (!req.result.objectStoreNames.contains(STORE)) req.result.createObjectStore(STORE);
    };
    req.onsuccess = () => resolve(req.result);
    req.onerror = () => reject(req.error);
  });
}

function idbKV(): AsyncKV {
  let dbPromise: Promise<IDBDatabase> | null = null;
  const db = () => (dbPromise ??= openDB());

  const run = <T>(mode: IDBTransactionMode, fn: (store: IDBObjectStore) => IDBRequest<T>): Promise<T> =>
    db().then((database) => new Promise<T>((resolve, reject) => {
      const tx = database.transaction(STORE, mode);
      const req = fn(tx.objectStore(STORE));
      req.onsuccess = () => resolve(req.result);
      req.onerror = () => reject(req.error);
    }));

  return {
    get: (k) => run<string | undefined>('readonly', (s) => s.get(k)).then((v) => v ?? null),
    set: (k, v) => run('readwrite', (s) => s.put(v, k)).then(() => undefined),
    remove: (k) => run('readwrite', (s) => s.delete(k)).then(() => undefined),
  };
}

export function memoryAsyncKV(seed: Record<string, string> = {}): AsyncKV {
  const map = new Map<string, string>(Object.entries(seed));
  return {
    get: async (k) => map.get(k) ?? null,
    set: async (k, v) => void map.set(k, v),
    remove: async (k) => void map.delete(k),
  };
}

function localStorageAsyncKV(): AsyncKV {
  return {
    get: async (k) => localStorage.getItem(k),
    set: async (k, v) => void localStorage.setItem(k, v),
    remove: async (k) => void localStorage.removeItem(k),
  };
}

let shared: AsyncKV | null = null;

export function defaultAsyncKV(): AsyncKV {
  if (shared) return shared;
  if (typeof indexedDB !== 'undefined') shared = idbKV();
  else if (typeof localStorage !== 'undefined') shared = localStorageAsyncKV();
  else shared = memoryAsyncKV();
  return shared;
}

/** Test seam: replaces the process-wide store. */
export function setAsyncKVForTesting(kv: AsyncKV | null): void {
  shared = kv;
}

/**
 * Serialises writes to one key and coalesces bursts.
 *
 * The Swift stores rewrite their whole JSON file on every `record(...)`, which is fine against
 * a synchronous filesystem. Here a write is a promise, and a training session can record
 * several attempts inside one animation frame — without coalescing those become overlapping
 * transactions that can land out of order, so the newest snapshot is not necessarily the one
 * that survives.
 */
export class DebouncedWriter {
  private pending: string | null = null;
  private inFlight: Promise<void> = Promise.resolve();
  private timer: ReturnType<typeof setTimeout> | null = null;

  /**
   * The most recent write rejection, or null once a write succeeds.
   *
   * A rejection must not propagate — a failed autosave during a training session is not worth
   * taking the app down for, and every ordinary caller fires and forgets. But it must not
   * VANISH either: a browser that refuses the write (quota, private mode, blocked site data)
   * otherwise lets an import report "2612 solves added" over a store that kept none of them,
   * and the loss only shows up on the next reload. Callers that can tell the user — the backup
   * import — flush and then read this.
   */
  lastError: unknown = null;

  constructor(
    private readonly key: string,
    private readonly kv: AsyncKV,
    private readonly delayMs = 150,
  ) {}

  write(value: string): void {
    this.pending = value;
    if (this.timer !== null) return;
    this.timer = setTimeout(() => {
      this.timer = null;
      void this.flush();
    }, this.delayMs);
  }

  /** Writes any pending value immediately and resolves once the store has it. */
  flush(): Promise<void> {
    if (this.timer !== null) {
      clearTimeout(this.timer);
      this.timer = null;
    }
    const value = this.pending;
    if (value === null) return this.inFlight;
    this.pending = null;
    this.inFlight = this.inFlight.then(() => this.kv.set(this.key, value)).then(
      () => { this.lastError = null; },
      (e: unknown) => { this.lastError = e ?? new Error('write failed'); },
    );
    return this.inFlight;
  }
}
