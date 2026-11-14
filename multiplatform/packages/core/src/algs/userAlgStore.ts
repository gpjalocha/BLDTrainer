/**
 * Port of `BLDTrainer/Services/UserAlgStore.swift` — the user's algs per case.
 *
 * Keys are `stateKey` case-state strings (the state the alg solves when executed from solved),
 * so the set survives lettering-scheme and buffer edits untouched. Values are full published alg
 * texts.
 *
 * Main vs alternative: the main alg is what learning mode reveals and what a reconstruction row
 * resolves to by default; alternatives are other algs the user performs for the same case. An
 * alg is never both — setting a main drops it from the alternatives.
 *
 * The Swift original was lock-guarded because background analysis tasks read it. JavaScript is
 * single-threaded, so the locking disappears; everything else is one-to-one.
 */

import { defaultKV, type SyncKV } from '../settings/kv';

const MAIN_KEY = 'userMainAlgs';
const ALT_KEY = 'userAltAlgs';
const PENDING_KEY = 'userPendingAlgChoices';

/**
 * Where a case stands in the user's alg set — the book-icon colour, in precedence order.
 * `needsInput` wins over a set main: it means something is waiting on the user.
 */
export type AlgStatus =
  /** An execution matched several published algs and the user's own do not single one out. */
  | 'needsInput'
  /** A main alg is set and nothing is waiting. */
  | 'assigned'
  /** No main alg yet. */
  | 'unassigned';

/** Sort rank for the Stats tab's status column: the actionable states come first. */
export function algStatusRank(status: AlgStatus): number {
  return status === 'needsInput' ? 0 : status === 'unassigned' ? 1 : 2;
}

function readRecord<T>(kv: SyncKV, key: string): Record<string, T> {
  const raw = kv.get(key);
  if (raw === null) return {};
  try {
    const parsed = JSON.parse(raw) as unknown;
    if (!parsed || typeof parsed !== 'object' || Array.isArray(parsed)) return {};
    return parsed as Record<string, T>;
  } catch {
    return {};
  }
}

export class UserAlgStore {
  private mainAlgs: Record<string, string>;
  private altAlgs: Record<string, string[]>;
  /**
   * caseKey -> the published algs an execution could equally well have been. Recorded when a
   * session sees an execution the user's own algs cannot attribute, and cleared the moment they
   * can. A non-null entry is therefore always UNRESOLVED, which is what makes `status` a pure
   * dictionary read safe to call per table row.
   */
  private pendingAlgs: Record<string, string[]>;

  /** Bumped on every mutation, so views can key cached work off it. */
  revision = 0;
  private listeners = new Set<() => void>();

  constructor(private kv: SyncKV = defaultKV()) {
    this.mainAlgs = readRecord<string>(kv, MAIN_KEY);
    this.altAlgs = readRecord<string[]>(kv, ALT_KEY);
    this.pendingAlgs = readRecord<string[]>(kv, PENDING_KEY);
  }

  subscribe = (l: () => void): (() => void) => {
    this.listeners.add(l);
    return () => void this.listeners.delete(l);
  };

  getRevision = (): number => this.revision;

  private persistAndNotify(): void {
    this.kv.set(MAIN_KEY, JSON.stringify(this.mainAlgs));
    this.kv.set(ALT_KEY, JSON.stringify(this.altAlgs));
    this.kv.set(PENDING_KEY, JSON.stringify(this.pendingAlgs));
    this.revision++;
    for (const l of this.listeners) l();
  }

  // MARK: - Reads

  mainAlg(caseKey: string): string | null {
    return this.mainAlgs[caseKey] ?? null;
  }

  alternatives(caseKey: string): string[] {
    return this.altAlgs[caseKey] ?? [];
  }

  /** Every alg the user performs for a case, main first. */
  allAlgs(caseKey: string): string[] {
    const alts = this.altAlgs[caseKey] ?? [];
    const main = this.mainAlgs[caseKey];
    if (main === undefined) return alts.slice();
    return [main, ...alts.filter((a) => a !== main)];
  }

  isAlternative(alg: string, caseKey: string): boolean {
    return (this.altAlgs[caseKey] ?? []).includes(alg);
  }

  allMainAlgs(): Readonly<Record<string, string>> { return this.mainAlgs; }
  allAlternatives(): Readonly<Record<string, string[]>> { return this.altAlgs; }
  allPendingChoices(): Readonly<Record<string, string[]>> { return this.pendingAlgs; }

  pendingCandidates(caseKey: string): string[] | null {
    return this.pendingAlgs[caseKey] ?? null;
  }

  status(caseKey: string): AlgStatus {
    if (this.pendingAlgs[caseKey]) return 'needsInput';
    return this.mainAlgs[caseKey] !== undefined ? 'assigned' : 'unassigned';
  }

  // MARK: - Writes

  /** Sets (or with null clears) the main alg. Main and alternative are exclusive. */
  setMainAlg(alg: string | null, caseKey: string): void {
    let changed = false;
    if (this.mainAlgs[caseKey] !== (alg ?? undefined)) {
      if (alg === null) delete this.mainAlgs[caseKey];
      else this.mainAlgs[caseKey] = alg;
      changed = true;
    }
    if (alg !== null && (this.altAlgs[caseKey] ?? []).includes(alg)) {
      const kept = this.altAlgs[caseKey]!.filter((a) => a !== alg);
      if (kept.length) this.altAlgs[caseKey] = kept; else delete this.altAlgs[caseKey];
      changed = true;
    }
    if (this.refreshPending(caseKey)) changed = true;
    if (changed) this.persistAndNotify();
  }

  /** Auto-learn entry point: records `alg` as main only when the case has none. */
  setMainIfUnset(alg: string, caseKey: string): boolean {
    if (this.mainAlgs[caseKey] !== undefined) return false;
    this.mainAlgs[caseKey] = alg;
    const kept = (this.altAlgs[caseKey] ?? []).filter((a) => a !== alg);
    if (kept.length) this.altAlgs[caseKey] = kept; else delete this.altAlgs[caseKey];
    this.refreshPending(caseKey);
    this.persistAndNotify();
    return true;
  }

  addAlternative(alg: string, caseKey: string): void {
    if (this.mainAlgs[caseKey] === alg) return;
    if ((this.altAlgs[caseKey] ?? []).includes(alg)) return;
    (this.altAlgs[caseKey] ??= []).push(alg);
    this.refreshPending(caseKey);
    this.persistAndNotify();
  }

  removeAlternative(alg: string, caseKey: string): void {
    const existing = this.altAlgs[caseKey];
    if (!existing || !existing.includes(alg)) return;
    const kept = existing.filter((a) => a !== alg);
    if (kept.length) this.altAlgs[caseKey] = kept; else delete this.altAlgs[caseKey];
    this.refreshPending(caseKey);
    this.persistAndNotify();
  }

  /** Toggles alternative status; returns whether it is an alternative afterwards. */
  toggleAlternative(alg: string, caseKey: string): boolean {
    if (this.isAlternative(alg, caseKey)) {
      this.removeAlternative(alg, caseKey);
      return false;
    }
    this.addAlternative(alg, caseKey);
    return this.isAlternative(alg, caseKey);
  }

  /**
   * "The user just performed this alg for this case": main when the case has none, an
   * alternative when it differs from the existing main.
   */
  recordUsage(alg: string, caseKey: string): void {
    if (this.setMainIfUnset(alg, caseKey)) return;
    this.addAlternative(alg, caseKey);
  }

  /**
   * "An execution matched all of these and nothing the user has recorded picks one" — the case
   * starts asking for input until they answer. Returns whether the ask was actually recorded:
   * an execution their own algs already single out settles itself instead.
   */
  requestChoice(candidates: string[], caseKey: string): boolean {
    if (candidates.length <= 1) return false;
    const existing = this.pendingAlgs[caseKey];
    if (existing && existing.length === candidates.length
        && existing.every((c, i) => c === candidates[i])) {
      return true; // already asking exactly this
    }
    this.pendingAlgs[caseKey] = candidates.slice();
    this.refreshPending(caseKey);
    const asking = this.pendingAlgs[caseKey] !== undefined;
    this.persistAndNotify();
    return asking;
  }

  /** Stops asking about a case without recording an alg for it. */
  clearChoice(caseKey: string): void {
    if (this.pendingAlgs[caseKey] === undefined) return;
    delete this.pendingAlgs[caseKey];
    this.persistAndNotify();
  }

  /**
   * Bulk import (backup restore), returning how many cases changed.
   *
   * Mains follow the auto-learn rule unless `overwriting`; alternatives always union in, minus
   * whatever ended up as the main — the two stay exclusive.
   */
  merge(
    incomingMains: Readonly<Record<string, string>>,
    incomingAlts: Readonly<Record<string, string[]>>,
    incomingPending: Readonly<Record<string, string[]>> = {},
    overwriting = false,
  ): number {
    let changed = 0;
    for (const [caseKey, alg] of Object.entries(incomingMains)) {
      const current = this.mainAlgs[caseKey];
      if (current === alg) continue;
      if (!overwriting && current !== undefined) continue;
      this.mainAlgs[caseKey] = alg;
      changed++;
    }
    for (const [caseKey, algs] of Object.entries(incomingAlts)) {
      const existing = this.altAlgs[caseKey] ?? [];
      let added = false;
      for (const alg of algs) {
        if (alg === this.mainAlgs[caseKey] || existing.includes(alg)) continue;
        existing.push(alg);
        added = true;
      }
      if (added) {
        this.altAlgs[caseKey] = existing;
        changed++;
      }
    }
    // A newly imported main may already sit in this device's alternatives.
    for (const [caseKey, main] of Object.entries(this.mainAlgs)) {
      const alts = this.altAlgs[caseKey];
      if (!alts?.includes(main)) continue;
      const kept = alts.filter((a) => a !== main);
      if (kept.length) this.altAlgs[caseKey] = kept; else delete this.altAlgs[caseKey];
    }
    // Unresolved choices union in (a case this device already asks about keeps its own list),
    // then every touched case is re-checked against the merged alg set.
    for (const [caseKey, candidates] of Object.entries(incomingPending)) {
      if (this.pendingAlgs[caseKey] !== undefined) continue;
      this.pendingAlgs[caseKey] = candidates.slice();
      changed++;
    }
    const touched = new Set([
      ...Object.keys(incomingMains), ...Object.keys(incomingAlts), ...Object.keys(incomingPending),
    ]);
    for (const caseKey of touched) if (this.refreshPending(caseKey)) changed++;
    if (changed > 0) this.persistAndNotify();
    return changed;
  }

  /**
   * Drops a case's pending question once the user's own algs answer it — exactly ONE candidate
   * is an alg they perform, so that is what the execution was. Two or more matching (a main plus
   * an equivalent alternative) stays ambiguous, since the executed moves genuinely cannot tell
   * them apart.
   */
  private refreshPending(caseKey: string): boolean {
    const candidates = this.pendingAlgs[caseKey];
    if (!candidates) return false;
    const mine: string[] = [];
    const main = this.mainAlgs[caseKey];
    if (main !== undefined && candidates.includes(main)) mine.push(main);
    for (const alt of this.altAlgs[caseKey] ?? []) {
      if (candidates.includes(alt) && !mine.includes(alt)) mine.push(alt);
    }
    if (mine.length !== 1) return false;
    delete this.pendingAlgs[caseKey];
    return true;
  }
}

let shared: UserAlgStore | null = null;

export function userAlgStore(): UserAlgStore {
  return (shared ??= new UserAlgStore());
}

export function setUserAlgStoreForTesting(instance: UserAlgStore | null): void {
  shared = instance;
}
