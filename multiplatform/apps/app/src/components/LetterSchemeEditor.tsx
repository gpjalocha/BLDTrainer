/**
 * The lettering-scheme editor — the React counterpart of `LetterSchemeEditorView` in
 * `Views/SchemeSettingsViews.swift`.
 *
 * A solved-cube net with the user's letter drawn on every corner/edge sticker. Tap a sticker,
 * type a letter.
 *
 * Assigning a letter another sticker of the SAME KIND already holds SWAPS the two. That keeps
 * the scheme a complete bijection, which `DisplayLetters` and the pair/memo parsing both rely
 * on — letters must also stay single characters, because pair strings are parsed as exactly two.
 */

import { useMemo, useState } from 'react';
import {
  FACELET_STICKER, LETTER_SCHEME_PRESET_TITLES, letterSchemeFor, matchingPreset,
  CORNER_STICKER_TO_LETTER, EDGE_STICKER_TO_LETTER,
  type CubeColor, type LetterSchemePresetId, type SchemeSticker,
} from '@bld/core';
import { useSettings } from '../store/appStore';

const SWATCH: Record<CubeColor, string> = {
  white: '#f5f5f7', yellow: '#ffd60a', red: '#e5342b',
  orange: '#ff8c00', green: '#1db954', blue: '#1f6feb',
};

const FACE_ORDER = ['U', 'R', 'F', 'D', 'L', 'B'] as const;
const LAYOUT: Record<string, [number, number]> = {
  U: [1, 0], L: [0, 1], F: [1, 1], R: [2, 1], B: [3, 1], D: [1, 2],
};

const CELL = 30;
const GAP = 2;

export function LetterSchemeEditor({ onClose }: { onClose: () => void }) {
  const settings = useSettings();
  const [selected, setSelected] = useState<SchemeSticker | null>(null);
  const [confirmPreset, setConfirmPreset] = useState<LetterSchemePresetId | null>(null);

  const current = matchingPreset(settings.cornerLetters, settings.edgeLetters);
  const faceColors = settings.orientation.userFaceColors;

  /** Assigns `letter` to `sticker`, swapping with whichever same-kind sticker held it. */
  const assign = (sticker: SchemeSticker, raw: string) => {
    const letter = raw.trim().toUpperCase().slice(0, 1);
    if (!letter || !/[A-Z]/.test(letter)) return;
    const table = sticker.isCorner ? settings.cornerLetters : settings.edgeLetters;
    const next: Record<string, string> = { ...table };
    const previous = next[sticker.name];
    const holder = Object.keys(next).find((s) => next[s] === letter && s !== sticker.name);
    next[sticker.name] = letter;
    // The swap is what keeps all 24 letters distinct; without it the scheme would go
    // non-injective and two cases would render identically.
    if (holder && previous) next[holder] = previous;
    if (sticker.isCorner) settings.cornerLetters = next; else settings.edgeLetters = next;
    setSelected(null);
  };

  const cells = useMemo(() => {
    const out: { key: string; x: number; y: number; color: string; sticker: SchemeSticker | null }[] = [];
    FACE_ORDER.forEach((face, faceIndex) => {
      const [col, row] = LAYOUT[face]!;
      const color = SWATCH[faceColors[faceIndex] as CubeColor];
      for (let c = 0; c < 9; c++) {
        out.push({
          key: `${face}${c}`,
          x: col * (CELL * 3 + GAP * 2 + 6) + (c % 3) * (CELL + GAP),
          y: row * (CELL * 3 + GAP * 2 + 6) + Math.floor(c / 3) * (CELL + GAP),
          color,
          sticker: FACELET_STICKER[faceIndex * 9 + c] ?? null,
        });
      }
    });
    return out;
  }, [faceColors]);

  const width = 4 * (CELL * 3 + GAP * 2 + 6);
  const height = 3 * (CELL * 3 + GAP * 2 + 6);

  const letterFor = (s: SchemeSticker): string =>
    (s.isCorner ? settings.cornerLetters[s.name] : settings.edgeLetters[s.name]) ?? '·';

  return (
    <div className="stack">
      <section className="panel">
        <div className="row space-between">
          <h2 style={{ margin: 0 }}>Lettering scheme</h2>
          <button className="link" onClick={onClose}>Done</button>
        </div>
        <p className="hint">
          Tap a sticker and type its letter. Reusing a letter swaps it with the sticker that had
          it, so the scheme always stays complete. Display only — no recorded times change.
        </p>

        <div className="scheme-net" style={{ width, height }}>
          {cells.map((cell) => (
            <div
              key={cell.key}
              className={`scheme-cell${cell.sticker && selected?.name === cell.sticker.name ? ' sel' : ''}`}
              style={{ left: cell.x, top: cell.y, width: CELL, height: CELL, background: cell.color }}
              onClick={() => cell.sticker && setSelected(cell.sticker)}
            >
              {cell.sticker ? letterFor(cell.sticker) : ''}
            </div>
          ))}
        </div>

        {selected && (
          <div className="row" style={{ marginTop: 12 }}>
            <span className="k">{selected.name}</span>
            <input
              className="letter-input"
              autoFocus
              maxLength={1}
              defaultValue=""
              placeholder={letterFor(selected)}
              onChange={(e) => { if (e.target.value) assign(selected, e.target.value); }}
            />
            <button className="link" onClick={() => setSelected(null)}>Cancel</button>
          </div>
        )}
      </section>

      <section className="panel">
        <h2>Published schemes</h2>
        {(['speffz', 'chichu'] as LetterSchemePresetId[]).map((p) => (
          <button
            key={p}
            className="row space-between preset-row"
            onClick={() => setConfirmPreset(p)}
          >
            <span>{LETTER_SCHEME_PRESET_TITLES[p]}</span>
            <span className="muted">{current === p ? '✓ in use' : 'apply'}</span>
          </button>
        ))}
        {confirmPreset && (
          <div className="confirm">
            <p>
              Relabel all 48 stickers as {LETTER_SCHEME_PRESET_TITLES[confirmPreset]}? Recorded
              times and memo words are not affected.
            </p>
            <div className="row">
              <button
                className="primary"
                onClick={() => {
                  settings.applyLetterScheme(letterSchemeFor(confirmPreset));
                  setConfirmPreset(null);
                }}
              >
                Apply
              </button>
              <button onClick={() => setConfirmPreset(null)}>Cancel</button>
            </div>
          </div>
        )}
        <button
          className="link"
          onClick={() => {
            settings.cornerLetters = { ...CORNER_STICKER_TO_LETTER };
            settings.edgeLetters = { ...EDGE_STICKER_TO_LETTER };
          }}
        >
          Reset to the app default
        </button>
      </section>
    </div>
  );
}
