/**
 * Port of the `LetterSchemePreset` / `LetterSchemeNetView.entryOrder` tables in
 * `BLDTrainer/Views/SchemeSettingsViews.swift`.
 *
 * The two published schemes blddb offers, plus the sticker order the net editor walks. Applying
 * a preset overwrites only the DISPLAY scheme, so recorded times (keyed by canonical letters)
 * are untouched.
 */

import { CORNER_FACELETS, EDGE_FACELETS } from '../cube/CubeState';
import { CORNER_STICKERS_REV, EDGE_STICKERS_REV } from './stickerMap';

export interface SchemeSticker {
  name: string;
  isCorner: boolean;
}

/**
 * Facelet index (0-53, URFDLB faces x 9 cells) -> sticker name and piece kind, derived from the
 * same facelet tables `CubeState.asString()` uses. Centres have no entry.
 */
export const FACELET_STICKER: Readonly<Record<number, SchemeSticker>> = (() => {
  const out: Record<number, SchemeSticker> = {};
  CORNER_FACELETS.forEach((facelets, piece) => {
    facelets.forEach((facelet, orientation) => {
      const name = CORNER_STICKERS_REV[orientation]?.[piece];
      if (name) out[facelet] = { name, isCorner: true };
    });
  });
  EDGE_FACELETS.forEach((facelets, piece) => {
    facelets.forEach((facelet, orientation) => {
      const name = EDGE_STICKERS_REV[orientation]?.[piece];
      if (name) out[facelet] = { name, isCorner: false };
    });
  });
  return out;
})();

/**
 * Editor order: face by face U, L, F, R, B, D, each face in reading order with the centre
 * skipped — exactly the cells blddb's own net draws. 48 stickers.
 */
export const SCHEME_ENTRY_ORDER: readonly SchemeSticker[] = (() => {
  const faces = [0, 4, 2, 1, 5, 3]; // U L F R B D
  const cells = [0, 1, 2, 3, 5, 6, 7, 8];
  const out: SchemeSticker[] = [];
  for (const f of faces) {
    for (const c of cells) {
      const s = FACELET_STICKER[f * 9 + c];
      if (s) out.push(s);
    }
  }
  return out;
})();

export type LetterSchemePresetId = 'speffz' | 'chichu';

/** 48 letters in `SCHEME_ENTRY_ORDER`, read off blddb's scheme page. */
const PRESET_LETTERS: Readonly<Record<LetterSchemePresetId, string>> = {
  //        U          L          F          R          B          D
  speffz: 'AABDBDCC' + 'EEFHFHGG' + 'IIJLJLKK' + 'MMNPNPOO' + 'QQRTRTSS' + 'UUVXVXWW',
  chichu: 'DEGCGAAJ' + 'EDCXTQLM' + 'BBLSQNJY' + 'KHIRZZPS' + 'HFFYWTNP' + 'WIXKOOMR',
};

export const LETTER_SCHEME_PRESET_TITLES: Readonly<Record<LetterSchemePresetId, string>> = {
  speffz: 'Speffz', chichu: 'Chichu',
};

export interface LetterScheme {
  corners: Record<string, string>;
  edges: Record<string, string>;
}

/** Sticker name -> letter, split by piece kind (the shape `AppSettings` stores). */
export function letterSchemeFor(preset: LetterSchemePresetId): LetterScheme {
  const letters = PRESET_LETTERS[preset];
  const corners: Record<string, string> = {};
  const edges: Record<string, string> = {};
  SCHEME_ENTRY_ORDER.forEach((sticker, i) => {
    const letter = letters[i];
    if (letter === undefined) return;
    if (sticker.isCorner) corners[sticker.name] = letter;
    else edges[sticker.name] = letter;
  });
  return { corners, edges };
}

function sameMap(a: Record<string, string>, b: Readonly<Record<string, string>>): boolean {
  const ka = Object.keys(a);
  if (ka.length !== Object.keys(b).length) return false;
  return ka.every((k) => a[k] === b[k]);
}

/** The preset the given scheme IS, if any — drives the "currently applied" checkmark. */
export function matchingPreset(
  corners: Readonly<Record<string, string>>, edges: Readonly<Record<string, string>>,
): LetterSchemePresetId | null {
  for (const id of ['speffz', 'chichu'] as LetterSchemePresetId[]) {
    const s = letterSchemeFor(id);
    if (sameMap(s.corners, corners) && sameMap(s.edges, edges)) return id;
  }
  return null;
}
