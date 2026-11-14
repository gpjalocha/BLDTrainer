/**
 * A refused write must leave a trace.
 *
 * `DebouncedWriter` deliberately never rejects — an autosave failing mid-session is not worth
 * taking the app down for, and every ordinary caller fires and forgets. The danger is the other
 * half: with the rejection swallowed AND unrecorded, a backup import reported "2612 solves
 * added" over a store that kept none of them, and the user only found out on the next reload.
 * `lastWriteError` is what lets the import tell them instead.
 */

import { describe, expect, it } from 'vitest';
import { DebouncedWriter, memoryAsyncKV, type AsyncKV } from '../src/storage/kv';
import { SolveTimesStorage } from '../src/storage/solveTimesStorage';
import { TimesStorage } from '../src/storage/timesStorage';

/** A store that refuses every write, the way a blocked or over-quota browser does. */
function refusingKV(message = 'QuotaExceededError'): AsyncKV {
  return {
    get: async () => null,
    set: async () => { throw new Error(message); },
    remove: async () => undefined,
  };
}

describe('DebouncedWriter', () => {
  it('records a refused write instead of swallowing it', async () => {
    const w = new DebouncedWriter('k', refusingKV(), 0);
    w.write('{"a":1}');
    await w.flush();
    expect(String(w.lastError)).toContain('QuotaExceededError');
  });

  it('does not reject, so a fire-and-forget autosave cannot take the app down', async () => {
    const w = new DebouncedWriter('k', refusingKV(), 0);
    w.write('{"a":1}');
    await expect(w.flush()).resolves.toBeUndefined();
  });

  it('clears the error once a write succeeds again', async () => {
    let failing = true;
    const kv: AsyncKV = {
      get: async () => null,
      set: async () => { if (failing) throw new Error('nope'); },
      remove: async () => undefined,
    };
    const w = new DebouncedWriter('k', kv, 0);
    w.write('one');
    await w.flush();
    expect(w.lastError).not.toBeNull();

    failing = false;
    w.write('two');
    await w.flush();
    expect(w.lastError).toBeNull();
  });

  it('reports nothing when the store accepts the write', async () => {
    const w = new DebouncedWriter('k', memoryAsyncKV(), 0);
    w.write('{"a":1}');
    await w.flush();
    expect(w.lastError).toBeNull();
  });
});

describe('stores surface the failure the import has to report', () => {
  it('SolveTimesStorage.lastWriteError after a refused replaceAll', async () => {
    const s = new SolveTimesStorage(refusingKV());
    s.replaceAll({ normal: [] });
    await s.flush();
    expect(String(s.lastWriteError)).toContain('QuotaExceededError');
  });

  it('TimesStorage.lastWriteError after a refused replaceAll', async () => {
    const t = new TimesStorage(refusingKV());
    t.replaceAll({ 'corners BLD': {} });
    await t.flush();
    expect(String(t.lastWriteError)).toContain('QuotaExceededError');
  });

  it('stays null on a store that accepts writes', async () => {
    const s = new SolveTimesStorage(memoryAsyncKV());
    s.replaceAll({ normal: [] });
    await s.flush();
    expect(s.lastWriteError).toBeNull();
  });
});
