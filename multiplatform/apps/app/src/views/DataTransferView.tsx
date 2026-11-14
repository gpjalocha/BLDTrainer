/**
 * Export and import — the React counterpart of `Views/DataTransferView.swift`.
 *
 * The file format is byte-compatible with the Swift app's, so a backup exported on iPhone
 * imports here and vice versa. Sections are independently pickable on both sides.
 *
 * Merge is an exact union: importing the same file twice adds nothing the second time, and
 * neither device loses what it recorded since the last exchange. Replace overwrites the selected
 * sections wholesale.
 */

import { useEffect, useRef, useState } from 'react';
import {
  BACKUP_SECTIONS, BACKUP_SECTION_DETAILS, BACKUP_SECTION_TITLES, BackupFormatError,
  appSettings, applyBackup, backupFileName, decodeBackup, encodeBackup, importReportLines,
  solveTimesStorage, timesStorage, userAlgStore, userCustomAlgStore,
  type BackupImportMode, type BackupSection, type DecodedBackup,
} from '@bld/core';
import { storageIsWritable, useStoresLoaded } from '../store/appStore';

function useSectionSet(initial: BackupSection[]) {
  const [set, setSet] = useState<Set<BackupSection>>(new Set(initial));
  const toggle = (s: BackupSection) => {
    const next = new Set(set);
    if (next.has(s)) next.delete(s); else next.add(s);
    setSet(next);
  };
  const reset = (to: Iterable<BackupSection>) => setSet(new Set(to));
  return [set, toggle, reset] as const;
}

export function DataTransferView({ onClose }: { onClose: () => void }) {
  const [exportSections, toggleExport] = useSectionSet([...BACKUP_SECTIONS]);
  const [importSections, toggleImport, resetImportSections] = useSectionSet([...BACKUP_SECTIONS]);
  const [mode, setMode] = useState<BackupImportMode>('merge');
  const [pending, setPending] = useState<DecodedBackup | null>(null);
  const [error, setError] = useState<string | null>(null);
  const [report, setReport] = useState<string[] | null>(null);
  const [dragging, setDragging] = useState(false);
  const [busy, setBusy] = useState(false);
  /**
   * The Settings tab renders without waiting for the IndexedDB stores (only the data tabs
   * gate on it), so this sheet can be open while `loadStores()` is still in flight. Importing
   * then writes into an empty in-memory store and the load lands AFTERWARDS, assigning the
   * on-disk snapshot straight over the import — a success message and no data. Waiting is a
   * fraction of a second and removes the race entirely.
   */
  const storesLoaded = useStoresLoaded();
  /**
   * Null until checked. False means the browser is refusing to keep anything this app writes —
   * Chrome with site data blocked for the origin is the usual cause, and it is worth saying
   * BEFORE someone picks a 2 MB backup, not after the import reports success over nothing.
   */
  const [canPersist, setCanPersist] = useState<boolean | null>(null);
  useEffect(() => {
    let live = true;
    void storageIsWritable().then((ok) => { if (live) setCanPersist(ok); });
    return () => { live = false; };
  }, []);
  const fileRef = useRef<HTMLInputElement>(null);

  /**
   * A file dropped anywhere while this screen is open must not navigate the tab to it.
   *
   * That is the browser default, and on a desktop it is the FIRST thing anyone tries with a
   * backup file — the app vanishes and the raw JSON takes its place, which reads exactly like
   * "the import does not work". The drop zone below handles a hit; this makes a miss a no-op
   * rather than losing the app.
   */
  useEffect(() => {
    const swallow = (e: DragEvent) => e.preventDefault();
    window.addEventListener('dragover', swallow);
    window.addEventListener('drop', swallow);
    return () => {
      window.removeEventListener('dragover', swallow);
      window.removeEventListener('drop', swallow);
    };
  }, []);

  const doExport = () => {
    const settings = appSettings();
    const store = userAlgStore();
    const file = encodeBackup(exportSections, {
      solves: solveTimesStorage().data,
      training: timesStorage().data,
      algs: {
        mainAlgs: { ...store.allMainAlgs() },
        altAlgs: { ...store.allAlternatives() },
        pendingAlgs: { ...store.allPendingChoices() },
        customAlgs: [...userCustomAlgStore().all()],
        solveOrder: settings.solveOrder,
        topColor: settings.topColor,
        frontColor: settings.frontColor,
        edgeBuffers: [...settings.edgeBuffers],
        cornerBuffers: [...settings.cornerBuffers],
        cornerLetters: { ...settings.cornerLetters },
        edgeLetters: { ...settings.edgeLetters },
        memoWords: { ...settings.memoWords },
      },
    });
    const blob = new Blob([JSON.stringify(file)], { type: 'application/json' });
    const url = URL.createObjectURL(blob);
    const a = document.createElement('a');
    a.href = url;
    a.download = backupFileName();
    a.click();
    setTimeout(() => URL.revokeObjectURL(url), 1000);
  };

  const onFile = async (file: File) => {
    setError(null);
    setReport(null);
    let text: string;
    try {
      text = await file.text();
    } catch {
      // Reading can fail on a file the OS has not actually materialised — an iCloud Drive
      // placeholder is the common one, and its error name says nothing a user can act on.
      setPending(null);
      setError(`Could not read “${file.name}”. If it lives in iCloud Drive, open it once in `
        + 'Finder so it downloads, then try again.');
      return;
    }
    try {
      const decoded = decodeBackup(text);
      // Seed the tick boxes from THIS file. The set is component state and used to survive
      // every file picked in one open sheet, so a single "let me try just settings" run left
      // solves and training silently unticked for everything imported afterwards — which
      // reads as an import that quietly does almost nothing.
      resetImportSections(decoded.sections);
      setPending(decoded);
    } catch (e) {
      setPending(null);
      setError(e instanceof BackupFormatError ? e.message : String(e));
    }
  };

  /** Shared by the file input and the drop zone — the same file, however it arrived. */
  const onDrop = (e: React.DragEvent) => {
    e.preventDefault();
    setDragging(false);
    const file = e.dataTransfer.files?.[0];
    if (file) void onFile(file);
  };

  /**
   * Hands the decoded file to the shared `applyBackup` and reports what it did.
   *
   * The try/catch is not optional: a throw anywhere in there used to leave the confirm panel
   * sitting with no message at all, indistinguishable from a dead button.
   */
  const runImport = async () => {
    if (!pending || busy || !storesLoaded) return;
    setBusy(true);
    setError(null);
    try {
      const { report: r, writeError, skipped } = await applyBackup(pending, importSections, mode);
      if (writeError) {
        setReport(null);
        setError('This browser refused to save the imported data, so nothing was kept: '
          + `${String(writeError)}. Private-browsing windows and blocked site data are the `
          + 'usual causes — try a normal window.');
        return;
      }
      setReport([
        ...importReportLines(r),
        ...skipped.map((sec) => `${BACKUP_SECTION_TITLES[sec]}: in the file, but not ticked.`),
      ]);
      setPending(null);
    } catch (e) {
      setReport(null);
      setError(`The import failed part-way through: ${String(e)}`);
    } finally {
      setBusy(false);
    }
  };

  return (
    <div className="stack">
      <section className="panel">
        <div className="row space-between">
          <h2 style={{ margin: 0 }}>Export &amp; import</h2>
          <button className="link" onClick={onClose}>Done</button>
        </div>
        <p className="hint">
          One JSON file, the same format the iOS app writes — a backup moves between your phone
          and this browser in either direction.
        </p>
      </section>

      <section className="panel">
        <h2>Export</h2>
        {BACKUP_SECTIONS.map((s) => (
          <label className="check" key={s}>
            <input type="checkbox" checked={exportSections.has(s)} onChange={() => toggleExport(s)} />
            <span>
              <strong>{BACKUP_SECTION_TITLES[s]}</strong>
              <br />
              <span className="muted small">{BACKUP_SECTION_DETAILS[s]}</span>
            </span>
          </label>
        ))}
        <button className="primary" onClick={doExport} disabled={exportSections.size === 0}>
          Export {exportSections.size} section(s)
        </button>
      </section>

      <section
        className="panel"
        onDragOver={(e) => { e.preventDefault(); setDragging(true); }}
        onDragLeave={(e) => {
          // Only when the pointer actually leaves the panel — moving between its children
          // fires dragleave on the child and would otherwise flicker the highlight off.
          if (!e.currentTarget.contains(e.relatedTarget as Node | null)) setDragging(false);
        }}
        onDrop={onDrop}
      >
        <h2>Import</h2>
        {canPersist === false && (
          <p className="hint warn-text">
            This browser is not letting the app store anything, so an import here would be lost
            on the next reload. Site data is usually blocked for the site, or this is a
            private-browsing window.
          </p>
        )}
        <div className={dragging ? 'dropzone over' : 'dropzone'}>
          Drop a backup file here, or choose one below.
        </div>
        <div className="row">
          {/* Labelled, because the two words also name the button that actually runs the
              import: an unlabelled pair of "Merge / Replace" buttons sitting above a "Merge"
              button is two things with one name, and pressing the wrong one does nothing
              visible at all. */}
          <span className="muted small">If it is already here:</span>
          <div className="seg">
            {(['merge', 'replace'] as BackupImportMode[]).map((m) => (
              <button key={m} className={mode === m ? 'on' : ''} onClick={() => setMode(m)}>
                {m === 'merge' ? 'Merge' : 'Replace'}
              </button>
            ))}
          </div>
          <button onClick={() => fileRef.current?.click()}>Choose a backup…</button>
          <input
            ref={fileRef}
            type="file"
            accept=".json,application/json"
            style={{ display: 'none' }}
            onChange={(e) => {
              const f = e.target.files?.[0];
              if (f) void onFile(f);
              e.target.value = '';
            }}
          />
        </div>
        <p className="hint">
          {mode === 'merge'
            ? 'Merge is an exact union — importing the same file twice adds nothing the second time.'
            : 'Replace throws away this device’s copy of the selected sections and takes the file’s.'}
        </p>
        {error && <p className="hint warn-text">{error}</p>}

        {pending && (
          <div className="confirm">
            <p>
              This file carries {pending.solveCount} solve(s), {pending.trainingAttemptCount}{' '}
              training attempt(s) across {pending.trainingCaseCount} case(s)
              {pending.algs ? ', and algs & settings' : ''}.
            </p>
            {BACKUP_SECTIONS.filter((s) => pending.sections.has(s)).map((s) => (
              <label className="check" key={s}>
                <input
                  type="checkbox"
                  checked={importSections.has(s)}
                  onChange={() => toggleImport(s)}
                />
                {BACKUP_SECTION_TITLES[s]}
              </label>
            ))}
            <div className="row">
              <button
                className="primary"
                onClick={() => void runImport()}
                disabled={busy || !storesLoaded}
              >
                {busy ? 'Importing…'
                  : !storesLoaded ? 'Loading your data…'
                    : mode === 'merge' ? 'Merge into my data' : 'Replace my data'}
              </button>
              <button onClick={() => setPending(null)} disabled={busy}>Cancel</button>
            </div>
          </div>
        )}

        {report && (
          <div className="confirm">
            {report.map((line) => <p key={line} className="hint ok">{line}</p>)}
          </div>
        )}
      </section>
    </div>
  );
}
