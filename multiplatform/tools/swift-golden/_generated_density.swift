// Harness for the density/progression math extracted from
// `BLDTrainer/Views/SolveStatDensityView.swift`.
//
// The math there is private statics on a SwiftUI View, so it cannot be imported or run as
// written. `generate.sh` slices the two pure regions out of the real file, strips their
// `private` (this harness calls them from file scope) and pastes them into `DensityMath`
// below — so the vectors always come from the shipping source, never from a copy that can
// drift away from it.
//
// ---- stubs ----

import Foundation

/// Stands in for SwiftUI.Color: `areaSegments` only ever stores what it is handed.
struct Color: Equatable {
    let tag: String
    static let red = Color(tag: "red")
    static let green = Color(tag: "green")
    static let yellow = Color(tag: "yellow")
    static let orange = Color(tag: "orange")
    func opacity(_ o: Double) -> Color { self }
}

enum DensityMath {
// ---- extracted ----
// ---- main ----

func f(_ v: Double) -> String { String(format: "%.10f", v) }
func row(_ vs: [Double]) -> String { vs.map(f).joined(separator: " ") }

/// Plausible total times (s) — the shape a real history has: a body plus a slow tail.
let totals: [Double] = [
    52.31, 48.07, 61.44, 44.92, 55.18, 49.63, 71.02, 46.85, 53.77, 58.30,
    45.10, 63.95, 50.22, 47.66, 59.81, 42.38, 54.09, 68.73, 51.55, 46.02,
    57.24, 49.98, 44.31, 62.17, 53.06, 47.19, 65.40, 50.83, 43.75, 56.62,
]
/// The n = 3 floor — the smallest window the chart will draw at all.
let tiny: [Double] = [12.5, 14.25, 13.0]
/// Every value identical: sigma collapses to 0 and the bandwidth falls back to the stride.
let flat: [Double] = [8.4, 8.4, 8.4, 8.4, 8.4]
/// Spread wide enough to force adaptedStride to double AND then snap to a nice number.
let wide: [Double] = [1.2, 3.8, 9.5, 17.3, 24.9, 38.4, 52.1, 66.8, 81.2, 97.6]
/// Fluency, on the display scale (x100), whose base stride is 1.
let fluency: [Double] = [
    72.4, 81.9, 66.3, 78.1, 85.6, 69.7, 74.2, 88.3, 63.5, 79.8, 82.0, 71.1,
]

let datasets: [(name: String, values: [Double], stride: Double)] = [
    ("totals", totals, 0.25),
    ("tiny", tiny, 0.1),
    ("flat", flat, 0.2),
    ("wide", wide, 0.1),
    ("fluency", fluency, 1.0),
]

for (name, values, baseStride) in datasets {
    let c = DensityMath.densityCurve(values: values, baseStride: baseStride)
    print("### curve \(name)")
    print("bandwidth \(f(c.bandwidth))")
    print("stride \(f(c.stride))")
    print("domain \(f(c.domain.lowerBound)) \(f(c.domain.upperBound))")
    print("grid \(row(c.gridValues))")
    print("y \(row(c.points.map(\.y)))")
    print("x \(row(c.points.map(\.x)))")
}

print("### quantile")
let qSorted = totals.sorted()
for q in [0.0, 0.05, 0.25, 0.5, 0.75, 0.8, 0.95, 1.0] {
    print("\(f(q)) \(f(DensityMath.quantile(qSorted, q)))")
}
// Degenerate populations: a single value, and the empty array.
print("single \(f(DensityMath.quantile([7.5], 0.5)))")
print("empty \(f(DensityMath.quantile([], 0.5)))")

print("### beatsFraction")
// Probe below, at, between and above the data points, both orientations.
for x in [40.0, 42.38, 47.0, 50.0, 53.5, 71.02, 80.0] {
    let lower = DensityMath.beatsFraction(x, sorted: qSorted, higherIsBetter: false)
    let higher = DensityMath.beatsFraction(x, sorted: qSorted, higherIsBetter: true)
    print("\(f(x)) \(f(lower)) \(f(higher))")
}
print("single \(f(DensityMath.beatsFraction(3.0, sorted: [7.5], higherIsBetter: false)))")

print("### adaptedStride")
for (base, span) in [(0.25, 1.0), (0.25, 3.0), (0.25, 3.1), (0.25, 30.0), (0.1, 100.0),
                     (0.1, 7.0), (1.0, 200.0), (0.2, 12.5), (0.1, 1000.0)] {
    print("\(f(base)) \(f(span)) \(f(DensityMath.adaptedStride(base: base, span: span)))")
}

print("### areaSegments")
// Boundaries as the view computes them for a lower-is-better field at 50% / 80%.
let curve = DensityMath.densityCurve(values: totals, baseStride: 0.25)
let b0 = DensityMath.quantile(qSorted, 1 - 0.8)
let b1 = DensityMath.quantile(qSorted, 1 - 0.5)
print("boundaries \(f(b0)) \(f(b1))")
let segs = DensityMath.areaSegments(curve: curve, values: totals,
                                    boundaries: (b0, b1),
                                    colors: [.green, .yellow, .orange])
for (i, s) in segs.enumerated() {
    let first = s.points.first.map { "\(f($0.x)) \(f($0.y))" } ?? "-"
    let last = s.points.last.map { "\(f($0.x)) \(f($0.y))" } ?? "-"
    print("seg \(i) \(s.color.tag) count \(s.points.count) first \(first) last \(last)")
}
// A boundary pushed outside the domain must collapse its region to an empty run, not wrap.
let clamped = DensityMath.areaSegments(curve: curve, values: totals,
                                       boundaries: (curve.domain.lowerBound - 5,
                                                    curve.domain.upperBound + 5),
                                       colors: [.green, .yellow, .orange])
print("clamped counts \(clamped.map { String($0.points.count) }.joined(separator: " "))")

print("### progressionRuns")
// Leading DNF, an interior DNF pair, and a trailing DNF — every run boundary shape.
let pts: [(value: Double, dnf: Bool)] = [
    (52.3, true), (48.1, false), (61.4, false), (44.9, true), (55.2, true),
    (49.6, false), (71.0, false), (46.9, true),
]
for v in DensityMath.progressionRuns(points: pts) {
    print("\(f(v.x)) \(f(v.y)) \(v.series) \(v.color.tag)")
}
print("empty \(DensityMath.progressionRuns(points: []).count)")
print("one \(DensityMath.progressionRuns(points: [(1.0, false)]).count)")

print("### axisLabel")
for (v, stride) in [(1.5, 0.25), (12.0, 0.1), (100.0, 1.0), (0.75, 0.5), (2.25, 2.5), (7.0, 5.0)] {
    print("\(f(v)) \(f(stride)) \(DensityMath.axisLabel(v, stride: stride))")
}
