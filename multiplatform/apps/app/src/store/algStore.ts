/**
 * Lazy loading of the blddb alg database, plus React bindings over the user's alg store.
 *
 * The JSON is ~1.5 MB. It is fetched on FIRST USE rather than at startup, and imported as a URL
 * asset from the Swift app's own `Resources/` directory rather than copied into this project —
 * one file, one source of truth, and `Tools/blddb/convert_blddb.py` keeps regenerating the same
 * path for both apps.
 */

import { useEffect, useState, useSyncExternalStore } from 'react';
import { algDatabase, userAlgStore, type AlgTables, type UserAlgStore } from '@bld/core';
// Vite emits the file into the build and hands back its URL — no bundling of the contents.
import algDbUrl from '../../../../../BLDTrainer/Resources/blddb_algs.json?url';

let loadPromise: Promise<boolean> | null = null;

/** Fetches and installs the tables once. Resolves to whether the database is usable. */
export function loadAlgDatabase(): Promise<boolean> {
  loadPromise ??= (async () => {
    const db = algDatabase();
    if (db.isLoaded) return true;
    try {
      const response = await fetch(algDbUrl);
      if (!response.ok) throw new Error(`HTTP ${response.status}`);
      db.setTables((await response.json()) as AlgTables);
      return true;
    } catch (e) {
      // A missing database degrades the app rather than breaking it: alg tables show "not
      // loaded" and learning mode reveals nothing. Timing and recording are unaffected.
      console.warn('alg database unavailable:', e);
      return false;
    }
  })();
  return loadPromise;
}

/** True once the database is installed. Triggers the fetch on first use. */
export function useAlgDatabase(): boolean {
  const [ready, setReady] = useState(() => algDatabase().isLoaded);
  useEffect(() => {
    if (ready) return;
    let live = true;
    void loadAlgDatabase().then((ok) => { if (live) setReady(ok); });
    return () => { live = false; };
  }, [ready]);
  return ready;
}

export function useUserAlgs(): UserAlgStore {
  const store = userAlgStore();
  useSyncExternalStore(store.subscribe, store.getRevision, store.getRevision);
  return store;
}
