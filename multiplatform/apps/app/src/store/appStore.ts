/**
 * React bindings over the core stores (settings, training times, solve history).
 *
 * Same shape as `cubeStore`: `useSyncExternalStore` over each store's own subscribe/revision
 * pair. The stores are plain classes that mutate in place, so the SNAPSHOT is the revision
 * counter — returning the mutated object itself would compare equal to its previous self and
 * never re-render.
 */

import { useCallback, useEffect, useState, useSyncExternalStore } from 'react';
import {
  appSettings, defaultAsyncKV, solveTimesStorage, timesStorage,
  type AppSettings, type SolveTimesStorage, type TimesStorage,
} from '@bld/core';

export function useSettings(): AppSettings {
  const s = appSettings();
  useSyncExternalStore(s.subscribe, s.getRevision, s.getRevision);
  return s;
}

export function useTimes(): TimesStorage {
  const s = timesStorage();
  useSyncExternalStore(s.subscribe, s.getRevision, s.getRevision);
  return s;
}

export function useSolves(): SolveTimesStorage {
  const s = solveTimesStorage();
  useSyncExternalStore(s.subscribe, s.getRevision, s.getRevision);
  return s;
}

let loadPromise: Promise<void> | null = null;

/**
 * Loads the IndexedDB-backed stores once per process.
 *
 * SETTLES EVEN WHEN THE LOAD FAILS. `indexedDB.open` throws outright when a browser denies
 * access to site data (Chrome with cookies/site data blocked for the origin, some managed
 * profiles, embedded contexts) — and a rejected promise here is cached forever by the `??=`,
 * so `useStoresLoaded` never flips and the Train/Stats/Solve tabs sit on "Loading your data…"
 * for the life of the tab. A store that cannot be read is empty, which the app already
 * tolerates; a screen that never finishes loading is not.
 */
export function loadStores(): Promise<void> {
  loadPromise ??= Promise.all([timesStorage().load(), solveTimesStorage().load()])
    .then(() => undefined, () => undefined);
  return loadPromise;
}

/**
 * Whether this browser will actually keep what the app writes.
 *
 * Only meaningful after `loadStores()` has settled. False means storage is blocked, and every
 * save is a no-op — worth saying out loud before someone imports a backup into it.
 */
export async function storageIsWritable(): Promise<boolean> {
  try {
    const probe = '__bld_write_probe__';
    await defaultAsyncKV().set(probe, '1');
    await defaultAsyncKV().remove(probe);
    return true;
  } catch {
    return false;
  }
}

/**
 * True once the async stores have loaded. Settings are synchronous (localStorage), so only the
 * bulk data gates the first render of the data-driven tabs.
 */
export function useStoresLoaded(): boolean {
  const [ready, setReady] = useState(false);
  useEffect(() => {
    let live = true;
    void loadStores().then(() => { if (live) setReady(true); });
    return () => { live = false; };
  }, []);
  return ready;
}

/**
 * Flushes pending writes when the page is being hidden.
 *
 * `visibilitychange` rather than `beforeunload`: on iOS Safari and in a backgrounded WebView
 * the unload event is unreliable, and this is the one point where a debounced snapshot could
 * otherwise be lost.
 */
export function usePersistOnHide(): void {
  useEffect(() => {
    const flush = () => {
      if (document.visibilityState === 'hidden') {
        void timesStorage().flush();
        void solveTimesStorage().flush();
      }
    };
    document.addEventListener('visibilitychange', flush);
    return () => document.removeEventListener('visibilitychange', flush);
  }, []);
}

/** A `useState`-like hook whose value persists in localStorage (menu selections and the like). */
export function usePersistentState<T>(key: string, initial: T): [T, (value: T) => void] {
  const [value, setValue] = useState<T>(() => {
    try {
      const raw = localStorage.getItem(key);
      return raw === null ? initial : (JSON.parse(raw) as T);
    } catch {
      return initial;
    }
  });
  const set = useCallback((next: T) => {
    setValue(next);
    try {
      localStorage.setItem(key, JSON.stringify(next));
    } catch { /* quota / private mode — the value still lives for this session */ }
  }, [key]);
  return [value, set];
}
