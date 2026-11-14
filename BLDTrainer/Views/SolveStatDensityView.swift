import SwiftUI
import Charts

/// Density plot (Gaussian KDE, à la R's `geom_density`) of one stats-table field over the
/// last ≤100 solves — shown on the scramble page when the user taps that stat's column in
/// the idle stats table. A dotted orange rule marks the most recent solve's value.
/// Tapping the chart flips it to a progression line chart of the same window (x = attempt
/// number, DNFs plotted with a red under-area); tapping again flips back — see
/// `showProgression`.
///
/// The area under the curve is split into the three tier-color regions used by the stats
/// table's highlight policy (orange = beats < middle threshold of history, yellow = between,
/// green = beats ≥ top threshold), divided by two grey dotted lines at the corresponding
/// value quantiles. Holding a divider (~0.25 s) grabs it; dragging moves the threshold —
/// shared across all stats — with a percentile bubble above the finger, and the table's
/// highlight colors update live.
struct SolveStatDensityView: View {
    typealias StatField = SolveSessionViewModel.SolveStatField
    typealias TierThreshold = SolveSessionViewModel.TierThreshold

    let field: StatField
    let series: SolveSessionViewModel.RecentStatSeries
    /// Current tier thresholds (fraction of history a value must beat), owner-clamped.
    let middlePercentile: Double
    let topPercentile: Double
    /// Live updates while a divider line is dragged; the owner clamps and republishes.
    let onThresholdChange: (TierThreshold, Double) -> Void
    /// A divider drag ended — the owner persists the thresholds.
    let onThresholdDragEnded: () -> Void

    @State private var grabbedLine: TierThreshold?
    @State private var grabWorkItem: DispatchWorkItem?
    // Finger moved before the grab-hold elapsed — ignore the rest of this touch.
    @State private var grabDead = false
    @State private var fingerLocation: CGPoint?
    /// Toggled by tapping the chart: false = density (distribution), true = progression
    /// staircase over the same window (x = attempt number within the window).
    @State private var showProgression = false

    private var values: [Double] { series.values }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline) {
                Text(titleText)
                    .font(.caption2.bold())
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                Spacer(minLength: 8)
                // Legend for the dotted rule lives up here instead of as a mark annotation,
                // which Charts clips when the last value sits near the plot edge.
                // Density only — the progression chart has no last-solve rule.
                if !showProgression, values.last != nil {
                    HStack(spacing: 3) {
                        DashSwatch()
                            .frame(width: 14, height: 1.5)
                        Text("last solve")
                    }
                    .font(.system(size: 9))
                    .foregroundColor(.orange)
                }
                Text(showProgression ? "tap: density" : "tap: progression")
                    .font(.system(size: 9))
                    .foregroundColor(.secondary)
            }
            if values.count < 3 {
                Text("Need at least 3 solves for a density plot")
                    .font(.caption2)
                    .foregroundColor(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 60)
            } else if showProgression {
                progressionChart
            } else {
                chart
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 10)
    }

    private var titleText: String {
        let what = showProgression ? "progression" : ""
        var title = "\(field.title)\(what.isEmpty ? "" : " \(what)") — last \(series.solveCount) solve\(series.solveCount == 1 ? "" : "s")"
        if let eff = series.efficiency {
            title += String(format: " (%.1f%% efficiency)", eff * 100)
        }
        return title
    }

    /// Line chart of the same window, chronological: x = attempt number within the window
    /// (1 = oldest), y = the stat's value. DNF attempts are included (with the value they
    /// would have had) and the area under the line is painted red across the stretch leading
    /// into a DNF, green elsewhere.
    private var progressionChart: some View {
        let pts = series.points
        let vals = pts.map(\.value)
        let lo = vals.min() ?? 0
        let hi = vals.max() ?? 1
        let pad = max((hi - lo) * 0.08, 0.01)
        let base = lo - pad
        let areaPoints = Self.progressionRuns(points: pts)
        return Chart {
            progressionAreaMarks(points: areaPoints, base: base)
            progressionLineMarks(points: pts)
        }
        .chartXScale(domain: 1...Double(max(2, pts.count)))
        .chartYScale(domain: (lo - pad)...(hi + pad))
        .chartXAxis {
            AxisMarks(values: .automatic(desiredCount: 6)) {
                AxisGridLine()
                AxisValueLabel().font(.system(size: 8))
            }
        }
        .chartYAxis {
            AxisMarks(position: .leading, values: .automatic(desiredCount: 4)) {
                AxisGridLine()
                AxisValueLabel().font(.system(size: 8))
            }
        }
        .contentShape(Rectangle())
        .onTapGesture {
            withAnimation(.easeOut(duration: 0.2)) { showProgression = false }
        }
        .frame(height: 140)
    }

    /// One vertex of the colored under-area, flat so the Chart body stays trivial for the
    /// type checker: `series` groups vertices of one same-color run, `color` is pre-resolved.
    private struct AreaPoint: Identifiable {
        let id: Int
        let x: Double
        let y: Double
        let series: String
        let color: Color
    }

    /// Contiguous same-color runs of the inter-attempt segments, flattened to vertices;
    /// segment i→i+1 takes attempt i+1's DNF flag (a DNF paints the stretch leading into it
    /// red). Interior runs start a hair right of the shared boundary — Charts stacks two
    /// AreaMarks sharing an x into a spike (see `areaSegments`).
    private static func progressionRuns(points: [(value: Double, dnf: Bool)]) -> [AreaPoint] {
        var out: [AreaPoint] = []
        var runIndex = -1
        var runDNF = false
        func color(_ dnf: Bool) -> Color { (dnf ? Color.red : Color.green).opacity(0.25) }
        for j in 0..<max(points.count - 1, 0) {
            let flag = points[j + 1].dnf
            if runIndex < 0 || runDNF != flag {
                runIndex += 1
                runDNF = flag
                let x0 = Double(j + 1) + (runIndex == 0 ? 0 : 1e-4)
                out.append(AreaPoint(id: out.count, x: x0, y: points[j].value,
                                     series: "\(runIndex)", color: color(flag)))
            }
            out.append(AreaPoint(id: out.count, x: Double(j + 2), y: points[j + 1].value,
                                 series: "\(runIndex)", color: color(flag)))
        }
        return out
    }

    @ChartContentBuilder
    private func progressionAreaMarks(points: [AreaPoint], base: Double) -> some ChartContent {
        ForEach(points) { p in
            AreaMark(x: .value("Attempt", p.x),
                     yStart: .value("Base", base),
                     yEnd: .value("Value", p.y),
                     series: .value("Run", p.series))
                .foregroundStyle(p.color)
        }
    }

    @ChartContentBuilder
    private func progressionLineMarks(points: [(value: Double, dnf: Bool)]) -> some ChartContent {
        let vals: [Double] = points.map(\.value)
        ForEach(vals.indices, id: \.self) { i in
            LineMark(x: .value("Attempt", Double(i + 1)),
                     y: .value("Value", vals[i]))
                .foregroundStyle(Color.accentColor)
                .lineStyle(StrokeStyle(lineWidth: 1.5))
        }
    }

    private var chart: some View {
        let sorted = values.sorted()
        let curve = Self.densityCurve(values: values, baseStride: field.densityGridStride)
        // Left→right tier boundaries in value space. A tier percentile counts the fraction of
        // history a value BEATS, so for lower-is-better fields the green (top) region is the
        // LOW tail — quantile(1 - p) — while for higher-is-better it's the high tail.
        let boundaries: (Double, Double)
        let colors: [Color]
        if field.higherIsBetter {
            boundaries = (Self.quantile(sorted, middlePercentile), Self.quantile(sorted, topPercentile))
            colors = [.orange, .yellow, .green]
        } else {
            boundaries = (Self.quantile(sorted, 1 - topPercentile), Self.quantile(sorted, 1 - middlePercentile))
            colors = [.green, .yellow, .orange]
        }
        let segments = Self.areaSegments(curve: curve, values: values,
                                         boundaries: boundaries, colors: colors)
        return Chart {
            // `series:` is load-bearing: without it Charts merges every AreaMark in the chart
            // into ONE area series with a single style, ignoring the per-segment colors.
            ForEach(segments.indices, id: \.self) { s in
                ForEach(segments[s].points.indices, id: \.self) { i in
                    AreaMark(x: .value("Value", segments[s].points[i].x),
                             y: .value("Density", segments[s].points[i].y),
                             series: .value("Tier", "\(s)"),
                             stacking: .unstacked)
                        .foregroundStyle(segments[s].color.opacity(0.22))
                }
            }
            ForEach(curve.points.indices, id: \.self) { i in
                LineMark(x: .value("Value", curve.points[i].x),
                         y: .value("Density", curve.points[i].y))
                    .foregroundStyle(Color.accentColor)
                    .lineStyle(StrokeStyle(lineWidth: 1.5))
            }
            // Grey dotted tier dividers — hold + drag to adjust the thresholds.
            ForEach([boundaries.0, boundaries.1], id: \.self) { b in
                RuleMark(x: .value("Value", b))
                    .foregroundStyle(Color.gray)
                    .lineStyle(StrokeStyle(lineWidth: 1, dash: [3, 3]))
            }
            if let last = values.last {
                RuleMark(x: .value("Value", last))
                    .foregroundStyle(Color.orange)
                    .lineStyle(StrokeStyle(lineWidth: 1.5, dash: [4, 3]))
            }
        }
        .chartXScale(domain: curve.domain)
        .chartXAxis {
            AxisMarks(values: curve.gridValues) { value in
                AxisGridLine()
                AxisValueLabel {
                    if let v = value.as(Double.self) {
                        Text(Self.axisLabel(v, stride: curve.stride))
                            .font(.system(size: 8))
                    }
                }
            }
        }
        .chartYAxis(.hidden)
        .chartOverlay { proxy in
            GeometryReader { geo in
                let plotOrigin = geo[proxy.plotAreaFrame].origin
                ZStack(alignment: .topLeading) {
                    Rectangle()
                        .fill(Color.clear)
                        .contentShape(Rectangle())
                        .gesture(thresholdDragGesture(proxy: proxy, plotOrigin: plotOrigin))
                    // Percentile bubble above the finger while a divider is being dragged.
                    if let grabbed = grabbedLine, let finger = fingerLocation {
                        let p = grabbed == .middle ? middlePercentile : topPercentile
                        Text("\(Int((p * 100).rounded()))%")
                            .font(.caption2.monospacedDigit().bold())
                            .padding(.horizontal, 6)
                            .padding(.vertical, 3)
                            .background(Capsule().fill(Color(.systemGray5)))
                            .position(x: min(max(finger.x, 20), geo.size.width - 20),
                                      y: max(finger.y - 60, 10))
                    }
                }
            }
        }
        .frame(height: 140)
    }

    // MARK: - Divider-line dragging

    /// Hold still ~0.25 s within grab range of a divider to pick it up (haptic), then drag
    /// horizontally to move that tier threshold. Any earlier movement kills the touch — the
    /// chart has no other interactions, so nothing else competes for it.
    private func thresholdDragGesture(proxy: ChartProxy, plotOrigin: CGPoint) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { value in
                fingerLocation = value.location
                if let grabbed = grabbedLine {
                    if let v: Double = proxy.value(atX: value.location.x - plotOrigin.x) {
                        let p = Self.beatsFraction(v, sorted: values.sorted(),
                                                   higherIsBetter: field.higherIsBetter)
                        onThresholdChange(grabbed, p)
                    }
                    return
                }
                if grabWorkItem == nil && !grabDead {
                    scheduleGrab(at: value.startLocation, proxy: proxy, plotOrigin: plotOrigin)
                }
                if abs(value.translation.width) > 10 || abs(value.translation.height) > 10 {
                    grabWorkItem?.cancel()
                    grabWorkItem = nil
                    grabDead = true
                }
            }
            .onEnded { value in
                grabWorkItem?.cancel()
                grabWorkItem = nil
                let wasDead = grabDead
                grabDead = false
                fingerLocation = nil
                if grabbedLine != nil {
                    grabbedLine = nil
                    onThresholdDragEnded()
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    return
                }
                // A short, still tap (never grabbed a divider, never moved) flips over to the
                // progression chart. Handled here because this distance-0 drag would swallow a
                // plain .onTapGesture on the chart.
                if !wasDead,
                   abs(value.translation.width) < 10, abs(value.translation.height) < 10 {
                    withAnimation(.easeOut(duration: 0.2)) { showProgression = true }
                }
            }
    }

    private func scheduleGrab(at location: CGPoint, proxy: ChartProxy, plotOrigin: CGPoint) {
        let item = DispatchWorkItem {
            let sorted = values.sorted()
            let (middleValue, topValue) = field.higherIsBetter
                ? (Self.quantile(sorted, middlePercentile), Self.quantile(sorted, topPercentile))
                : (Self.quantile(sorted, 1 - middlePercentile), Self.quantile(sorted, 1 - topPercentile))
            let x = location.x - plotOrigin.x
            var nearest: (line: TierThreshold, distance: CGFloat)?
            for (line, v) in [(TierThreshold.middle, middleValue), (.top, topValue)] {
                if let pos = proxy.position(forX: v) {
                    let d = abs(pos - x)
                    if d < 28, d < (nearest?.distance ?? .infinity) { nearest = (line, d) }
                }
            }
            guard let hit = nearest else {
                grabDead = true
                return
            }
            grabbedLine = hit.line
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        }
        grabWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: item)
    }

    /// Continuous empirical "beats" fraction of `x` — the inverse of `quantile` (linearly
    /// interpolated rank), oriented to the tier convention (bigger = better result).
    private static func beatsFraction(_ x: Double, sorted: [Double], higherIsBetter: Bool) -> Double {
        guard let first = sorted.first, let last = sorted.last, sorted.count > 1 else { return 0.5 }
        let q: Double
        if x <= first {
            q = 0
        } else if x >= last {
            q = 1
        } else {
            var lo = 0, hi = sorted.count - 1
            while hi - lo > 1 {
                let mid = (lo + hi) / 2
                if sorted[mid] <= x { lo = mid } else { hi = mid }
            }
            let span = sorted[hi] - sorted[lo]
            let frac = span > 0 ? (x - sorted[lo]) / span : 0
            q = (Double(lo) + frac) / Double(sorted.count - 1)
        }
        return higherIsBetter ? q : 1 - q
    }

    // MARK: - KDE

    struct DensityCurve {
        let points: [(x: Double, y: Double)]
        let gridValues: [Double]
        let domain: ClosedRange<Double>
        let stride: Double
        let bandwidth: Double
    }

    /// Gaussian KDE with Silverman's rule-of-thumb bandwidth, evaluated on a fixed grid
    /// spanning the data ±3 bandwidths, snapped outward to the axis-grid stride.
    static func densityCurve(values: [Double], baseStride: Double) -> DensityCurve {
        let sorted = values.sorted()
        let n = Double(values.count)
        let mean = values.reduce(0, +) / n
        let sd = (values.reduce(0) { $0 + ($1 - mean) * ($1 - mean) } / max(n - 1, 1)).squareRoot()
        let iqr = quantile(sorted, 0.75) - quantile(sorted, 0.25)
        var sigma = iqr > 0 ? min(sd, iqr / 1.34) : sd
        if sigma <= 0 { sigma = baseStride }          // all values (near-)identical
        let h = max(0.9 * sigma * pow(n, -0.2), baseStride / 10)

        let stride = adaptedStride(base: baseStride,
                                   span: (sorted.last! + 3 * h) - (sorted.first! - 3 * h))
        let lo = ((sorted.first! - 3 * h) / stride).rounded(.down) * stride
        let hi = ((sorted.last! + 3 * h) / stride).rounded(.up) * stride

        let steps = 120
        var points: [(x: Double, y: Double)] = []
        points.reserveCapacity(steps + 1)
        for i in 0...steps {
            let x = lo + (hi - lo) * Double(i) / Double(steps)
            points.append((x: x, y: density(at: x, values: values, bandwidth: h)))
        }

        var gridValues: [Double] = []
        var g = lo
        while g <= hi + stride * 0.001 {
            gridValues.append(g)
            g += stride
        }
        return DensityCurve(points: points, gridValues: gridValues, domain: lo...hi,
                            stride: stride, bandwidth: h)
    }

    private static func density(at x: Double, values: [Double], bandwidth h: Double) -> Double {
        let norm = 1 / (Double(values.count) * h * (2 * Double.pi).squareRoot())
        return values.reduce(0) { acc, v in
            let u = (x - v) / h
            return acc + exp(-0.5 * u * u)
        } * norm
    }

    private struct Segment {
        let color: Color
        let points: [(x: Double, y: Double)]
    }

    /// Splits the KDE curve at the two boundary values into three colored runs. Each run gets
    /// exact boundary endpoints (density evaluated analytically) so adjacent fills meet
    /// cleanly; interior segments start a hair to the right so no two AreaMarks ever share an
    /// x value (Charts would stack same-x marks into a spike).
    private static func areaSegments(curve: DensityCurve, values: [Double],
                                     boundaries: (Double, Double), colors: [Color]) -> [Segment] {
        let lo = curve.domain.lowerBound
        let hi = curve.domain.upperBound
        let eps = (hi - lo) * 1e-6
        let cuts = [lo,
                    min(max(boundaries.0, lo), hi),
                    min(max(boundaries.1, lo), hi),
                    hi]
        var segments: [Segment] = []
        for r in 0..<3 {
            var left = cuts[r]
            let right = cuts[r + 1]
            if left >= right {
                segments.append(Segment(color: colors[r], points: []))
                continue
            }
            if r > 0 { left += eps }
            var pts: [(x: Double, y: Double)] =
                [(left, density(at: left, values: values, bandwidth: curve.bandwidth))]
            pts += curve.points.filter { $0.x > left && $0.x < right }
            pts.append((right, density(at: right, values: values, bandwidth: curve.bandwidth)))
            segments.append(Segment(color: colors[r], points: pts))
        }
        return segments
    }

    /// The per-field base spacing, doubled until the span fits ≤12 gridlines, then snapped up
    /// to a "nice" 1/2/2.5/5 ×10ᵏ value so labels stay round when the spread is wide.
    private static func adaptedStride(base: Double, span: Double) -> Double {
        var stride = base
        while span / stride > 12 { stride *= 2 }
        if stride > base {
            let mag = pow(10, floor(log10(stride)))
            let m = stride / mag
            stride = ([1.0, 2, 2.5, 5, 10].first { $0 >= m - 1e-9 } ?? 10) * mag
        }
        return stride
    }

    private static func quantile(_ sorted: [Double], _ q: Double) -> Double {
        guard sorted.count > 1 else { return sorted.first ?? 0 }
        let pos = q * Double(sorted.count - 1)
        let i = Int(pos)
        let frac = pos - Double(i)
        return i + 1 < sorted.count ? sorted[i] * (1 - frac) + sorted[i + 1] * frac : sorted[i]
    }

    /// Just enough decimals for the grid stride (0.25 → 2, 0.1/0.5 → 1, ≥1 → 0).
    private static func axisLabel(_ v: Double, stride: Double) -> String {
        let decimals: Int
        if stride >= 1 {
            decimals = 0
        } else if abs(stride * 10 - (stride * 10).rounded()) < 1e-9 {
            decimals = 1
        } else {
            decimals = 2
        }
        return String(format: "%.\(decimals)f", v)
    }

    /// Tiny horizontal dashed-line swatch for the legend.
    private struct DashSwatch: View {
        var body: some View {
            GeometryReader { geo in
                Path { p in
                    p.move(to: CGPoint(x: 0, y: geo.size.height / 2))
                    p.addLine(to: CGPoint(x: geo.size.width, y: geo.size.height / 2))
                }
                .stroke(style: StrokeStyle(lineWidth: 1.5, dash: [3, 2]))
            }
        }
    }
}

extension SolveSessionViewModel.SolveStatField {
    /// Requested x-grid spacing for the density chart (display scale). Widened by
    /// `adaptedStride` when the value spread would otherwise draw too many gridlines.
    var densityGridStride: Double {
        switch self {
        case .memo:       return 0.1
        case .exec:       return 0.2
        case .total:      return 0.25
        case .tps:        return 0.1
        case .execPerAlg: return 0.1
        case .fluency:    return 1
        }
    }
}
