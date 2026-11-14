import SwiftUI
import Charts

/// The "stats" page of the solve tab pager: six mini line graphs (x = attempt number,
/// y = seconds, or turns/s for TPS) over the last 5/12/100 solves of the current type.
struct SolveStatsGraphsView: View {
    /// Full chronological history for the current solve type.
    let entries: [SolveEntry]

    @State private var window = 5
    /// nil = first computation still running (show a spinner, not "no data"); on later
    /// recomputes the previous points stay visible until the new ones land.
    @State private var points: [SolveStatPoint]?

    private static let windowOptions = [5, 12, 100]

    var body: some View {
        VStack(spacing: 10) {
            Picker("Range", selection: $window) {
                ForEach(Self.windowOptions, id: \.self) { n in
                    Text("Last \(n)").tag(n)
                }
            }
            .pickerStyle(.segmented)
            .padding(.horizontal, 16)

            if entries.isEmpty {
                Spacer()
                Text("No solves yet")
                    .foregroundColor(.secondary)
                Spacer()
            } else if let points {
                Spacer(minLength: 0)
                Grid(horizontalSpacing: 8, verticalSpacing: 14) {
                    GridRow {
                        pane(points, "Memo", format: "%.2f") { $0.memo }
                        pane(points, "Avg TPS", format: "%.1f") { $0.tps }
                        pane(points, "Exec", format: "%.2f") { $0.exec }
                    }
                    GridRow {
                        pane(points, "Alg pause", format: "%.2f") { $0.avgPause }
                        pane(points, "Total", format: "%.2f") { $0.total }
                        pane(points, "Avg alg", format: "%.2f") { $0.avgAlgExec }
                    }
                }
                .padding(.horizontal, 10)
                Spacer(minLength: 0)
            } else {
                Spacer()
                CubeLoadingView(label: "Computing stats…")
                Spacer()
            }
        }
        .padding(.top, 4)
        // Recompute off-main whenever the window or the underlying history changes (a new
        // solve appends an entry; switching solve type swaps the whole array).
        .task(id: "\(window)-\(entries.count)-\(entries.last?.id.uuidString ?? "")") {
            let slice = Array(entries.suffix(window))
            let startAttempt = entries.count - slice.count + 1
            points = await Task.detached(priority: .userInitiated) {
                SolveGraphStats.points(for: slice, startAttempt: startAttempt)
            }.value
        }
    }

    private func pane(_ points: [SolveStatPoint], _ title: String, format: String, _ value: @escaping (SolveStatPoint) -> Double?) -> some View {
        let data: [(attempt: Int, value: Double)] = points.compactMap { p in
            value(p).map { (attempt: p.attempt, value: $0) }
        }
        return VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(title)
                    .font(.caption2)
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                Spacer(minLength: 0)
                Text(data.last.map { String(format: format, $0.value) } ?? "–")
                    .font(.caption.monospacedDigit().bold())
            }
            if data.count >= 2 {
                // Move-derived metrics exist only for solves recorded with raw move data —
                // older history has none, so these charts can cover fewer solves than the
                // selected range (the count makes that visible instead of looking frozen).
                if data.count < points.count {
                    chart(data)
                        .overlay(alignment: .topTrailing) {
                            Text("\(data.count)/\(points.count)")
                                .font(.system(size: 8))
                                .foregroundColor(.secondary)
                        }
                } else {
                    chart(data)
                }
            } else {
                Text(data.isEmpty ? (points.isEmpty ? "no data" : "no move data yet") : "1 solve with move data")
                    .font(.system(size: 9))
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity, minHeight: 90, maxHeight: 90)
            }
        }
        .frame(maxWidth: .infinity)
    }

    private func chart(_ data: [(attempt: Int, value: Double)]) -> some View {
        Chart(data, id: \.attempt) { item in
            LineMark(
                x: .value("Attempt", item.attempt),
                y: .value("Value", item.value)
            )
            .lineStyle(StrokeStyle(lineWidth: 1.5))
            .interpolationMethod(.monotone)
            if data.count <= 20 {
                PointMark(
                    x: .value("Attempt", item.attempt),
                    y: .value("Value", item.value)
                )
                .symbolSize(14)
            }
        }
        .chartXScale(domain: xDomain(data))
        .chartXAxis {
            AxisMarks(values: .automatic(desiredCount: 3)) {
                AxisGridLine()
                AxisValueLabel()
                    .font(.system(size: 8))
            }
        }
        .chartYAxis {
            AxisMarks(position: .leading, values: .automatic(desiredCount: 3)) {
                AxisGridLine()
                AxisValueLabel()
                    .font(.system(size: 8))
            }
        }
        .frame(height: 90)
    }

    /// Integer attempt-number domain with a hair of padding so single-step ranges still render.
    private func xDomain(_ data: [(attempt: Int, value: Double)]) -> ClosedRange<Int> {
        let lo = data.map(\.attempt).min() ?? 0
        let hi = data.map(\.attempt).max() ?? 1
        return lo...(max(hi, lo + 1))
    }
}
