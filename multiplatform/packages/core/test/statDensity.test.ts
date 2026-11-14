/**
 * Cross-implementation golden vectors for the solve-stats density + progression math.
 *
 * The fixture is produced by RUNNING the Swift original's own code — `generate.sh` slices the
 * pure regions out of `BLDTrainer/Views/SolveStatDensityView.swift` and calls them — so these
 * assertions pin the port to the shipping app's real curve rather than to itself.
 *
 * That matters more here than for most of the port: a KDE that is subtly wrong still draws a
 * smooth, plausible hump. The last chart ported to the web shipped as one straight diagonal
 * per alg and looked fine until it was held up against iOS.
 */

import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import { describe, expect, it } from 'vitest';
import {
  adaptedStride, areaSegments, axisLabel, beatsFraction, densityAt, densityCurve,
  progressionRuns, quantile, tierSplit,
} from '../src/solve/statDensity';

const raw = readFileSync(join(__dirname, 'fixtures', 'stat_density_golden.txt'), 'utf8');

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

const golden = sections(raw);

function section(name: string): string[] {
  const s = golden.get(name);
  if (!s) throw new Error(`missing golden section: ${name}`);
  return s;
}

/** `key a b c` -> [a, b, c]. */
function nums(lines: readonly string[], key: string): number[] {
  const line = lines.find((l) => l.startsWith(`${key} `));
  if (!line) throw new Error(`missing golden line: ${key}`);
  return line.slice(key.length + 1).trim().split(/\s+/).map(Number);
}

/** The Swift side prints %.10f, so anything under ~5e-11 is formatting, not disagreement. */
const PRECISION = 9;

function expectClose(actual: readonly number[], expected: readonly number[], what: string) {
  expect(actual.length, `${what}: length`).toBe(expected.length);
  for (let i = 0; i < expected.length; i++) {
    expect(actual[i], `${what}[${i}]`).toBeCloseTo(expected[i]!, PRECISION);
  }
}

// The datasets the Swift harness ran, repeated verbatim — the fixture only carries outputs.
const DATASETS: Record<string, { values: number[]; stride: number }> = {
  totals: {
    values: [
      52.31, 48.07, 61.44, 44.92, 55.18, 49.63, 71.02, 46.85, 53.77, 58.30,
      45.10, 63.95, 50.22, 47.66, 59.81, 42.38, 54.09, 68.73, 51.55, 46.02,
      57.24, 49.98, 44.31, 62.17, 53.06, 47.19, 65.40, 50.83, 43.75, 56.62,
    ],
    stride: 0.25,
  },
  tiny: { values: [12.5, 14.25, 13.0], stride: 0.1 },
  flat: { values: [8.4, 8.4, 8.4, 8.4, 8.4], stride: 0.2 },
  wide: { values: [1.2, 3.8, 9.5, 17.3, 24.9, 38.4, 52.1, 66.8, 81.2, 97.6], stride: 0.1 },
  fluency: {
    values: [72.4, 81.9, 66.3, 78.1, 85.6, 69.7, 74.2, 88.3, 63.5, 79.8, 82.0, 71.1],
    stride: 1,
  },
};

describe('densityCurve — golden vs Swift', () => {
  for (const [name, { values, stride }] of Object.entries(DATASETS)) {
    it(`matches the Swift curve for "${name}"`, () => {
      const lines = section(`curve ${name}`);
      const curve = densityCurve(values, stride);

      expect(curve.bandwidth).toBeCloseTo(nums(lines, 'bandwidth')[0]!, PRECISION);
      expect(curve.stride).toBeCloseTo(nums(lines, 'stride')[0]!, PRECISION);
      const [lo, hi] = nums(lines, 'domain');
      expect(curve.domain.lo).toBeCloseTo(lo!, PRECISION);
      expect(curve.domain.hi).toBeCloseTo(hi!, PRECISION);

      expectClose(curve.gridValues, nums(lines, 'grid'), `${name} grid`);
      expectClose(curve.points.map((p) => p.x), nums(lines, 'x'), `${name} x`);
      expectClose(curve.points.map((p) => p.y), nums(lines, 'y'), `${name} y`);
    });
  }

  it('evaluates 121 grid points, the Swift step count', () => {
    expect(densityCurve(DATASETS.totals!.values, 0.25).points).toHaveLength(121);
  });
});

describe('quantile — golden vs Swift', () => {
  it('matches at every probed q', () => {
    const sorted = [...DATASETS.totals!.values].sort((a, b) => a - b);
    for (const line of section('quantile')) {
      const [a, b] = line.split(/\s+/);
      if (a === 'single') {
        expect(quantile([7.5], 0.5)).toBeCloseTo(Number(b), PRECISION);
      } else if (a === 'empty') {
        expect(quantile([], 0.5)).toBeCloseTo(Number(b), PRECISION);
      } else {
        expect(quantile(sorted, Number(a)), `q=${a}`).toBeCloseTo(Number(b), PRECISION);
      }
    }
  });
});

describe('beatsFraction — golden vs Swift', () => {
  it('matches in both orientations', () => {
    const sorted = [...DATASETS.totals!.values].sort((a, b) => a - b);
    for (const line of section('beatsFraction')) {
      const [a, b, c] = line.split(/\s+/);
      if (a === 'single') {
        expect(beatsFraction(3.0, [7.5], false)).toBeCloseTo(Number(b), PRECISION);
        continue;
      }
      const x = Number(a);
      expect(beatsFraction(x, sorted, false), `lower x=${a}`).toBeCloseTo(Number(b), PRECISION);
      expect(beatsFraction(x, sorted, true), `higher x=${a}`).toBeCloseTo(Number(c), PRECISION);
    }
  });

  it('inverts quantile — a drag to a drawn divider reports the percentile that drew it', () => {
    // This round trip is the whole contract between the chart and the tier thresholds: the
    // divider is drawn at quantile(p) and the drag reads the value back as a percentile.
    const sorted = [...DATASETS.totals!.values].sort((a, b) => a - b);
    for (const p of [0.05, 0.2, 0.5, 0.8, 0.95]) {
      expect(beatsFraction(quantile(sorted, p), sorted, true)).toBeCloseTo(p, 9);
      expect(beatsFraction(quantile(sorted, 1 - p), sorted, false)).toBeCloseTo(p, 9);
    }
  });
});

describe('adaptedStride — golden vs Swift', () => {
  it('matches every probed (base, span)', () => {
    for (const line of section('adaptedStride')) {
      const [base, span, expected] = line.split(/\s+/).map(Number);
      expect(adaptedStride(base!, span!), `base=${base} span=${span}`)
        .toBeCloseTo(expected!, PRECISION);
    }
  });

  it('never returns fewer than one gridline per 12 of span', () => {
    for (const base of [0.1, 0.2, 0.25, 1]) {
      for (const span of [0.5, 3, 7.7, 40, 123.4, 999]) {
        expect(span / adaptedStride(base, span)).toBeLessThanOrEqual(12 + 1e-9);
      }
    }
  });
});

describe('areaSegments — golden vs Swift', () => {
  const values = DATASETS.totals!.values;
  const sorted = [...values].sort((a, b) => a - b);
  const curve = densityCurve(values, 0.25);
  const split = tierSplit(sorted, 'total', 0.5, 0.8);

  it('places the tier boundaries where Swift does', () => {
    const [b0, b1] = nums(section('areaSegments'), 'boundaries');
    expect(split.boundaries[0]).toBeCloseTo(b0!, PRECISION);
    expect(split.boundaries[1]).toBeCloseTo(b1!, PRECISION);
  });

  it('matches the segment runs', () => {
    const segs = areaSegments(curve, values, split);
    // `seg <i> <color> count <n> first <x> <y> last <x> <y>`
    const rows = section('areaSegments').filter((l) => l.startsWith('seg '));
    expect(segs).toHaveLength(rows.length);
    const TIER_FOR_COLOR: Record<string, string> = {
      green: 'top', yellow: 'middle', orange: 'bottom',
    };
    rows.forEach((line, i) => {
      const p = line.split(/\s+/);
      const seg = segs[i]!;
      expect(seg.tier, `seg ${i} tier`).toBe(TIER_FOR_COLOR[p[2]!]);
      expect(seg.points.length, `seg ${i} count`).toBe(Number(p[4]));
      expect(seg.points[0]!.x, `seg ${i} first x`).toBeCloseTo(Number(p[6]), PRECISION);
      expect(seg.points[0]!.y, `seg ${i} first y`).toBeCloseTo(Number(p[7]), PRECISION);
      const last = seg.points[seg.points.length - 1]!;
      expect(last.x, `seg ${i} last x`).toBeCloseTo(Number(p[9]), PRECISION);
      expect(last.y, `seg ${i} last y`).toBeCloseTo(Number(p[10]), PRECISION);
    });
  });

  it('collapses out-of-domain regions rather than wrapping them', () => {
    const expected = nums(section('areaSegments').map((l) => l.replace('clamped counts', 'clamped')),
                          'clamped');
    const wide = areaSegments(curve, values, {
      boundaries: [curve.domain.lo - 5, curve.domain.hi + 5],
      tiers: ['top', 'middle', 'bottom'],
    });
    expect(wide.map((s) => s.points.length)).toEqual(expected);
  });

  it('covers the domain exactly once, left to right', () => {
    // The three fills are the area under ONE curve — a gap draws a white notch, an overlap
    // double-darkens. Endpoints must chain, and each interior run starts a hair right.
    const segs = areaSegments(curve, values, split).filter((s) => s.points.length > 0);
    expect(segs[0]!.points[0]!.x).toBeCloseTo(curve.domain.lo, PRECISION);
    const last = segs[segs.length - 1]!.points;
    expect(last[last.length - 1]!.x).toBeCloseTo(curve.domain.hi, PRECISION);
    for (let i = 1; i < segs.length; i++) {
      const prevEnd = segs[i - 1]!.points[segs[i - 1]!.points.length - 1]!.x;
      const nextStart = segs[i]!.points[0]!.x;
      expect(nextStart).toBeGreaterThan(prevEnd);
      expect(nextStart - prevEnd).toBeLessThan((curve.domain.hi - curve.domain.lo) * 1e-5);
    }
  });

  it('takes its boundary y off the kernel, not off the sampled grid', () => {
    // Interpolating the endpoint from neighbouring grid points would leave a visible kink
    // exactly at the divider, which is where the eye is.
    const segs = areaSegments(curve, values, split);
    const b = split.boundaries[0]!;
    expect(segs[0]!.points[segs[0]!.points.length - 1]!.y)
      .toBeCloseTo(densityAt(b, values, curve.bandwidth), PRECISION);
  });
});

describe('tierSplit', () => {
  const sorted = [...DATASETS.totals!.values].sort((a, b) => a - b);

  it('puts green on the LOW tail for lower-is-better fields', () => {
    const split = tierSplit(sorted, 'total', 0.5, 0.8);
    expect(split.tiers).toEqual(['top', 'middle', 'bottom']);
    expect(split.boundaries[0]).toBeLessThan(split.boundaries[1]);
    // The top region beats 80% of history, so it starts below the 20th percentile value.
    expect(split.boundaries[0]).toBeCloseTo(quantile(sorted, 0.2), PRECISION);
  });

  it('puts green on the HIGH tail for TPS and fluency', () => {
    for (const field of ['tps', 'fluency'] as const) {
      const split = tierSplit(sorted, field, 0.5, 0.8);
      expect(split.tiers).toEqual(['bottom', 'middle', 'top']);
      expect(split.boundaries[1]).toBeCloseTo(quantile(sorted, 0.8), PRECISION);
    }
  });

  it('is symmetric — the two orientations mirror each other about the median', () => {
    const lower = tierSplit(sorted, 'total', 0.3, 0.9);
    const higher = tierSplit(sorted, 'tps', 0.3, 0.9);
    expect(lower.boundaries[0]).toBeCloseTo(quantile(sorted, 0.1), PRECISION);
    expect(higher.boundaries[1]).toBeCloseTo(quantile(sorted, 0.9), PRECISION);
  });
});

describe('progressionRuns — golden vs Swift', () => {
  const points = [
    { value: 52.3, dnf: true }, { value: 48.1, dnf: false }, { value: 61.4, dnf: false },
    { value: 44.9, dnf: true }, { value: 55.2, dnf: true }, { value: 49.6, dnf: false },
    { value: 71.0, dnf: false }, { value: 46.9, dnf: true },
  ];

  it('matches the Swift runs vertex for vertex', () => {
    const rows = section('progressionRuns').filter((l) => !l.startsWith('empty')
      && !l.startsWith('one'));
    const runs = progressionRuns(points);
    expect(runs).toHaveLength(rows.length);
    rows.forEach((line, i) => {
      const [x, y, run, color] = line.split(/\s+/);
      expect(runs[i]!.x, `v${i}.x`).toBeCloseTo(Number(x), PRECISION);
      expect(runs[i]!.y, `v${i}.y`).toBeCloseTo(Number(y), PRECISION);
      expect(runs[i]!.run, `v${i}.run`).toBe(Number(run));
      expect(runs[i]!.dnf, `v${i}.dnf`).toBe(color === 'red');
    });
  });

  it('produces nothing for fewer than two attempts', () => {
    expect(progressionRuns([])).toEqual([]);
    expect(progressionRuns([{ value: 1, dnf: false }])).toEqual([]);
  });

  it('paints the stretch LEADING INTO a DNF, not the one after it', () => {
    // The segment before a DNF is the one that went wrong; colouring the one after it would
    // blame the recovery solve.
    const runs = progressionRuns([
      { value: 10, dnf: false }, { value: 20, dnf: true }, { value: 30, dnf: false },
    ]);
    expect(runs.find((v) => v.x === 2)!.dnf).toBe(true);   // segment 1 -> 2, into the DNF
    expect(runs.find((v) => v.x === 3)!.dnf).toBe(false);  // segment 2 -> 3, out of it
  });
});

describe('axisLabel — golden vs Swift', () => {
  it('matches every probed (value, stride)', () => {
    for (const line of section('axisLabel')) {
      const [v, stride, expected] = line.split(/\s+/);
      expect(axisLabel(Number(v), Number(stride)), `v=${v} stride=${stride}`).toBe(expected);
    }
  });
});

describe('densityCurve — properties the golden cannot express', () => {
  it('integrates to ~1 over its domain', () => {
    // A KDE is a probability density; the +/-3 bandwidth padding is what makes the domain wide
    // enough to hold essentially all of it. A normalisation slip would still draw a nice hump.
    for (const [name, { values, stride }] of Object.entries(DATASETS)) {
      const curve = densityCurve(values, stride);
      let area = 0;
      for (let i = 1; i < curve.points.length; i++) {
        const a = curve.points[i - 1]!;
        const b = curve.points[i]!;
        area += (a.y + b.y) / 2 * (b.x - a.x);
      }
      expect(area, `${name} area`).toBeGreaterThan(0.97);
      expect(area, `${name} area`).toBeLessThan(1.03);
    }
  });

  it('survives a single repeated value (sigma = 0) instead of dividing by zero', () => {
    const curve = densityCurve([8.4, 8.4, 8.4], 0.2);
    expect(curve.bandwidth).toBeGreaterThan(0);
    expect(curve.points.every((p) => Number.isFinite(p.y))).toBe(true);
  });

  it('floors the bandwidth at a tenth of the stride', () => {
    // Near-identical values give a near-zero sigma; without the floor the kernel is a spike
    // narrower than the grid can sample and the chart renders empty.
    const curve = densityCurve([5.0, 5.0000001, 5.0000002], 0.25);
    expect(curve.bandwidth).toBeGreaterThanOrEqual(0.025 - 1e-12);
  });

  it('spans the data plus three bandwidths, snapped out to the stride', () => {
    for (const [name, { values, stride }] of Object.entries(DATASETS)) {
      const curve = densityCurve(values, stride);
      expect(curve.domain.lo, `${name} lo`).toBeLessThanOrEqual(Math.min(...values) - 3 * curve.bandwidth);
      expect(curve.domain.hi, `${name} hi`).toBeGreaterThanOrEqual(Math.max(...values) + 3 * curve.bandwidth);
      // Snapped to the grid: both ends land on a multiple of the stride.
      for (const edge of [curve.domain.lo, curve.domain.hi]) {
        const k = edge / curve.stride;
        expect(Math.abs(k - Math.round(k)), `${name} snap`).toBeLessThan(1e-6);
      }
    }
  });

  it('draws its gridlines across the whole domain', () => {
    for (const [name, { values, stride }] of Object.entries(DATASETS)) {
      const curve = densityCurve(values, stride);
      expect(curve.gridValues[0], `${name} first grid`).toBeCloseTo(curve.domain.lo, 6);
      const last = curve.gridValues[curve.gridValues.length - 1]!;
      expect(last, `${name} last grid`).toBeCloseTo(curve.domain.hi, 6);
      expect(curve.gridValues.length, `${name} grid count`).toBeLessThanOrEqual(13);
    }
  });
});
