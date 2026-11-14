/**
 * The two settings controls that are used in more than one place — the buffer list editor and
 * the orientation colour rows.
 *
 * They live here rather than inside `SettingsView` because the onboarding guide asks the same
 * questions and must write the same state through the same controls, exactly as the Swift app
 * shares `BufferListEditor` and `OrientationColorRows` between `SettingsView` and
 * `OnboardingView`. A second copy tuned for a first run is how the two drift into disagreeing
 * about what a buffer list even is.
 *
 * Both write straight through to `AppSettings`. There is no draft state and no apply step, so a
 * guide abandoned half way keeps whatever was answered.
 */

import {
  CORNER_STICKERS, EDGE_STICKERS, FRONT_COLOR_ORDER, TOP_COLOR_ORDER, isValidOrientationPair,
  rotatedSticker, type CubeColor, type PieceType,
} from '@bld/core';
import { useSettings } from '../store/appStore';

export const COLOR_HEX: Record<CubeColor, string> = {
  white: '#f2f2f2', yellow: '#ffd500', red: '#c62828',
  orange: '#ef6c00', green: '#2e7d32', blue: '#1565c0',
};

/**
 * The buffer list editor, shared by both piece types.
 *
 * Entries are ORIENTED sticker names in execution (float) order — the first is the main buffer,
 * and a buffer's training cases exclude every earlier buffer's piece. Rotating a chip changes
 * which sticker of the same physical piece is stored, which every consumer matches by PIECE, so
 * it never invalidates anything.
 */
export function BufferListEditor({ type }: { type: PieceType }) {
  const settings = useSettings();
  const isEdge = type === 'edge';
  const list = isEdge ? settings.edgeBuffers : settings.cornerBuffers;
  const stickers = isEdge ? EDGE_STICKERS : CORNER_STICKERS;
  const setList = (next: string[]) => {
    if (isEdge) settings.edgeBuffers = next; else settings.cornerBuffers = next;
  };

  const usedPieces = new Set(list.map((s) => stickers[s]?.piece));
  const available = Object.keys(stickers)
    .filter((name) => stickers[name]!.orientation === 0 && !usedPieces.has(stickers[name]!.piece))
    .sort();

  const move = (i: number, delta: number) => {
    const next = list.slice();
    const j = i + delta;
    if (j < 0 || j >= next.length) return;
    [next[i], next[j]] = [next[j]!, next[i]!];
    setList(next);
  };

  return (
    <div className="buffers">
      {list.map((name, i) => (
        <div className="buffer-chip" key={name}>
          <button
            className="rot"
            title="Rotate the stored sticker"
            onClick={() => {
              const next = list.slice();
              next[i] = rotatedSticker(name, type);
              setList(next);
            }}
          >
            ⟳
          </button>
          <span className="name">{name}</span>
          {i === 0 && <span className="badge">main</span>}
          <button className="mv" disabled={i === 0} onClick={() => move(i, -1)}>↑</button>
          <button className="mv" disabled={i === list.length - 1} onClick={() => move(i, 1)}>↓</button>
          <button
            className="rm"
            disabled={list.length === 1}
            title={list.length === 1 ? 'At least one buffer is required' : 'Remove'}
            onClick={() => setList(list.filter((_, k) => k !== i))}
          >
            ×
          </button>
        </div>
      ))}
      {available.length > 0 && (
        <select
          className="add"
          value=""
          onChange={(e) => { if (e.target.value) setList([...list, e.target.value]); }}
        >
          <option value="">+ add</option>
          {available.map((n) => <option key={n} value={n}>{n}</option>)}
        </select>
      )}
    </div>
  );
}

/**
 * Top and front colour pickers.
 *
 * A front equal or opposite to the top is not a cube orientation, so those swatches are
 * disabled rather than silently ignored; picking a new top auto-fixes a front it invalidates,
 * inside `AppSettings` itself.
 */
export function OrientationRows() {
  const settings = useSettings();
  return (
    <>
      <div className="row colors">
        <span className="k">Top</span>
        {TOP_COLOR_ORDER.map((c) => (
          <button
            key={c}
            className={`swatch${settings.topColor === c ? ' on' : ''}`}
            style={{ background: COLOR_HEX[c] }}
            title={c}
            onClick={() => { settings.topColor = c; }}
          />
        ))}
      </div>
      <div className="row colors">
        <span className="k">Front</span>
        {FRONT_COLOR_ORDER.map((c) => {
          const valid = isValidOrientationPair(settings.topColor, c);
          return (
            <button
              key={c}
              className={`swatch${settings.frontColor === c ? ' on' : ''}`}
              style={{ background: COLOR_HEX[c] }}
              title={valid ? c : `${c} is the top colour or its opposite`}
              disabled={!valid}
              onClick={() => { settings.frontColor = c; }}
            />
          );
        })}
      </div>
    </>
  );
}
