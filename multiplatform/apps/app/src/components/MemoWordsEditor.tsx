/**
 * The letter-pair dictionary editor — the React counterpart of `MemoDictionaryEditorView`.
 *
 * There is deliberately NO built-in dictionary: memo words are one person's private
 * associations, so shipping a default would hand every user someone else's memory. A fresh
 * install has none, and words come from here or from a CSV.
 *
 * The dictionary is keyed by DISPLAY letters — the letters the user actually memorises — so a
 * lettering-scheme edit never rewrites it.
 */

import { useMemo, useRef, useState } from 'react';
import {
  MEMO_CSV_ENCODINGS, MEMO_CSV_ENCODING_LABELS, decodeMemoWordsCSV, encodeMemoWordsCSV,
  parseMemoWordsCSV, type MemoCSVEncoding,
} from '@bld/core';
import { useSettings } from '../store/appStore';

interface ImportReport {
  added: number;
  skipped: number;
  duplicates: number;
  mode: 'merge' | 'replace';
  encoding: MemoCSVEncoding;
  /** The encoding was inferred rather than chosen by the user — changes the prompt's wording. */
  guessed: boolean;
  /** The file is not UTF-8, so its encoding can never be proven and the picker always shows. */
  ambiguous: boolean;
}

/**
 * The last imported file, kept so changing the encoding can re-run the import without making
 * the user pick the file again — and `baseline` so a re-run replays onto the dictionary as it
 * was BEFORE the import, rather than merging a second, differently-mangled copy on top.
 */
interface LastImport {
  bytes: Uint8Array;
  mode: 'merge' | 'replace';
  baseline: Record<string, string>;
}

export function MemoWordsEditor({ onClose }: { onClose: () => void }) {
  const settings = useSettings();
  const [query, setQuery] = useState('');
  const [newPair, setNewPair] = useState('');
  const [newWord, setNewWord] = useState('');
  const [report, setReport] = useState<ImportReport | null>(null);
  const [lastImport, setLastImport] = useState<LastImport | null>(null);
  const [pendingClear, setPendingClear] = useState(false);
  const fileRef = useRef<HTMLInputElement>(null);
  const [importMode, setImportMode] = useState<'merge' | 'replace'>('merge');

  const rows = useMemo(() => {
    const q = query.trim().toUpperCase();
    return Object.entries(settings.memoWords)
      .filter(([pair, word]) => !q || pair.includes(q) || word.toUpperCase().includes(q))
      .sort(([a], [b]) => a.localeCompare(b));
  }, [settings.memoWords, query]);

  const addRow = () => {
    const pair = newPair.trim().toUpperCase();
    if ([...pair].length !== 2 || !newWord.trim()) return;
    settings.setMemoWord(pair, newWord.trim());
    setNewPair('');
    setNewWord('');
  };

  /**
   * Applies one decoding of the picked file.
   *
   * Note the bytes rather than `file.text()`: that helper decodes as UTF-8 unconditionally and
   * silently substitutes U+FFFD for anything else, so a Windows-1250 CSV out of Excel imported
   * as a full set of words with every Polish character replaced.
   */
  const applyImport = (source: LastImport, forced?: MemoCSVEncoding) => {
    const decoded = decodeMemoWordsCSV(source.bytes, forced);
    const parsed = parseMemoWordsCSV(decoded.text);
    settings.memoWords = source.mode === 'replace'
      ? parsed.words
      : { ...source.baseline, ...parsed.words };
    setReport({
      added: Object.keys(parsed.words).length,
      skipped: parsed.skippedLines.length,
      duplicates: parsed.duplicatePairs.length,
      mode: source.mode,
      encoding: decoded.encoding,
      guessed: decoded.guessed,
      ambiguous: decoded.ambiguous,
    });
  };

  const onFile = async (file: File) => {
    const source: LastImport = {
      bytes: new Uint8Array(await file.arrayBuffer()),
      mode: importMode,
      baseline: { ...settings.memoWords },
    };
    setLastImport(source);
    applyImport(source);
  };

  const exportCSV = () => {
    // The leading BOM is for Excel on Windows: without it a CSV is opened in the system ANSI
    // codepage, so an exported `cegła` comes back as `cegÅ‚a` — and re-importing that file is
    // how a good dictionary turns into a broken one. Every parser here strips a BOM already.
    const blob = new Blob(
      ['\ufeff', encodeMemoWordsCSV(settings.memoWords)],
      { type: 'text/csv;charset=utf-8' },
    );
    const url = URL.createObjectURL(blob);
    const a = document.createElement('a');
    a.href = url;
    a.download = 'memo_words.csv';
    a.click();
    // Revoked on the next tick: revoking synchronously can beat the download starting.
    setTimeout(() => URL.revokeObjectURL(url), 1000);
  };

  return (
    <div className="stack">
      <section className="panel">
        <div className="row space-between">
          <h2 style={{ margin: 0 }}>Letter-pair words</h2>
          <button className="link" onClick={onClose}>Done</button>
        </div>
        <p className="hint">
          {Object.keys(settings.memoWords).length} words. Keyed by the letters you memorise, so
          editing your lettering scheme never rewrites them.
        </p>

        <div className="row">
          <input
            className="grow"
            placeholder="Search pairs or words"
            value={query}
            onChange={(e) => setQuery(e.target.value)}
          />
        </div>

        <div className="row" style={{ marginTop: 10 }}>
          <input
            className="pair-input"
            placeholder="AB"
            maxLength={2}
            value={newPair}
            onChange={(e) => setNewPair(e.target.value.toUpperCase())}
          />
          <input
            className="grow"
            placeholder="word"
            value={newWord}
            onChange={(e) => setNewWord(e.target.value)}
            onKeyDown={(e) => { if (e.key === 'Enter') addRow(); }}
          />
          <button onClick={addRow} disabled={[...newPair].length !== 2 || !newWord.trim()}>Add</button>
        </div>
      </section>

      <section className="panel">
        <h2>Import / export</h2>
        <div className="row">
          <div className="seg">
            {(['merge', 'replace'] as const).map((m) => (
              <button key={m} className={importMode === m ? 'on' : ''} onClick={() => setImportMode(m)}>
                {m === 'merge' ? 'Merge' : 'Replace'}
              </button>
            ))}
          </div>
          <button onClick={() => fileRef.current?.click()}>Import CSV…</button>
          <button onClick={exportCSV} disabled={!Object.keys(settings.memoWords).length}>
            Export CSV
          </button>
          <input
            ref={fileRef}
            type="file"
            accept=".csv,text/csv,text/plain"
            style={{ display: 'none' }}
            onChange={(e) => {
              const f = e.target.files?.[0];
              if (f) void onFile(f);
              e.target.value = '';
            }}
          />
        </div>
        <p className="hint">
          One pair per line: <code>AB,abelard</code>. Semicolons and tabs work too; header rows
          and anything that isn't a two-letter pair plus a word are skipped, not rejected.
        </p>
        {report && (
          <>
            <p className="hint ok">
              {report.mode === 'replace' ? 'Replaced with' : 'Merged'} {report.added} words
              {report.skipped ? `, skipped ${report.skipped} line(s)` : ''}
              {report.duplicates ? `, ${report.duplicates} duplicate pair(s) (last won)` : ''}.
            </p>
            {/* Named always, changeable whenever the FILE is ambiguous — not merely whenever
                this particular decode was a guess. A legacy single-byte encoding cannot be
                proven from the bytes (a wrong one reads as valid nonsense rather than an
                error), so hiding the picker after the first choice would let a first wrong
                choice become permanent. */}
            <label className="field">
              {report.guessed ? 'Read as (accented letters wrong? change this)' : 'Read as'}
              {report.ambiguous && lastImport ? (
                <select
                  value={report.encoding}
                  onChange={(e) => applyImport(lastImport, e.target.value as MemoCSVEncoding)}
                >
                  {MEMO_CSV_ENCODINGS.map((enc) => (
                    <option key={enc} value={enc}>{MEMO_CSV_ENCODING_LABELS[enc]}</option>
                  ))}
                </select>
              ) : (
                <span className="muted">{MEMO_CSV_ENCODING_LABELS[report.encoding]}</span>
              )}
            </label>
          </>
        )}
      </section>

      <section className="panel">
        <div className="memo-list">
          {rows.map(([pair, word]) => (
            <div className="memo-row" key={pair}>
              <span className="pair">{pair}</span>
              <input
                className="grow"
                value={word}
                onChange={(e) => settings.setMemoWord(pair, e.target.value)}
              />
              <button className="rm" onClick={() => settings.setMemoWord(pair, '')}>×</button>
            </div>
          ))}
          {!rows.length && (
            <p className="hint">
              {Object.keys(settings.memoWords).length
                ? 'Nothing matches that search.'
                : 'No words yet — add one above or import a CSV.'}
            </p>
          )}
        </div>
      </section>

      {Object.keys(settings.memoWords).length > 0 && (
        <section className="panel">
          {pendingClear ? (
            <div className="confirm">
              <p>Delete all {Object.keys(settings.memoWords).length} words? There is no default
                dictionary to fall back to.</p>
              <div className="row">
                <button
                  className="danger"
                  onClick={() => { settings.clearMemoWords(); setPendingClear(false); }}
                >
                  Delete all
                </button>
                <button onClick={() => setPendingClear(false)}>Cancel</button>
              </div>
            </div>
          ) : (
            <button className="danger" onClick={() => setPendingClear(true)}>Clear dictionary</button>
          )}
        </section>
      )}
    </div>
  );
}
