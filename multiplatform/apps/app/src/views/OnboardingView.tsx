/**
 * First-run setup guide — the React counterpart of `BLDTrainer/Views/OnboardingView.swift`.
 *
 * The handful of questions the app cannot answer for a new user, asked once in the order they
 * depend on each other. Everything here also lives in the Settings tab, reached through the same
 * controls (`BufferListEditor`, `OrientationRows`, `LetterSchemeEditor`, `MemoWordsEditor`), so
 * there is no second source of truth and no apply step: each answer is written to `AppSettings`
 * immediately. Leaving early therefore keeps whatever was answered; only reaching the end (or
 * pressing Skip) sets `hasCompletedOnboarding`, so an interrupted setup is offered again.
 *
 * Why it is worth interrupting a first launch for, on the web more than on the phone: the
 * defaults behind these questions are one particular solver's — a full nine-buffer edge float
 * order and a personal lettering scheme — and a wrong buffer or orientation does not fail
 * loudly. It quietly mislabels every reconstruction. A browser tab has no install ritual to
 * suggest looking at Settings first, so without this the defaults are simply what the app is.
 */

import { useEffect, useRef, useState } from 'react';
import {
  BACKUP_SECTION_TITLES, BackupFormatError, DEFAULT_CORNER_BUFFERS, DEFAULT_EDGE_BUFFERS,
  applyBackup, decodeBackup, importReportLines, type DecodedBackup, type SolveOrder,
} from '@bld/core';
import { useSettings, useStoresLoaded } from '../store/appStore';
import { CubeNet } from '../components/CubeNet';
import { BufferListEditor, OrientationRows } from '../components/SettingsControls';
import { LetterSchemeEditor } from '../components/LetterSchemeEditor';
import { MemoWordsEditor } from '../components/MemoWordsEditor';

const STEPS = [
  'welcome', 'source', 'method', 'edgeBuffers', 'cornerBuffers',
  'orientation', 'lettering', 'memoWords', 'ready',
] as const;
type Step = (typeof STEPS)[number];

const TITLES: Record<Step, string> = {
  welcome: 'Welcome',
  source: 'Set up',
  method: 'Solving order',
  edgeBuffers: 'Edge buffers',
  cornerBuffers: 'Corner buffers',
  orientation: 'Solving orientation',
  lettering: 'Lettering scheme',
  memoWords: 'Letter-pair words',
  ready: 'All set',
};

const SOLVED_FACELETS =
  'UUUUUUUUURRRRRRRRRFFFFFFFFFDDDDDDDDDLLLLLLLLLBBBBBBBBB';

const SOLVE_ORDER_DETAIL: Record<SolveOrder, string> = {
  ceec: 'Corners, edges, edges, corners — you finish on a corner last target plus an edge swap.',
  ecce: 'Edges, corners, corners, edges — you finish on an edge last target plus a corner swap.',
};

export function OnboardingView() {
  const settings = useSettings();
  const [step, setStep] = useState<Step>('welcome');
  const [sheet, setSheet] = useState<'none' | 'letters' | 'memo'>('none');
  /**
   * What an import took, held here rather than in `SourceStep` because the step that SHOWS it
   * is the summary — and the fork unmounts the moment the import succeeds.
   */
  const [importReport, setImportReport] = useState<string[] | null>(null);

  const index = STEPS.indexOf(step);
  const go = (delta: number) => {
    const next = STEPS[index + delta];
    if (next) setStep(next);
  };
  const finish = () => { settings.hasCompletedOnboarding = true; };

  // The sub-editors are the Settings tab's own full-screen sheets, used unchanged — same state,
  // same controls, one implementation.
  if (sheet === 'letters') return <LetterSchemeEditor onClose={() => setSheet('none')} />;
  if (sheet === 'memo') return <MemoWordsEditor onClose={() => setSheet('none')} />;

  return (
    <div className="stack onboard">
      <section className="panel">
        <div className="row space-between">
          <h2 style={{ margin: 0 }}>{TITLES[step]}</h2>
          {step !== 'ready' && (
            <button className="link" onClick={finish}>Skip setup</button>
          )}
        </div>
      </section>

      {step === 'welcome' && <WelcomeStep />}
      {step === 'source' && (
        <SourceStep
          onImported={(lines) => { setImportReport(lines); setStep('ready'); }}
          onSetUpHere={() => go(1)}
        />
      )}
      {step === 'method' && <MethodStep />}
      {step === 'edgeBuffers' && <BufferStep type="edge" />}
      {step === 'cornerBuffers' && <BufferStep type="corner" />}
      {step === 'orientation' && <OrientationStep />}
      {step === 'lettering' && <LetteringStep onEdit={() => setSheet('letters')} />}
      {step === 'memoWords' && <MemoStep onEdit={() => setSheet('memo')} />}
      {step === 'ready' && <ReadyStep importReport={importReport} />}

      <div className="onboard-nav">
        <div className="onboard-dots">
          {STEPS.map((s, i) => (
            <span
              key={s}
              className={`dot${s === step ? ' on' : i < index ? ' done' : ''}`}
            />
          ))}
        </div>
        <div className="row">
          {step !== 'welcome' && <button onClick={() => go(-1)}>Back</button>}
          {/* The fork step is answered by its own two cards, so it has no Continue — a third
              "just go on" button there would be a silent third answer. */}
          {step !== 'source' && (
            <button
              className="primary grow"
              onClick={() => (step === 'ready' ? finish() : go(1))}
            >
              {step === 'ready' ? 'Start training' : 'Continue'}
            </button>
          )}
        </div>
      </div>
    </div>
  );
}

function WelcomeStep() {
  return (
    <section className="panel">
      <p>
        BLDTrainer times and reconstructs blindfolded solves on a Bluetooth smart cube.
      </p>
      <div className="callout">
        <h3>Built around 3-style</h3>
        <p>
          Training, stats and the automatic solve reconstruction all assume you solve with
          commutators — corner and edge 3-cycles from a buffer, plus parity, twists and LTCT.
        </p>
      </div>
      <div className="callout warn">
        <h3>Using another method?</h3>
        <p>
          Old Pochmann, M2, 3OP and friends work fine for the timer and your solve history —
          but the reconstruction reads a solve as a sequence of 3-style algs, so what it shows
          you may not match what you actually did on the cube.
        </p>
      </div>
      <p className="hint">
        The next few screens set up the things the app can&rsquo;t guess: your solving order,
        buffers, orientation and lettering. You can change any of them later in the Settings
        tab.
      </p>
    </section>
  );
}

/**
 * Fork: answer the next six screens, or take everything from a backup exported by another
 * device. Importing lands straight on the summary — those screens have nothing left to ask.
 */
function SourceStep(
  { onImported, onSetUpHere }:
  { onImported: (report: string[]) => void; onSetUpHere: () => void },
) {
  const [pending, setPending] = useState<DecodedBackup | null>(null);
  const [error, setError] = useState<string | null>(null);
  const [dragging, setDragging] = useState(false);
  const [busy, setBusy] = useState(false);
  /**
   * This screen is shown at app start, which is exactly when `loadStores()` is still in flight —
   * so the race matters more here than anywhere else. Importing into a not-yet-loaded store
   * writes to an empty in-memory copy, and the load then lands ON TOP of it: a success message
   * over nothing at all.
   */
  const storesLoaded = useStoresLoaded();
  const fileRef = useRef<HTMLInputElement>(null);

  /**
   * A file dropped anywhere while this screen is open must not navigate the tab to it. That is
   * the browser default, and on a desktop it is the first thing anyone tries with a backup file:
   * the app vanishes and the raw JSON takes its place, which reads exactly like a broken import.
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

  const onFile = async (file: File) => {
    setError(null);
    let text: string;
    try {
      text = await file.text();
    } catch {
      // An iCloud Drive placeholder the OS has not materialised is the common one, and its
      // error name says nothing anybody can act on.
      setPending(null);
      setError(`Could not read “${file.name}”. If it lives in iCloud Drive, open it once so it `
        + 'downloads, then try again.');
      return;
    }
    try {
      const decoded = decodeBackup(text);
      if (!decoded.sections.size) {
        setPending(null);
        setError(`“${file.name}” is a BLDTrainer backup but carries no data.`);
        return;
      }
      setPending(decoded);
    } catch (e) {
      setPending(null);
      setError(e instanceof BackupFormatError ? e.message : String(e));
    }
  };

  /**
   * Applies every section the file carries, in REPLACE mode.
   *
   * Replace is right here and only here: this device is being set up for the first time, so
   * there is nothing of its own to preserve, and a merge would leave the shipped default buffers
   * and lettering fighting the imported ones — which is the whole problem this guide exists to
   * solve.
   */
  const runImport = async () => {
    if (!pending || busy || !storesLoaded) return;
    setBusy(true);
    setError(null);
    try {
      const { report, writeError } = await applyBackup(pending, pending.sections, 'replace');
      if (writeError) {
        setError('This browser refused to save the imported data, so nothing was kept: '
          + `${String(writeError)}. Private-browsing windows and blocked site data are the usual `
          + 'causes — try a normal window.');
        return;
      }
      onImported(importReportLines(report));
    } catch (e) {
      setError(`The import failed part-way through: ${String(e)}`);
    } finally {
      setBusy(false);
    }
  };

  return (
    <section
      className="panel"
      onDragOver={(e) => { e.preventDefault(); setDragging(true); }}
      onDragLeave={(e) => {
        if (!e.currentTarget.contains(e.relatedTarget as Node | null)) setDragging(false);
      }}
      onDrop={(e) => {
        e.preventDefault();
        setDragging(false);
        const file = e.dataTransfer.files?.[0];
        if (file) void onFile(file);
      }}
    >
      <p>Have you used BLDTrainer on another device?</p>

      <div className="choice-card">
        <h3>Import my configuration</h3>
        <p className="muted">
          A backup exported from your phone (Settings → Data → Export &amp; import data), or from
          another browser. Everything it carries comes across — solving order, buffers,
          orientation, lettering, memo words, algs, and any solves and training times in the
          file.
        </p>
        <div className={dragging ? 'dropzone over' : 'dropzone'}>
          Drop a backup file here, or choose one below.
        </div>
        {/* A real button driving a hidden input, as in `DataTransferView`: a bare file input
            is unstyleable and reads as a foreign object, and hiding one inside a label leaves
            nothing a keyboard can focus. */}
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
        {error && <p className="hint warn-text">{error}</p>}
        {pending && (
          <div className="confirm">
            <p>
              This file carries {pending.solveCount} solve(s), {pending.trainingAttemptCount}{' '}
              training attempt(s) across {pending.trainingCaseCount} case(s)
              {pending.algs ? ', and algs & settings' : ''}.
            </p>
            <p className="muted small">
              Taking:{' '}
              {[...pending.sections].map((s) => BACKUP_SECTION_TITLES[s]).join(', ').toLowerCase()}
              . This device has nothing of its own yet, so the file replaces the defaults outright.
            </p>
            <div className="row">
              <button
                className="primary"
                onClick={() => void runImport()}
                disabled={busy || !storesLoaded}
              >
                {busy ? 'Importing…' : !storesLoaded ? 'Loading…' : 'Import everything'}
              </button>
              <button onClick={() => setPending(null)} disabled={busy}>Cancel</button>
            </div>
          </div>
        )}
      </div>

      <button className="choice-card as-button" onClick={onSetUpHere}>
        <h3>Set up on this device</h3>
        <p className="muted">
          Answer six short questions. Takes about a minute, and everything can be changed later
          in Settings.
        </p>
      </button>
    </section>
  );
}

function MethodStep() {
  const settings = useSettings();
  return (
    <section className="panel">
      <p>Which order do you solve in?</p>
      <div className="seg seg-wide">
        {(['ceec', 'ecce'] as SolveOrder[]).map((o) => (
          <button
            key={o}
            className={settings.solveOrder === o ? 'on' : ''}
            onClick={() => { settings.solveOrder = o; }}
          >
            {o.toUpperCase()}
          </button>
        ))}
      </div>
      <p className="hint">{SOLVE_ORDER_DETAIL[settings.solveOrder]}</p>
      <p className="hint">
        This decides where parity lands, which parity cases you train, and when the Solve tab
        flags a scramble as having parity.
      </p>
    </section>
  );
}

function BufferStep({ type }: { type: 'edge' | 'corner' }) {
  const isEdge = type === 'edge';
  const defaults = isEdge ? DEFAULT_EDGE_BUFFERS : DEFAULT_CORNER_BUFFERS;
  return (
    <section className="panel">
      <p>{isEdge ? 'Which edge buffers do you use?' : 'Which corner buffers do you use?'}</p>
      <BufferListEditor type={type} />
      <p className="hint">
        List them in the order you float to them — the first chip is your main buffer, the rest
        are the ones you break into, in order. ⟳ rotates which sticker faces you (UF → FU), ↑↓
        reorder, × removes.
      </p>
      {/* The shipped lists are a full float order, so a user who floats less than that starts
          with buffers they never use — and every later buffer's training cases are cut down by
          the pieces of the ones before it. Trimming matters more than adding here, which the
          chips' own affordances do not hint at. */}
      <p className="hint warn-text">
        {isEdge
          ? `What's there now is a full float order (${defaults.length} buffers). If you only ever `
            + `shoot from ${defaults[0]}, remove the others — a buffer left in the list takes its `
            + 'pieces out of the earlier buffers’ training cases.'
          : `What's there now is ${defaults.join(' → ')}. If you only ever shoot from `
            + `${defaults[0]}, remove the other — a buffer left in the list takes its pieces out `
            + 'of the earlier buffers’ training cases.'}
      </p>
    </section>
  );
}

function OrientationStep() {
  const settings = useSettings();
  return (
    <section className="panel">
      <p>How do you hold the cube?</p>
      <OrientationRows />
      <div className="net-preview">
        <CubeNet facelets={SOLVED_FACELETS} orientation={settings.orientation} />
      </div>
      <p className="hint">
        Pick the colours on top and in front while you solve. The cube reports its moves in its
        own fixed frame, so this is what turns them into the moves you actually made — get it
        wrong and every recorded move is on the wrong face.
      </p>
      <p className="hint">Front can&rsquo;t be the top colour or its opposite.</p>
    </section>
  );
}

function LetteringStep({ onEdit }: { onEdit: () => void }) {
  return (
    <section className="panel">
      <p>Which letters do you use?</p>
      <button onClick={onEdit}>Check the lettering scheme…</button>
      <p className="hint">
        Every corner and edge sticker carries a letter — this is what training pairs, stats rows
        and reconstructions are labelled with. The editor draws the whole scheme on a cube net,
        and offers Speffz and Chichu as one-tap starting points.
      </p>
      <p className="hint">
        Editing letters never touches recorded times: your history stays attached to the physical
        cases, not to the letters.
      </p>
    </section>
  );
}

function MemoStep({ onEdit }: { onEdit: () => void }) {
  const settings = useSettings();
  const count = Object.keys(settings.memoWords).length;
  return (
    <section className="panel">
      <p>Your memo words</p>
      <button onClick={onEdit}>Edit or import words…</button>
      <p className="hint">
        {count === 0
          ? 'No words yet — memo words are personal, so the app ships without any. A case with no '
            + 'word just shows its letters, so you can skip this and add or import your own any '
            + 'time from Settings.'
          : `${count} pairs currently have a word. You can add or import more any time from `
            + 'Settings.'}
      </p>
      <p className="hint">
        The editor imports a CSV of <code>AB,abelard</code> lines — semicolon- and tab-separated
        files work too, and a header row is skipped.
      </p>
    </section>
  );
}

function ReadyStep({ importReport }: { importReport: string[] | null }) {
  const settings = useSettings();
  return (
    <section className="panel">
      <h3 className="ok-heading">You&rsquo;re set up.</h3>
      {importReport?.map((line) => <p key={line} className="hint ok">{line}</p>)}
      <dl className="onboard-summary">
        <SummaryRow k="Solving order" v={settings.solveOrder.toUpperCase()} />
        <SummaryRow k="Edge buffers" v={settings.edgeBuffers.join(' → ')} />
        <SummaryRow k="Corner buffers" v={settings.cornerBuffers.join(' → ')} />
        <SummaryRow k="Orientation" v={`${settings.topColor} top, ${settings.frontColor} front`} />
        <SummaryRow k="Memo words" v={`${Object.keys(settings.memoWords).length} pairs`} />
      </dl>
      <p className="hint">
        Next: open the Connect tab and pair your smart cube. Everything here can be changed later
        in the Settings tab, and you can walk through this guide again from Settings → Run setup
        guide.
      </p>
    </section>
  );
}

function SummaryRow({ k, v }: { k: string; v: string }) {
  return (
    <div className="summary-row">
      <dt>{k}</dt>
      <dd>{v}</dd>
    </div>
  );
}
