/**
 * One case's history — the React counterpart of `CaseDetailView` in `Views/StatsView.swift`.
 *
 * Summary, a progress sparkline, and the attempt list newest-first with swipe-free deletion.
 * Deleting the last attempt removes the pair key and closes the sheet, exactly as in Swift.
 */

import { useMemo } from 'react';
import { displayForCategory, memoWord } from '@bld/core';
import { useSettings, useTimes } from '../store/appStore';

function fmt(v: number | undefined | null): string {
  return v === undefined || v === null || v === 0 ? '–' : v.toFixed(2);
}

function when(ms: number | undefined): string {
  if (ms === undefined) return '—'; // recorded before timestamps existed
  return new Date(ms).toLocaleString();
}

/** A plain SVG line chart of the case's times, oldest to newest. */
function ProgressChart({ times }: { times: readonly number[] }) {
  const width = 320;
  const height = 90;
  const path = useMemo(() => {
    if (times.length < 2) return '';
    const max = Math.max(...times);
    const min = Math.min(...times);
    const span = max - min || 1;
    return times.map((t, i) => {
      const x = (i / (times.length - 1)) * (width - 8) + 4;
      const y = height - 6 - ((t - min) / span) * (height - 16);
      return `${i === 0 ? 'M' : 'L'}${x.toFixed(1)},${y.toFixed(1)}`;
    }).join(' ');
  }, [times]);

  if (!path) return null;
  return (
    <svg className="chart" viewBox={`0 0 ${width} ${height}`} width="100%" height={height}>
      <path d={path} fill="none" stroke="var(--accent)" strokeWidth="1.5" />
    </svg>
  );
}

export function CaseDetail({
  category, buffer, pair, onClose,
}: {
  category: string;
  buffer: string;
  pair: string;
  onClose: () => void;
}) {
  const times = useTimes();
  const settings = useSettings();
  const entry = times.entry(category, buffer, pair);
  const label = displayForCategory(category, buffer, pair, settings.letterTables);
  const word = memoWord(label, settings.memoWords);

  // Newest first for the list; the chart wants chronological order.
  const indices = useMemo(
    () => Array.from({ length: entry.count }, (_, i) => entry.count - 1 - i),
    [entry.count],
  );

  if (entry.count === 0) {
    // The last attempt was just deleted — the pair key is gone with it.
    onClose();
    return null;
  }

  const best = Math.min(...entry.data.totalTime);

  return (
    <div className="stack">
      <section className="panel">
        <div className="row space-between">
          <h2 style={{ margin: 0 }}>
            {label}{word !== label ? ` · ${word}` : ''}
          </h2>
          <button className="link" onClick={onClose}>Back</button>
        </div>
        <div className="summary">
          <div><span className="k">N</span><span className="v">{entry.count}</span></div>
          <div><span className="k">avg</span><span className="v">{fmt(entry.avgTrimmed)}</span></div>
          <div><span className="k">ao5</span><span className="v">{fmt(entry.avgTotal5)}</span></div>
          <div><span className="k">best</span><span className="v">{fmt(best)}</span></div>
        </div>
        <div className="summary">
          <div><span className="k">react</span><span className="v">{fmt(entry.avgReaction5)}</span></div>
          <div><span className="k">exec</span><span className="v">{fmt(entry.avgExec5)}</span></div>
          <div><span className="k">tps</span><span className="v">{entry.avgTPS5 ? entry.avgTPS5.toFixed(1) : '–'}</span></div>
          <div><span className="k">flu</span><span className="v">{entry.avgFluency5 ? (entry.avgFluency5 * 100).toFixed(0) : '–'}</span></div>
        </div>
      </section>

      {entry.count >= 3 && (
        <section className="panel">
          <h2>Progress</h2>
          <ProgressChart times={entry.data.totalTime} />
        </section>
      )}

      <section className="panel">
        <h2>Attempts</h2>
        <div className="attempts">
          {indices.map((i) => {
            const parts: string[] = [];
            const r = entry.reaction(i);
            const e = entry.exec(i);
            const t = entry.tps(i);
            const f = entry.fluency(i);
            if (r !== undefined) parts.push(`react ${r.toFixed(2)}`);
            if (e !== undefined) parts.push(`exec ${e.toFixed(2)}`);
            if (t !== undefined) parts.push(`${t.toFixed(1)} tps`);
            if (f !== undefined && f !== null) parts.push(`flu ${(f * 100).toFixed(0)}`);
            return (
              <div className="attempt" key={i}>
                <div className="grow">
                  <div className="t">{entry.data.totalTime[i]!.toFixed(2)} s</div>
                  <div className="muted small">{when(entry.timestamp(i))}</div>
                  {parts.length > 0 && <div className="muted small">{parts.join(' · ')}</div>}
                </div>
                <button
                  className="rm"
                  title="Delete this attempt"
                  onClick={() => times.deleteAttempt(category, buffer, pair, i)}
                >
                  ×
                </button>
              </div>
            );
          })}
        </div>
      </section>
    </div>
  );
}
