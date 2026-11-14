/**
 * The tab icons, drawn as inline SVG.
 *
 * The Swift app uses SF Symbols (`brain.head.profile`, `cube`, `chart.bar.fill`,
 * `gearshape.fill`), which cannot be shipped on the web — they are an Apple-licensed system
 * font, not an asset the app owns. These are hand-drawn equivalents at the same weight, so the
 * two apps read as the same product without redistributing anything.
 *
 * The Connect icon is the exception: it is an EXACT replica of `Views/ConnectTabIcon.swift`,
 * because that one is the app's own artwork. Its numbers are lifted straight from the Swift
 * source — a 100x78 design space, arcs of radius 34/47/60 swept from 220 deg to 320 deg about
 * an apex at (50,70), and an isometric cube of half-width 13 / half-height 14 / side-drop 7
 * centred at (50,60). Stroke widths (8 for the arcs, 5 for the cube) are the Swift values too:
 * the cube is deliberately thinner, because at tab-bar size a heavier stroke closes its three
 * faces into a blob.
 *
 * All of them stroke in `currentColor`, so the active/inactive tint is pure CSS.
 */

export type TabIconName = 'connect' | 'train' | 'solve' | 'stats' | 'settings';

const common = {
  fill: 'none',
  stroke: 'currentColor',
  strokeLinecap: 'round' as const,
  strokeLinejoin: 'round' as const,
  'aria-hidden': true,
};

export function TabIcon({ name }: { name: TabIconName }) {
  switch (name) {
    case 'connect':
      // Wider viewBox than the rest on purpose: a wifi fan is wide and flat, and at equal
      // height a square-boxed version of it looks undersized next to the others.
      return (
        <svg className="tabicon wide" viewBox="0 0 100 78" {...common}>
          <g strokeWidth={8}>
            <path d="M 23.95 48.15 A 34 34 0 0 1 76.05 48.15" />
            <path d="M 14.00 39.79 A 47 47 0 0 1 86.00 39.79" />
            <path d="M 4.04 31.43 A 60 60 0 0 1 95.96 31.43" />
          </g>
          <g strokeWidth={5}>
            <path d="M 50 46 L 63 53 L 63 67 L 50 74 L 37 67 L 37 53 Z" />
            <path d="M 50 60 L 37 53 M 50 60 L 63 53 M 50 60 L 50 74" />
          </g>
        </svg>
      );
    case 'train':
      return (
        <svg className="tabicon" viewBox="0 0 24 24" strokeWidth={1.7} {...common}>
          <path d="M20.5 12.2c0-4.6-3.7-8.2-8.3-8.2C7.9 4 4.4 7.2 4.1 11.4l-1.9 3c-.3.5 0 1.1.6 1.2l1.5.3v2.6c0 1.4 1.1 2.5 2.5 2.5h2.6V23" />
          <path d="M13.9 15.1c2.6 0 4.7-2 4.7-4.5s-2.1-4.5-4.7-4.5c-2.3 0-4.2 1.6-4.6 3.7" />
          <path d="M13.9 6.1v9" />
          <path d="M16.2 8.1c-1.1.6-1.8 1.6-1.8 2.8" />
        </svg>
      );
    case 'solve':
      // The same isometric cube as the Connect icon's emitter, at full size — SF's `cube`.
      return (
        <svg className="tabicon" viewBox="0 0 24 24" strokeWidth={1.7} {...common}>
          <path d="M12 2.6 21 7.3 21 16.7 12 21.4 3 16.7 3 7.3 Z" />
          <path d="M12 12 3 7.3 M12 12 21 7.3 M12 12 12 21.4" />
        </svg>
      );
    case 'stats':
      // Filled, matching `chart.bar.fill`.
      return (
        <svg className="tabicon" viewBox="0 0 24 24" fill="currentColor" stroke="none" aria-hidden>
          <rect x="3.2" y="13" width="4.2" height="8" rx="1.1" />
          <rect x="9.9" y="8" width="4.2" height="13" rx="1.1" />
          <rect x="16.6" y="3.5" width="4.2" height="17.5" rx="1.1" />
        </svg>
      );
    default:
      return (
        <svg className="tabicon" viewBox="0 0 24 24" strokeWidth={1.7} {...common}>
          <path d="M 19.43 10.42 L 22.17 9.84 L 22.17 14.16 L 19.43 13.58 L 18.37 16.14 L 20.72 17.66 L 17.66 20.72 L 16.14 18.37 L 13.58 19.43 L 14.16 22.17 L 9.84 22.17 L 10.42 19.43 L 7.86 18.37 L 6.34 20.72 L 3.28 17.66 L 5.63 16.14 L 4.57 13.58 L 1.83 14.16 L 1.83 9.84 L 4.57 10.42 L 5.63 7.86 L 3.28 6.34 L 6.34 3.28 L 7.86 5.63 L 10.42 4.57 L 9.84 1.83 L 14.16 1.83 L 13.58 4.57 L 16.14 5.63 L 17.66 3.28 L 20.72 6.34 L 18.37 7.86 Z" />
          <circle cx="12" cy="12" r="3.4" />
        </svg>
      );
  }
}
