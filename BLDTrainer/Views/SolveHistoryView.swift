import SwiftUI

/// Solve list for one solve type — embedded in StatsView's "Solves" mode (the old standalone
/// "Solve History" screen migrated there). Tapping a solve opens the same reconstruction view
/// as the Solve tab's analysis page; entries recorded before raw move capture existed show an
/// explanatory alert instead.
struct SolveHistoryList: View {
    @EnvironmentObject var storage: SolveTimesStorage
    let type: SolveType
    @State private var showNoReconstructionAlert = false
    @State private var sortColumn: Column = .number
    @State private var sortDescending = true   // newest solve first

    /// The table's sortable columns. Stat columns open descending (slowest / fastest-turning
    /// first — the ones worth looking at), the attempt column newest-first.
    enum Column: String, CaseIterable {
        case number = "#"
        case total  = "Total"
        case memo   = "Memo"
        case exec   = "Exec"
        case tps    = "TPS"
    }

    /// One row with its displayed values precomputed — in particular the move count, which
    /// otherwise means decoding the compact move stream inside a sort comparator.
    private struct Row: Identifiable {
        let entry: SolveEntry
        let number: Int          // 1-based attempt number in chronological order
        let tps: Double?         // nil for entries recorded before raw move capture
        var id: UUID { entry.id }
    }

    private static let numberWidth: CGFloat = 46
    private static let totalWidth:  CGFloat = 58
    private static let statWidth:   CGFloat = 48

    private var rows: [Row] {
        let all = storage.entries(for: type)
        let rows = all.enumerated().map { i, entry -> Row in
            // Move count without decoding: the compact form is one character per move.
            let moveCount = entry.movesCompact?.count ?? entry.moves?.count ?? 0
            let tps = moveCount > 0 && entry.solveTime > 0
                ? Double(moveCount) / entry.solveTime : nil
            return Row(entry: entry, number: i + 1, tps: tps)
        }
        return rows.sorted { a, b in
            let (x, y) = (value(a, sortColumn), value(b, sortColumn))
            // Rows without a value for the sorted column (a DNF has no total, a legacy entry
            // no TPS) always sink, whichever direction is active.
            guard let x else { return false }
            guard let y else { return true }
            return sortDescending ? x > y : x < y
        }
    }

    private func value(_ row: Row, _ column: Column) -> Double? {
        switch column {
        case .number: return Double(row.number)
        case .total:  return row.entry.dnf ? nil : row.entry.totalTime
        case .memo:   return row.entry.memoTime
        case .exec:   return row.entry.solveTime
        case .tps:    return row.tps
        }
    }

    var body: some View {
        let rows = rows
        List {
            if rows.isEmpty {
                Text("No solves recorded yet")
                    .foregroundColor(.secondary)
            } else {
                Section {
                    ForEach(rows) { row in
                        if row.entry.hasReconstructionData {
                            NavigationLink {
                                SolveReconstructionView(entry: row.entry, type: type)
                            } label: {
                                rowContent(row)
                            }
                            .listRowInsets(EdgeInsets(top: 0, leading: 16, bottom: 0, trailing: 12))
                        } else {
                            Button {
                                showNoReconstructionAlert = true
                            } label: {
                                rowContent(row)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .listRowInsets(EdgeInsets(top: 0, leading: 16, bottom: 0, trailing: 16))
                        }
                    }
                    .onDelete { offsets in
                        for i in offsets { storage.delete(type: type, id: rows[i].id) }
                    }
                } header: {
                    header
                }
            }
        }
        .listStyle(.plain)
        .listSectionSpacing(0)
        .environment(\.defaultMinListRowHeight, 30)
        .alert("Reconstruction Unavailable", isPresented: $showNoReconstructionAlert) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("Cannot show the reconstruction — this solve was recorded with an older version of the app.")
        }
    }

    private var header: some View {
        HStack(spacing: 0) {
            headerCell(.number, leading: true).frame(width: Self.numberWidth, alignment: .leading)
            Spacer(minLength: 0)
            headerCell(.total).frame(width: Self.totalWidth, alignment: .trailing)
            headerCell(.memo).frame(width: Self.statWidth, alignment: .trailing)
            headerCell(.exec).frame(width: Self.statWidth, alignment: .trailing)
            headerCell(.tps).frame(width: Self.statWidth, alignment: .trailing)
        }
        .padding(.vertical, 4)
        .listRowInsets(EdgeInsets(top: 0, leading: 16, bottom: 0, trailing: 16))
        // The header pins while the rows scroll under it, so it needs to be opaque.
        .listRowBackground(Color(.systemBackground))
    }

    private func headerCell(_ column: Column, leading: Bool = false) -> some View {
        Button {
            if sortColumn == column {
                sortDescending.toggle()
            } else {
                sortColumn = column
                sortDescending = true
            }
        } label: {
            HStack(spacing: 2) {
                if !leading, sortColumn == column { sortArrow }
                Text(column.rawValue).font(.caption2.bold())
                if leading, sortColumn == column { sortArrow }
            }
            .foregroundColor(sortColumn == column ? .orange : .secondary)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var sortArrow: some View {
        Image(systemName: sortDescending ? "arrowtriangle.down.fill" : "arrowtriangle.up.fill")
            .font(.system(size: 7))
    }

    private func rowContent(_ row: Row) -> some View {
        let entry = row.entry
        return HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 0) {
                Text("#\(row.number)")
                    .font(.caption.monospacedDigit())
                Text(entry.date, format: .dateTime.day().month(.twoDigits))
                    .font(.system(size: 9))
                    .foregroundColor(.secondary)
            }
            .frame(width: Self.numberWidth, alignment: .leading)

            Spacer(minLength: 0)

            // An orange total means a +2 is included in it.
            Text(entry.dnf ? "DNF" : String(format: "%.2f", entry.totalTime))
                .font(.subheadline.monospacedDigit().bold())
                .foregroundColor(entry.dnf ? .red : (entry.plusTwo ? .orange : .primary))
                .frame(width: Self.totalWidth, alignment: .trailing)
            Text(String(format: "%.2f", entry.memoTime))
                .font(.caption.monospacedDigit())
                .foregroundColor(.secondary)
                .frame(width: Self.statWidth, alignment: .trailing)
            Text(String(format: "%.2f", entry.solveTime))
                .font(.caption.monospacedDigit())
                .foregroundColor(.secondary)
                .frame(width: Self.statWidth, alignment: .trailing)
            Text(row.tps.map { String(format: "%.1f", $0) } ?? "-")
                .font(.caption.monospacedDigit())
                .foregroundColor(.secondary)
                .frame(width: Self.statWidth, alignment: .trailing)
        }
        .padding(.vertical, 3)
    }
}

private extension SolveEntry {
    /// Whether this entry carries a usable raw move stream (same validity check the stats
    /// graphs use) — entries from before raw capture existed have neither form.
    var hasReconstructionData: Bool {
        guard let moves = decodedMoves, let times = decodedMoveTimes else { return false }
        return !moves.isEmpty && moves.count == times.count
    }
}

/// Full-screen reconstruction of one recorded solve — reuses `SolveAnalysisView` so it is
/// exactly the Solve tab's swipe-right analysis page (execution graph + per-alg rows).
struct SolveReconstructionView: View {
    let entry: SolveEntry
    /// Which list the entry lives in — needed to write back the row's "which alg did I do"
    /// picks (`SolveTimesStorage` is keyed by solve type).
    let type: SolveType
    @EnvironmentObject private var bluetooth: BluetoothManager
    @State private var analysis: [AnalyzedAlg]?
    @State private var extraMoveIndices: Set<Int> = []

    /// "total/memo" for a finished solve, "DNF(total/memo)" for a DNF — the memo split is the
    /// half of a BLD result the total alone hides.
    private var title: String {
        let split = String(format: "%.2f/%.2f", entry.totalTime, entry.memoTime)
        return entry.dnf ? "DNF(\(split))" : split
    }

    var body: some View {
        Group {
            if let analysis {
                SolveAnalysisView(analysis: analysis,
                                  scramble: entry.scramble,
                                  memoTime: entry.memoTime,
                                  moveTimes: entry.decodedMoveTimes ?? [],
                                  finishTime: entry.memoTime + entry.solveTime,
                                  extraMoveIndices: extraMoveIndices,
                                  bluetooth: bluetooth,
                                  solveID: entry.id,
                                  solveType: type,
                                  storedAlgPicks: entry.decodedAlgPicks)
            } else {
                CubeLoadingView(label: "Analyzing solve…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .task {
            let moves = entry.decodedMoves ?? []
            let times = entry.decodedMoveTimes ?? []
            let dnf = entry.dnf
            let scramble = entry.scramble
            let (analyzed, highlights) = await Task.detached(priority: .userInitiated) { () -> ([AnalyzedAlg], Set<Int>) in
                // Stored DNFs get the same mistake localization as a live one: the residual is
                // rebuilt by replaying scramble + solve moves from solved (exactly the tracked
                // state at stop time). Legacy entries without a recorded scramble can't be
                // replayed — skip rather than localize against a wrong residual.
                var localization: SolveMistakeLocalizer.Localization?
                if dnf, !scramble.isEmpty, !moves.isEmpty {
                    var residual = CubeState.solved
                    residual.applyAlgorithm(scramble)
                    for m in moves { residual.applyMoveString(m) }
                    localization = SolveMistakeLocalizer.localize(moves: moves, residual: residual)
                }
                // Localized extra moves → reconstruct as the successful solve it almost was,
                // with the extras re-inserted for the yellow rendering; highlights then narrow
                // from the localizer's union to the verified window. Falls back to the plain
                // analysis (union highlights) when no correction verifies.
                if let localization,
                   let corrected = SolveAnalyzer.analyzeExcludingExtras(moves: moves, times: times,
                                                                        localization: localization,
                                                                        scramble: scramble) {
                    return (corrected.algs, corrected.extraIndices)
                }
                return (SolveAnalyzer.analyze(moves: moves, times: times),
                        localization?.highlightIndices ?? [])
            }.value
            analysis = analyzed
            extraMoveIndices = highlights
        }
    }
}
