/**
 * Port of `BLDTrainer/Services/UserCustomAlgStore.swift` — the user's own algs, keyed for lookup
 * exactly like published blddb entries.
 *
 * Because the blddb join key is invariant to notation, matching only ever uses `rawKey`: the
 * slice/wide/regrip choices in `display` are cosmetic and can never break a lookup.
 *
 * NOTE: the *editor* that captures a custom alg on the cube (`AddCustomAlgView` and the spelling
 * engine behind it) is not ported yet. This store is here because it also carries backup payload
 * — without it, importing a backup from the Swift app would silently drop the user's own algs.
 */

import { defaultKV, type SyncKV } from '../settings/kv';
import { algDatabase, type AlgDBTable, type AlgDatabase } from './algDatabase';

export interface CustomAlgEntry {
  /** The `AlgDBTable` the case belongs to, so it merges into the right lookup table. */
  table: string;
  /** `canonicalRawMoveKey` of the executed outer moves — what the cube reported. */
  rawKey: string;
  /** `stateKey` of the case it solves. */
  stateKey: string;
  /** The pretty, slice/wide/regrip-annotated string the user built. */
  display: string;
}

const STORAGE_KEY = 'userCustomAlgs';

function sameEntry(a: CustomAlgEntry, b: CustomAlgEntry): boolean {
  return a.table === b.table && a.rawKey === b.rawKey
    && a.stateKey === b.stateKey && a.display === b.display;
}

export class UserCustomAlgStore {
  private entries: CustomAlgEntry[];
  revision = 0;
  private listeners = new Set<() => void>();

  constructor(private kv: SyncKV = defaultKV(), private db: AlgDatabase = algDatabase()) {
    const raw = kv.get(STORAGE_KEY);
    let decoded: CustomAlgEntry[] = [];
    try {
      if (raw !== null) {
        const parsed = JSON.parse(raw) as unknown;
        if (Array.isArray(parsed)) decoded = parsed as CustomAlgEntry[];
      }
    } catch { /* a corrupt list is treated as empty rather than taking the app down */ }
    this.entries = decoded;
  }

  subscribe = (l: () => void): (() => void) => {
    this.listeners.add(l);
    return () => void this.listeners.delete(l);
  };

  getRevision = (): number => this.revision;

  all(): readonly CustomAlgEntry[] { return this.entries; }

  entriesForState(stateKey: string): CustomAlgEntry[] {
    return this.entries.filter((e) => e.stateKey === stateKey);
  }

  private persist(): void {
    this.kv.set(STORAGE_KEY, JSON.stringify(this.entries));
    this.revision++;
    for (const l of this.listeners) l();
  }

  /**
   * Re-injects every stored entry into the alg tables. Called after the database loads, so
   * custom algs survive a relaunch and behave like published ones in every lookup path.
   */
  injectAll(): void {
    for (const entry of this.entries) {
      this.db.injectCustom({
        table: entry.table as AlgDBTable,
        rawKey: entry.rawKey,
        stateKey: entry.stateKey,
        display: entry.display,
      });
    }
  }

  add(entry: CustomAlgEntry): void {
    if (this.entries.some((e) => sameEntry(e, entry))) return;
    this.entries.push(entry);
    this.db.injectCustom({
      table: entry.table as AlgDBTable,
      rawKey: entry.rawKey,
      stateKey: entry.stateKey,
      display: entry.display,
    });
    this.persist();
  }

  /** Union by value (backup import); returns how many were new. */
  merge(incoming: readonly CustomAlgEntry[]): number {
    const fresh: CustomAlgEntry[] = [];
    for (const entry of incoming) {
      if (this.entries.some((e) => sameEntry(e, entry))) continue;
      this.entries.push(entry);
      fresh.push(entry);
    }
    if (!fresh.length) return 0;
    for (const entry of fresh) {
      this.db.injectCustom({
        table: entry.table as AlgDBTable,
        rawKey: entry.rawKey,
        stateKey: entry.stateKey,
        display: entry.display,
      });
    }
    this.persist();
    return fresh.length;
  }

  replaceAll(entries: readonly CustomAlgEntry[]): void {
    this.entries = entries.slice();
    this.injectAll();
    this.persist();
  }
}

let shared: UserCustomAlgStore | null = null;

export function userCustomAlgStore(): UserCustomAlgStore {
  return (shared ??= new UserCustomAlgStore());
}

export function setUserCustomAlgStoreForTesting(instance: UserCustomAlgStore | null): void {
  shared = instance;
}
