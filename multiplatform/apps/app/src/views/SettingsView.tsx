/**
 * The Settings tab — the React counterpart of `Views/SettingsView.swift`.
 *
 * Solve order, solving orientation, buffer lists, lettering scheme and the memo dictionary.
 * Every control writes straight through to `AppSettings`, which persists synchronously and
 * rebuilds its derived tables before the re-render — there is no draft state and no apply step.
 */

import { useMemo, useState } from 'react';
import {
  CUBE_COLORS, DEFAULT_CORNER_BUFFERS, DEFAULT_EDGE_BUFFERS, type SolveOrder,
} from '@bld/core';
import { useSettings } from '../store/appStore';
import { CubeNet } from '../components/CubeNet';
import { BufferListEditor, OrientationRows } from '../components/SettingsControls';
import { LetterSchemeEditor } from '../components/LetterSchemeEditor';
import { MemoWordsEditor } from '../components/MemoWordsEditor';
import { DataTransferView } from './DataTransferView';

export function SettingsView() {
  const settings = useSettings();
  const [sheet, setSheet] = useState<'none' | 'letters' | 'memo' | 'data'>('none');

  const solvedFacelets = useMemo(() => 'UUUUUUUUURRRRRRRRRFFFFFFFFFDDDDDDDDDLLLLLLLLLBBBBBBBBB', []);

  if (sheet === 'letters') return <LetterSchemeEditor onClose={() => setSheet('none')} />;
  if (sheet === 'memo') return <MemoWordsEditor onClose={() => setSheet('none')} />;
  if (sheet === 'data') return <DataTransferView onClose={() => setSheet('none')} />;

  return (
    <div className="stack">
      <section className="panel">
        <h2>Solving order</h2>
        <div className="seg">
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
        <p className="hint">
          Which piece type you execute first. It decides where parity is felt during memo, and
          which parity cases the trainer offers.
        </p>
      </section>

      <section className="panel">
        <h2>Buffers</h2>
        <p className="hint">
          In execution order — the first is your main buffer. A buffer's cases exclude every
          earlier buffer's piece, so trim this to what you actually float.
        </p>
        <h3>Edges</h3>
        <BufferListEditor type="edge" />
        <h3>Corners</h3>
        <BufferListEditor type="corner" />
        <button
          className="link"
          onClick={() => {
            settings.edgeBuffers = DEFAULT_EDGE_BUFFERS.slice();
            settings.cornerBuffers = DEFAULT_CORNER_BUFFERS.slice();
          }}
        >
          Reset to defaults
        </button>
      </section>

      <section className="panel">
        <h2>Solving orientation</h2>
        <OrientationRows />
        <div className="net-preview">
          <CubeNet facelets={solvedFacelets} orientation={settings.orientation} />
        </div>
        <p className="hint">
          Change this only while the cube is solved — it redefines how hardware moves map to
          your frame.
        </p>
      </section>

      <section className="panel">
        <h2>Lettering &amp; memo</h2>
        <button onClick={() => setSheet('letters')}>Lettering scheme…</button>
        <button onClick={() => setSheet('memo')}>
          Letter-pair words… ({Object.keys(settings.memoWords).length})
        </button>
        <p className="hint">
          Both are display-only. Recorded times are keyed by canonical letters, so editing either
          never touches your history.
        </p>
      </section>

      <section className="panel">
        <h2>Setup</h2>
        <button onClick={() => { settings.hasCompletedOnboarding = false; }}>
          Run setup guide
        </button>
        <p className="hint">
          Walks through solving order, buffers, orientation, lettering and memo words again — the
          same settings as above, asked in the order they depend on each other. Nothing is reset
          by opening it.
        </p>
      </section>

      <section className="panel">
        <h2>Data</h2>
        <button onClick={() => setSheet('data')}>Export &amp; import data…</button>
        <p className="hint">
          The same JSON format the iOS app writes, so a backup crosses between the two in either
          direction.
        </p>
      </section>

      <section className="panel">
        <h2>About</h2>
        <p className="hint">
          Colours: {CUBE_COLORS.length} faces, top {settings.topColor}, front {settings.frontColor}.
        </p>
      </section>
    </div>
  );
}
