/**
 * Port of `BLDTrainer/Views/CubeNetView.swift`.
 *
 * Renders a 54-character URFDLB facelet string as the flattened cross-shaped net
 * (U above F, D below F, L F R B in a row). Face letters map to physical colours through the
 * user's orientation, exactly as in the Swift view — the facelet string is frame-relative, so
 * the same string means different colours under a different solving orientation.
 */

import type { CubeColor, CubeOrientation } from '@bld/core';

const SWATCH: Record<CubeColor, string> = {
  white: '#f5f5f7',
  yellow: '#ffd60a',
  red: '#e5342b',
  orange: '#ff8c00',
  green: '#1db954',
  blue: '#1f6feb',
};

const FACE_ORDER = ['U', 'R', 'F', 'D', 'L', 'B'] as const;
type FaceLetter = (typeof FACE_ORDER)[number];

/** Grid position of each face in the cross layout, as [column, row] in a 4x3 grid. */
const LAYOUT: Record<FaceLetter, [number, number]> = {
  U: [1, 0],
  L: [0, 1],
  F: [1, 1],
  R: [2, 1],
  B: [3, 1],
  D: [1, 2],
};

export interface CubeNetProps {
  facelets: string;
  orientation: CubeOrientation;
  /** Edge length of one sticker, in px. */
  size?: number;
}

export function CubeNet({ facelets, orientation, size = 16 }: CubeNetProps) {
  if (facelets.length !== 54) return null;

  const colorFor = (letter: string): string => {
    const faceIndex = FACE_ORDER.indexOf(letter as FaceLetter);
    if (faceIndex < 0) return '#333';
    return SWATCH[orientation.userFaceColors[faceIndex]];
  };

  const gap = Math.max(1, Math.round(size / 12));
  const faceSize = size * 3 + gap * 2;

  return (
    <div
      className="cube-net"
      style={{
        display: 'grid',
        gridTemplateColumns: `repeat(4, ${faceSize}px)`,
        gridTemplateRows: `repeat(3, ${faceSize}px)`,
        gap: gap * 2,
      }}
      aria-label="Tracked cube state"
      role="img"
    >
      {FACE_ORDER.map((face) => {
        const [col, row] = LAYOUT[face];
        // Faces appear in the facelet string in URFDLB order, 9 stickers each.
        const offset = FACE_ORDER.indexOf(face) * 9;
        return (
          <div
            key={face}
            style={{
              gridColumn: col + 1,
              gridRow: row + 1,
              display: 'grid',
              gridTemplateColumns: `repeat(3, ${size}px)`,
              gridTemplateRows: `repeat(3, ${size}px)`,
              gap,
            }}
          >
            {Array.from({ length: 9 }, (_, i) => (
              <div
                key={i}
                style={{
                  background: colorFor(facelets[offset + i]),
                  borderRadius: Math.max(1, size / 8),
                }}
              />
            ))}
          </div>
        );
      })}
    </div>
  );
}
