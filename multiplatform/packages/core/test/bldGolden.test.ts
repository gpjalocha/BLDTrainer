/**
 * Cross-implementation golden vectors for the BLD case generators.
 *
 * The fixture is produced by running the SWIFT app's own
 * `BLDData.swift` + `BLDPairGenerator.swift` (see `tools/swift-golden/generate.sh`), so these
 * assertions pin the port to the shipping app's real output rather than to itself.
 *
 * The marathon pools are compared as SETS: Swift's `Dictionary` iteration is seeded per
 * process, so the Swift side emits them in a different order on every run. The TypeScript port
 * walks the canonical tables in declaration order and is deterministic; everything downstream
 * either shuffles or ranks the pool, so only membership was ever meaningful.
 */

import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import { describe, expect, it } from 'vitest';
import { CubeState } from '../src/cube/CubeState';
import { BufferOrder, type PieceType } from '../src/bld/stickerMap';
import {
  expectedState, generateCorner2TwistCases, generateCorner3TwistCases, generateEdgeTwistCases,
  generateLTCTCases, generateParityCases, labelLetters, marathonPool,
} from '../src/bld/pairGenerator';

const raw = readFileSync(join(__dirname, 'fixtures', 'bld_golden.txt'), 'utf8');

/** Splits the fixture on its `### name` headings. */
function sections(text: string): Map<string, string[]> {
  const out = new Map<string, string[]>();
  let current: string[] | null = null;
  for (const line of text.split('\n')) {
    if (line.startsWith('### ')) {
      current = [];
      out.set(line.slice(4).trim(), current);
    } else if (current && line.trim() !== '') {
      current.push(line);
    }
  }
  return out;
}

const S = sections(raw);

function need(name: string): string[] {
  const v = S.get(name);
  if (!v) throw new Error(`golden fixture is missing section "${name}"`);
  return v;
}

/** The exact key format the Swift harness prints. */
function stateKey(s: CubeState): string {
  return [s.cp.join(''), s.co.join(''), s.ep.join(''), s.eo.join('')].join('|');
}

const buffers = new BufferOrder(); // shipped defaults, matching the harness stub

describe('marathon pools', () => {
  const cases: [string, PieceType, string][] = [
    ['marathonPool corner UFR', 'corner', 'UFR'],
    ['marathonPool edge UF', 'edge', 'UF'],
    ['marathonPool edge UR (third float)', 'edge', 'UR'],
  ];
  for (const [section, type, buffer] of cases) {
    it(`${type} ${buffer} generates the same pool as Swift`, () => {
      const golden = need(section)[0]!.split(' ').sort();
      const ours = marathonPool(type, buffer, buffers).sort();
      expect(ours).toEqual(golden);
      // A pool with duplicates would still pass a set compare — pin the count too.
      expect(new Set(ours).size).toBe(ours.length);
    });
  }
});

describe('3-cycle expected states', () => {
  for (const [section, type, buffer] of [
    ['expectedState corner UFR', 'corner', 'UFR'],
    ['expectedState edge UF', 'edge', 'UF'],
  ] as [string, PieceType, string][]) {
    it(`${type} ${buffer}`, () => {
      for (const line of need(section)) {
        const [pair, key] = line.split(' ');
        const s = expectedState(type, buffer, pair!, buffers);
        expect(s, `no state for ${pair}`).not.toBeNull();
        expect(stateKey(s!), `pair ${pair}`).toBe(key);
      }
    });
  }
});

describe('case-table generators', () => {
  it('LTCT', () => {
    const golden = need('ltct').map((l) => l.split(' '));
    const ours = generateLTCTCases();
    expect(ours.length).toBe(golden.length);
    ours.forEach((c, i) => {
      expect([c.pair, c.subset, stateKey(c.state)]).toEqual(golden[i]);
    });
  });

  it('corner 3-twists', () => {
    const golden = need('corner3twist').map((l) => l.split(' '));
    const ours = generateCorner3TwistCases();
    expect(ours.length).toBe(golden.length);
    ours.forEach((c, i) => {
      expect([c.pair, c.subset, stateKey(c.state)]).toEqual(golden[i]);
    });
  });

  it('corner 2-twists', () => {
    const golden = need('corner2twist').map((l) => l.split(' '));
    const ours = generateCorner2TwistCases();
    expect(ours.length).toBe(56);
    expect(ours.length).toBe(golden.length);
    ours.forEach((c, i) => {
      expect([c.pair, c.subset, stateKey(c.state)]).toEqual(golden[i]);
    });
  });

  it('edge twists', () => {
    const golden = need('edgetwist').map((l) => l.split(' '));
    const ours = generateEdgeTwistCases();
    expect(ours.length).toBe(66);
    expect(ours.length).toBe(golden.length);
    ours.forEach((c, i) => {
      expect([c.pair, stateKey(c.state)]).toEqual(golden[i]);
    });
  });

  it('parity CEEC (UFR, UF-UR)', () => {
    const golden = need('parity ceec UFR UF-UR').map((l) => l.split(' '));
    const ours = generateParityCases('ceec', 'UFR', 'UF-UR', buffers);
    expect(ours.length).toBe(golden.length);
    ours.forEach((c, i) => {
      expect([c.letter, stateKey(c.state)]).toEqual(golden[i]);
    });
  });

  it('parity ECCE (UF, UFR-UBR)', () => {
    const golden = need('parity ecce UF UFR-UBR').map((l) => l.split(' '));
    const ours = generateParityCases('ecce', 'UF', 'UFR-UBR', buffers);
    expect(ours.length).toBe(golden.length);
    ours.forEach((c, i) => {
      expect([c.letter, stateKey(c.state)]).toEqual(golden[i]);
    });
  });
});

describe('label letters', () => {
  it('matches Swift for every case type that rewrites its label', () => {
    for (const line of need('labelLetters')) {
      const [pair, type, expectedPair, expectedExtra] = line.split(' ');
      const l = labelLetters(pair!, type as PieceType);
      expect(l.pair, `${pair} ${type}`).toBe(expectedPair);
      expect(l.extra ?? '-', `${pair} ${type} extra`).toBe(expectedExtra);
    }
  });
});
