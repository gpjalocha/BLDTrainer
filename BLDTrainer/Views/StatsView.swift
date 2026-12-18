import SwiftUI
import Charts

/// The last training/solve context the user looked at — written by the Train and Solve tabs
/// (on appear and on selection changes), consumed by `StatsView.onAppear` so the Stats tab
/// opens on the matching section and filters. Consumed once: manual navigation inside Stats
/// isn't overridden until the user visits Train/Solve again.
enum StatsNavContext {
    enum Source {
        case solve(SolveType)
        case training(category: String, buffer: String)
    }
    static var last: Source?
}

struct StatsView: View {
    // Plain reference, deliberately NOT @EnvironmentObject: BluetoothManager publishes on every
    // BLE packet, and observing it here would re-run this body — including the table's sort —
    // per cube move (the same bug the training menu documents). Only the per-case alg sheet
    // uses it, to capture a custom alg.
    let bluetooth: BluetoothManager
    @EnvironmentObject var storage: TimesStorage
    @EnvironmentObject var solveStorage: SolveTimesStorage
    @ObservedObject private var settings = AppSettings.shared
    /// Drives the per-row book-icon color (see `AlgStatusIcon`). Mutations are rare.
    @ObservedObject private var userAlgs = UserAlgStore.shared

    @State private var selectedCategory = "corners BLD"
    /// Non-nil = the "Solves" section is active (solve history list instead of pair stats).
    /// Exactly one entry of the header dropdown (8 alg categories + 3 solve types) is active.
    @State private var selectedSolveType: SolveType?
    @State private var selectedBuffer   = "UFR"
    @State private var sortColumn: AlgColumn = .pair
    @State private var sortDescending = false
    /// Case opened in the detail sheet (density graph + attempt history).
    @State private var detailCase: TrainedCaseRef?
    /// Case opened in the blddb alg sheet (the book column).
    @State private var algSheetInfo: CaseAlgSheetInfo?
    @State private var showCleanup = false

    private let categories  = ["corners BLD", "edges BLD", "LTCT", "T2C", "parity",
                               "corners BLD 3-twists", "corners BLD 2-twists", "edges BLD twists"]
    private let ltctBufs    = ["UFR"]

    /// The single-alg table's sortable columns. Tapping a header sorts by it; tapping the
    /// active one reverses. Stat columns open on their "interesting" end (slowest / most
    /// trained first), the alg column A→Z.
    enum AlgColumn: String, CaseIterable {
        case pair  = "Alg"
        /// The book icon: which cases have a main alg, which still need the user to say what
        /// they executed. Sorts the actionable ones (needs input, then unassigned) to the top.
        case algStatus = "\u{1F4D6}"
        case count = "N"
        case avg5  = "ao5"
        case tps   = "TPS"
        var opensDescending: Bool { self != .pair && self != .algStatus }
    }

    private var availableBuffers: [String] {
        switch selectedCategory {
        case "corners BLD", "corners BLD 3-twists": return bufferAxis(user: settings.cornerBuffers)
        case "LTCT", "T2C", "corners BLD 2-twists": return ltctBufs
        case "edges BLD twists":                    return ["UF"]
        // Parity keys are "buffer swap" combinations — data-driven, since only the trained
        // combinations are worth listing.
        case "parity":
            let stored = storage.buffers(category: "parity")
            return stored.isEmpty ? ["UFR UF-UR"] : stored
        default:                                    return bufferAxis(user: settings.edgeBuffers)
        }
    }

    /// Buffer axis for the corner/edge categories: the user's current buffer list (Settings)
    /// plus any stored-data buffer keys no longer in it — data recorded under a buffer that
    /// was later removed, rotated (e.g. "UB" → "BU"), or trained pre-parametrization stays
    /// reachable forever.
    private func bufferAxis(user: [String]) -> [String] {
        let stored = storage.buffers(category: selectedCategory)
        return user + stored.filter { !user.contains($0) }.sorted()
    }

    /// One table row, with every displayed value precomputed — the sort comparators run over
    /// these, never over `storage` lookups (a comparator that re-reads storage would repeat the
    /// per-attempt averaging O(n log n) times).
    struct AlgRow: Identifiable {
        let pair: String        // canonical letters — the storage key
        let display: String     // the user's display letters
        let memo: String        // "" when the pair has no memo word of its own
        let n: Int
        let avg5: Double        // 0 = no data
        let tps5: Double        // 0 = no data
        /// The case's state (nil when the generators don't know this stored pair — e.g. data
        /// trained under a buffer whose letter map has since changed) and its alg-assignment
        /// standing, for the book column.
        let state: CubeState?
        let algStatus: UserAlgStore.AlgStatus
        var id: String { pair }
    }

    private var algRows: [AlgRow] {
        let pairs = storage.allPairs(category: selectedCategory, buffer: selectedBuffer)
        // One pass for the whole table: the case generators each build their entire case list.
        let states = BLDPairGenerator.caseStates(category: selectedCategory,
                                                 buffer: selectedBuffer, pairs: pairs)
        let rows = pairs.map { pair -> AlgRow in
            let entry = storage.entry(category: selectedCategory, buffer: selectedBuffer, pair: pair)
            let label = DisplayLetters.caseLabel(category: selectedCategory,
                                                 buffer: selectedBuffer, letters: pair)
            let display = label.text
            let word = label.word
            let state = states[pair]
            let status = state.map { userAlgs.status(forCase: AlgDatabase.stateKey($0)) }
                ?? .unassigned
            return AlgRow(pair: pair, display: display,
                          // no word set → don't echo the letters back
                          memo: label.hasWord ? word : "",
                          n: entry.count, avg5: entry.avgTotal5, tps5: entry.avgTPS5,
                          state: state, algStatus: status)
        }
        switch sortColumn {
        case .pair:  return rows.sorted { sortDescending ? $0.display > $1.display : $0.display < $1.display }
        case .algStatus:
            // Needs-input first, then unassigned, then done — reversed on a second tap. Rows
            // in the same state stay alphabetical.
            return rows.sorted { a, b in
                let (x, y) = (a.algStatus.rank, b.algStatus.rank)
                if x == y { return a.display < b.display }
                return sortDescending ? x > y : x < y
            }
        case .count: return sorted(rows) { Double($0.n) }
        case .avg5:  return sorted(rows) { $0.avg5 }
        case .tps:   return sorted(rows) { $0.tps5 }
        }
    }

    /// Sorts by a numeric column, always sinking rows without a value (0) to the bottom
    /// regardless of direction — same convention as the training menu's alg tables.
    private func sorted(_ rows: [AlgRow], by value: (AlgRow) -> Double) -> [AlgRow] {
        rows.sorted { a, b in
            let (x, y) = (value(a), value(b))
            if x == 0 || y == 0 { return x != 0 }
            return sortDescending ? x > y : x < y
        }
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if let type = selectedSolveType {
                    SolveHistoryList(type: type)
                        .id(type)  // fresh list state (confirmations/alerts) per solve type
                } else {
                    summaryRow

                    let rows = algRows
                    if rows.isEmpty {
                        Spacer()
                        VStack(spacing: 12) {
                            Image(systemName: "chart.bar.xaxis")
                                .font(.system(size: 48))
                                .foregroundColor(.secondary)
                            Text("No data yet for \(selectedBuffer)")
                                .foregroundColor(.secondary)
                            Text("Complete a training session to see stats here.")
                                .font(.caption)
                                .foregroundColor(.secondary)
                                .multilineTextAlignment(.center)
                        }
                        .padding()
                        Spacer()
                    } else {
                        List {
                            Section {
                                ForEach(rows) { row in
                                    algRow(row)
                                }
                            } header: {
                                algHeader
                            }
                        }
                        .listStyle(.plain)
                        .listSectionSpacing(0)
                        .environment(\.defaultMinListRowHeight, 26)
                    }
                }
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .principal) { selectionMenu }
                ToolbarItemGroup(placement: .navigationBarTrailing) {
                    if selectedSolveType == nil, availableBuffers.count > 1 {
                        Menu {
                            Picker("Buffer", selection: $selectedBuffer) {
                                ForEach(availableBuffers, id: \.self) { Text($0).tag($0) }
                            }
                        } label: {
                            Text(selectedBuffer).font(.subheadline.weight(.semibold))
                        }
                    }
                    Button {
                        showCleanup = true
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                }
            }
            .sheet(isPresented: $showCleanup) {
                DataCleanupSheet(scope: cleanupScope)
            }
            // Jump to whatever the user was just doing on the Train/Solve tab, then make
            // sure the buffer selection is valid (Settings buffer edits can also invalidate
            // it, e.g. the list head was rotated "UF" → "FU").
            .onAppear {
                switch StatsNavContext.last {
                case .solve(let type):
                    selectedSolveType = type
                case .training(let category, let buffer):
                    selectedSolveType = nil
                    if categories.contains(category) { selectedCategory = category }
                    if availableBuffers.contains(buffer) { selectedBuffer = buffer }
                case nil:
                    break
                }
                StatsNavContext.last = nil
                if selectedSolveType == nil, !availableBuffers.contains(selectedBuffer) {
                    selectedBuffer = availableBuffers.first ?? selectedBuffer
                }
            }
            .sheet(item: $detailCase) { ref in
                CaseDetailView(ref: ref)
            }
            .sheet(item: $algSheetInfo) { info in
                CaseAlgSheet(info: info, bluetooth: bluetooth)
            }
        }
    }

    /// The training type behind a `TimesStorage` category — only used to order the blddb
    /// lookup in the alg sheet (the fallback search covers every table anyway).
    private func pieceType(for category: String) -> PieceType {
        switch category {
        case "edges BLD":            return .edge
        case "edges BLD twists":     return .edgeTwist
        case "LTCT":                 return .ltct
        case "T2C":                  return .t2c
        case "parity":               return .parity
        case "corners BLD 3-twists": return .corner3Twist
        case "corners BLD 2-twists": return .corner2Twist
        default:                     return .corner
        }
    }

    /// Short labels for the twist categories; every other category label fits already.
    private func displayName(for category: String) -> String {
        switch category {
        case "corners BLD 3-twists": return "3-twists"
        case "corners BLD 2-twists": return "2-twists"
        case "edges BLD twists":     return "e-flips"
        default:                     return category
        }
    }

    /// The 11 mutually exclusive content selectors — 8 single-alg categories + 3 solve types —
    /// as one navigation-title dropdown. They used to be a 7-button grid plus a 3-button row
    /// under a large "Stats" title, which ate a third of the screen before any data showed.
    private var selectionMenu: some View {
        Menu {
            Section("Single algs") {
                ForEach(categories, id: \.self) { category in
                    Button {
                        selectedSolveType = nil
                        selectedCategory = category
                        // availableBuffers already reflects the new category here.
                        selectedBuffer = availableBuffers.first
                            ?? (category.hasPrefix("edges") ? "UF" : "UFR")
                    } label: {
                        if selectedSolveType == nil && selectedCategory == category {
                            Label(displayName(for: category), systemImage: "checkmark")
                        } else {
                            Text(displayName(for: category))
                        }
                    }
                }
            }
            Section("Solves") {
                ForEach(SolveType.allCases) { type in
                    Button {
                        selectedSolveType = type
                    } label: {
                        if selectedSolveType == type {
                            Label(type.label, systemImage: "checkmark")
                        } else {
                            Text(type.label)
                        }
                    }
                }
            }
        } label: {
            HStack(spacing: 4) {
                Text(selectedSolveType?.label ?? displayName(for: selectedCategory))
                    .font(.headline)
                    .lineLimit(1)
                Image(systemName: "chevron.down")
                    .font(.caption2.bold())
            }
            .foregroundColor(.primary)
        }
    }

    // MARK: - Single-alg table

    // Shared header/row column widths — the header is a separate view from the rows, so these
    // have to agree for the columns to line up.
    private var countWidth: CGFloat { 32 }
    private var statWidth:  CGFloat { 54 }
    private var bookWidth:  CGFloat { 26 }

    private var algHeader: some View {
        HStack(spacing: 0) {
            headerCell(.pair, alignment: .leading)
                .frame(maxWidth: .infinity, alignment: .leading)
            headerCell(.algStatus, alignment: .trailing).frame(width: bookWidth, alignment: .trailing)
            headerCell(.count, alignment: .trailing).frame(width: countWidth, alignment: .trailing)
            headerCell(.avg5,  alignment: .trailing).frame(width: statWidth,  alignment: .trailing)
            headerCell(.tps,   alignment: .trailing).frame(width: statWidth,  alignment: .trailing)
        }
        .padding(.vertical, 4)
        .listRowInsets(EdgeInsets(top: 0, leading: 16, bottom: 0, trailing: 16))
        // The header pins while the rows scroll under it, so it needs to be opaque.
        .listRowBackground(Color(.systemBackground))
    }

    private func headerCell(_ column: AlgColumn, alignment: HorizontalAlignment) -> some View {
        Button {
            if sortColumn == column {
                sortDescending.toggle()
            } else {
                sortColumn = column
                sortDescending = column.opensDescending
            }
        } label: {
            HStack(spacing: 2) {
                if alignment == .trailing, sortColumn == column { sortArrow }
                if column == .algStatus {
                    Image(systemName: AlgStatusIcon.systemName)
                        .font(.caption2)
                } else {
                    Text(column.rawValue)
                        .font(.caption2.bold())
                }
                if alignment == .leading, sortColumn == column { sortArrow }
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

    private func algRow(_ row: AlgRow) -> some View {
        HStack(spacing: 0) {
            HStack(spacing: 6) {
                Text(row.display)
                    .font(.subheadline.monospaced().bold())
                if !row.memo.isEmpty {
                    Text(row.memo)
                        .font(.caption2)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            // The case's algs — green assigned / orange needs your input / red none yet.
            // Borderless so the surrounding row tap still opens the case detail.
            Button {
                guard let state = row.state else { return }
                algSheetInfo = CaseAlgSheetInfo(
                    title: "\(row.display) · \(selectedBuffer)",
                    state: state,
                    preferred: AlgDatabase.preferredTable(forTraining: pieceType(for: selectedCategory)))
            } label: {
                Image(systemName: AlgStatusIcon.systemName)
                    .font(.caption)
                    .foregroundColor(row.state == nil ? .secondary
                                                      : AlgStatusIcon.color(row.algStatus))
            }
            .buttonStyle(.borderless)
            .disabled(row.state == nil)
            .frame(width: bookWidth, alignment: .trailing)

            Text("\(row.n)")
                .font(.caption.monospacedDigit())
                .foregroundColor(.secondary)
                .frame(width: countWidth, alignment: .trailing)
            Text(row.avg5 == 0 ? "-" : String(format: "%.2f", row.avg5))
                .font(.subheadline.monospacedDigit())
                .foregroundColor(timeColor(row.avg5))
                .frame(width: statWidth, alignment: .trailing)
            Text(row.tps5 == 0 ? "-" : String(format: "%.1f", row.tps5))
                .font(.subheadline.monospacedDigit())
                .foregroundColor(.secondary)
                .frame(width: statWidth, alignment: .trailing)
        }
        .padding(.vertical, 3)
        .contentShape(Rectangle())
        .onTapGesture {
            detailCase = TrainedCaseRef(category: selectedCategory,
                                        buffer: selectedBuffer, pair: row.pair)
        }
        .listRowInsets(EdgeInsets(top: 0, leading: 16, bottom: 0, trailing: 16))
    }

    private var summaryRow: some View {
        let entries = storage.allPairs(category: selectedCategory, buffer: selectedBuffer)
            .map { storage.entry(category: selectedCategory, buffer: selectedBuffer, pair: $0) }
        let practiced = entries.filter { $0.count > 0 }
        // Distribution over the speed tiers instead of an overall average — one mean across
        // hundreds of cases says nothing, whereas the tier counts are what the user trains on.
        let fast   = practiced.filter { $0.avgTotal5 < 2.0 }.count
        let medium = practiced.filter { $0.avgTotal5 >= 2.0 && $0.avgTotal5 < 3.0 }.count
        let slow   = practiced.filter { $0.avgTotal5 >= 3.0 }.count

        return HStack(spacing: 0) {
            SummaryCell(value: "\(practiced.count)", label: "Trained")
            Divider().frame(height: 32)
            SummaryCell(value: "\(fast)", label: "< 2s", color: .green)
            Divider().frame(height: 32)
            SummaryCell(value: "\(medium)", label: "2–3s", color: .yellow)
            Divider().frame(height: 32)
            SummaryCell(value: "\(slow)", label: "≥ 3s", color: .red)
        }
        .padding(.vertical, 6)
        .background(Color(.secondarySystemBackground))
    }

    /// What the cleanup sheet operates on — the active alg category+buffer, or the active
    /// solve type.
    private var cleanupScope: DataCleanupSheet.Scope {
        if let type = selectedSolveType { return .solves(type) }
        return .algs(category: selectedCategory, buffer: selectedBuffer)
    }
}

/// Speed tiers for a case's average (green < 2 s, yellow < 3 s, red beyond); gray when there's
/// no data.
private func timeColor(_ t: Double) -> Color {
    if t == 0  { return .gray }
    if t < 2.0 { return .green }
    if t < 3.0 { return .yellow }
    return .red
}

struct SummaryCell: View {
    let value: String
    let label: String
    /// Tints the value — used by the Stats summary's speed-tier counts.
    var color: Color = .primary
    var body: some View {
        VStack(spacing: 2) {
            Text(value)
                .font(.headline.monospacedDigit())
                .foregroundColor(color)
            Text(label)
                .font(.caption2)
                .foregroundColor(.secondary)
        }
        .frame(maxWidth: .infinity)
    }
}

// MARK: - Case detail (density graph + attempt history)

struct TrainedCaseRef: Identifiable {
    let category: String
    let buffer: String
    let pair: String            // canonical letters (storage key)
    var id: String { "\(category)|\(buffer)|\(pair)" }

    /// How this case is labeled for the user (display letters, plus whatever extra letter the
    /// case type is memorized with) and the plain pair its memo word is keyed by.
    var label: DisplayLetters.CaseLabel {
        DisplayLetters.caseLabel(category: category, buffer: buffer, letters: pair)
    }
}

/// Per-case drill-down: KDE density of all recorded times, summary stats, and the full
/// attempt list (newest first) with timestamps and swipe-to-delete for single attempts.
struct CaseDetailView: View {
    let ref: TrainedCaseRef
    @EnvironmentObject var storage: TimesStorage
    @Environment(\.dismiss) private var dismiss

    private var entry: TimesStorage.TimingEntry {
        storage.entry(category: ref.category, buffer: ref.buffer, pair: ref.pair)
    }

    /// "react 0.62 · exec 1.18 · 6.8 tps · flu 84" for one attempt, dropping whatever wasn't
    /// recorded (legacy attempts have no fluency, very old ones no split at all).
    private func attemptSplit(_ i: Int) -> String {
        let e = entry
        var parts: [String] = []
        if let r = e.reaction(forAttempt: i) { parts.append(String(format: "react %.2f", r)) }
        if let x = e.exec(forAttempt: i)     { parts.append(String(format: "exec %.2f", x)) }
        if let t = e.tps(forAttempt: i), t > 0 { parts.append(String(format: "%.1f tps", t)) }
        if let f = e.fluency(forAttempt: i)  { parts.append(String(format: "flu %.0f", f * 100)) }
        return parts.joined(separator: " · ")
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    HStack(spacing: 0) {
                        SummaryCell(value: "\(entry.count)", label: "N")
                        Divider().frame(height: 40)
                        SummaryCell(value: entry.count == 0 ? "-" : String(format: "%.2f", entry.avgTrimmed),
                                    label: "avg")
                        Divider().frame(height: 40)
                        SummaryCell(value: entry.avgTotal5 == 0 ? "-" : String(format: "%.2f", entry.avgTotal5),
                                    label: "avg 5")
                        Divider().frame(height: 40)
                        SummaryCell(value: entry.totalTime.min().map { String(format: "%.2f", $0) } ?? "-",
                                    label: "best")
                    }
                }

                // The split the table's single "ao5" hides: how much of the time was reaction
                // (recognition) versus execution, and how the execution itself went.
                Section {
                    HStack(spacing: 0) {
                        SummaryCell(value: entry.avgReaction5 == 0 ? "-" : String(format: "%.2f", entry.avgReaction5),
                                    label: "react 5")
                        Divider().frame(height: 40)
                        SummaryCell(value: entry.avgExec5 == 0 ? "-" : String(format: "%.2f", entry.avgExec5),
                                    label: "exec 5")
                        Divider().frame(height: 40)
                        SummaryCell(value: entry.avgTPS5 == 0 ? "-" : String(format: "%.1f", entry.avgTPS5),
                                    label: "tps 5")
                        Divider().frame(height: 40)
                        SummaryCell(value: entry.avgFluency5 == 0 ? "-" : String(format: "%.0f", entry.avgFluency5 * 100),
                                    label: "fluency 5")
                    }
                }

                if entry.totalTime.count >= 3 {
                    // Two swipable pages: time distribution (KDE) and progress over attempts.
                    Section {
                        TabView {
                            CaseTimesDensityChart(times: entry.totalTime)
                                .padding(.bottom, 24)  // keep the page dots off the x-axis labels
                            CaseProgressChart(times: entry.totalTime)
                                .padding(.bottom, 24)
                        }
                        .tabViewStyle(.page(indexDisplayMode: .always))
                        .indexViewStyle(.page(backgroundDisplayMode: .always))
                        .frame(height: 196)
                    }
                }

                Section("Attempts") {
                    HStack {
                        Text("time")
                        Spacer()
                        Text("executed")
                    }
                    .font(.caption.bold())
                    .foregroundColor(.secondary)

                    // Newest first; delete by the ORIGINAL index into the entry's history.
                    ForEach(Array(entry.totalTime.indices).reversed(), id: \.self) { i in
                        VStack(alignment: .leading, spacing: 1) {
                            HStack {
                                Text(String(format: "%.2f s", entry.totalTime[i]))
                                    .font(.subheadline.monospacedDigit().bold())
                                Spacer()
                                Text(entry.timestamp(forAttempt: i)
                                        .map { $0.formatted(date: .abbreviated, time: .shortened) } ?? "—")
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                            let split = attemptSplit(i)
                            if !split.isEmpty {
                                Text(split)
                                    .font(.caption2.monospacedDigit())
                                    .foregroundColor(.secondary)
                            }
                        }
                        .swipeActions(edge: .trailing) {
                            Button(role: .destructive) {
                                storage.deleteAttempt(category: ref.category, buffer: ref.buffer,
                                                      pair: ref.pair, at: i)
                            } label: {
                                Label("Delete", systemImage: "trash")
                            }
                        }
                    }
                }
            }
            .navigationTitle("\(ref.label.text) — \(ref.label.word)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            // Deleting the last attempt removes the pair from storage — nothing left to show.
            .onChange(of: entry.count) { newCount in
                if newCount == 0 { dismiss() }
            }
        }
    }
}

/// Plain single-color KDE density of one case's recorded times (same estimator as the solve
/// tab's stat density plot and the training finished-screen chart).
struct CaseTimesDensityChart: View {
    let times: [Double]

    var body: some View {
        let curve = SolveStatDensityView.densityCurve(values: times, baseStride: 0.25)
        VStack(alignment: .leading, spacing: 4) {
            Text("Distribution")
                .font(.caption2.bold())
                .foregroundColor(.secondary)
            densityChart(curve)
        }
    }

    private func densityChart(_ curve: SolveStatDensityView.DensityCurve) -> some View {
        Chart {
            ForEach(curve.points.indices, id: \.self) { i in
                AreaMark(x: .value("Time", curve.points[i].x),
                         y: .value("Density", curve.points[i].y))
                    .foregroundStyle(Color.orange.opacity(0.2))
                LineMark(x: .value("Time", curve.points[i].x),
                         y: .value("Density", curve.points[i].y))
                    .foregroundStyle(Color.orange)
                    .lineStyle(StrokeStyle(lineWidth: 1.5))
            }
        }
        .chartXScale(domain: curve.domain)
        .chartXAxis {
            AxisMarks(values: curve.gridValues) { value in
                AxisGridLine()
                AxisValueLabel {
                    if let v = value.as(Double.self) {
                        Text(String(format: curve.stride < 1 ? "%.2f" : "%.0f", v))
                            .font(.system(size: 8))
                    }
                }
            }
        }
        .chartYAxis(.hidden)
        .frame(height: 140)
    }
}

/// Progress-over-time line chart for one case: x = attempt number (oldest first),
/// y = recorded time. Second page of the case-detail chart pager.
struct CaseProgressChart: View {
    let times: [Double]

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Progress")
                .font(.caption2.bold())
                .foregroundColor(.secondary)
            Chart {
                ForEach(times.indices, id: \.self) { i in
                    LineMark(x: .value("Attempt", i + 1),
                             y: .value("Time", times[i]))
                        .foregroundStyle(Color.orange)
                        .lineStyle(StrokeStyle(lineWidth: 1.5))
                        .symbol(.circle)
                        .symbolSize(20)
                }
            }
            .chartXScale(domain: 1...max(times.count, 2))
            .chartYScale(domain: 0...((times.max() ?? 1) * 1.1))
            .chartXAxis {
                AxisMarks(values: .automatic(desiredCount: min(times.count, 8))) { value in
                    AxisGridLine()
                    AxisValueLabel {
                        if let v = value.as(Int.self) {
                            Text("\(v)")
                                .font(.system(size: 8))
                        }
                    }
                }
            }
            .frame(height: 140)
        }
    }
}

// MARK: - Data cleanup

/// Bulk removal of junk attempts — a session left running, a cube put down mid-alg — which
/// otherwise poison every average forever. Deletes by a time cutoff over a chosen scope, with
/// a live count of what would go before anything is touched.
struct DataCleanupSheet: View {
    enum Scope {
        case algs(category: String, buffer: String)
        case solves(SolveType)
    }

    /// Which slice of the data the cutoff applies to. The wording differs per mode, so the
    /// picker is built from these rather than a shared enum.
    enum Extent: Hashable {
        case current      // this buffer / this solve type
        case category     // all buffers of this category (algs only)
        case everything   // all training data / all solve types
    }

    let scope: Scope
    @EnvironmentObject var storage: TimesStorage
    @EnvironmentObject var solveStorage: SolveTimesStorage
    @Environment(\.dismiss) private var dismiss

    @State private var thresholdText = ""
    @State private var extent: Extent = .current
    @State private var showConfirm = false
    @State private var removedCount: Int?

    private var isSolves: Bool { if case .solves = scope { return true }; return false }
    private var defaultThreshold: Double { isSolves ? 180 : 30 }

    private var threshold: Double {
        Double(thresholdText.replacingOccurrences(of: ",", with: ".")) ?? defaultThreshold
    }

    /// How many attempts/solves the current cutoff + extent would delete.
    private var affected: Int {
        switch scope {
        case .algs(let category, let buffer):
            switch extent {
            case .current:    return storage.outlierCount(above: threshold, category: category, buffer: buffer)
            case .category:   return storage.outlierCount(above: threshold, category: category)
            case .everything: return storage.outlierCount(above: threshold)
            }
        case .solves(let type):
            return solveStorage.countSlower(than: threshold, type: extent == .everything ? nil : type)
        }
    }

    private var unit: String { isSolves ? "solve" : "attempt" }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    HStack {
                        Text("Slower than")
                        Spacer()
                        TextField(String(format: "%.0f", defaultThreshold), text: $thresholdText)
                            .keyboardType(.decimalPad)
                            .multilineTextAlignment(.trailing)
                            .frame(width: 70)
                        Text("s").foregroundColor(.secondary)
                    }
                    Picker("Apply to", selection: $extent) {
                        switch scope {
                        case .algs(let category, let buffer):
                            Text(buffer).tag(Extent.current)
                            Text("All of \(category)").tag(Extent.category)
                            Text("All training data").tag(Extent.everything)
                        case .solves(let type):
                            Text(type.label).tag(Extent.current)
                            Text("All solve types").tag(Extent.everything)
                        }
                    }
                } header: {
                    Text("Remove outliers")
                } footer: {
                    Text(affected == 0
                         ? "Nothing over this cutoff."
                         : "\(affected) \(unit)\(affected == 1 ? "" : "s") will be deleted permanently.")
                }

                Section {
                    Button(role: .destructive) {
                        showConfirm = true
                    } label: {
                        Text("Remove \(affected) \(unit)\(affected == 1 ? "" : "s")")
                    }
                    .disabled(affected == 0)
                }

                if case .solves(let type) = scope {
                    Section {
                        Button(role: .destructive) {
                            solveStorage.deleteAll(type: type)
                            dismiss()
                        } label: {
                            Text("Delete all \(type.label) solves")
                        }
                        .disabled(solveStorage.entries(for: type).isEmpty)
                    }
                }

                if let removedCount {
                    Section {
                        Label("Removed \(removedCount) \(unit)\(removedCount == 1 ? "" : "s")",
                              systemImage: "checkmark.circle.fill")
                            .foregroundColor(.green)
                    }
                }
            }
            .navigationTitle("Clean up data")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .confirmationDialog("Delete \(affected) \(unit)\(affected == 1 ? "" : "s")?",
                                isPresented: $showConfirm, titleVisibility: .visible) {
                Button("Delete", role: .destructive) { remove() }
            } message: {
                Text("This cannot be undone.")
            }
            .onAppear {
                if thresholdText.isEmpty { thresholdText = String(format: "%.0f", defaultThreshold) }
            }
        }
    }

    private func remove() {
        switch scope {
        case .algs(let category, let buffer):
            switch extent {
            case .current:    removedCount = storage.removeOutliers(above: threshold, category: category, buffer: buffer)
            case .category:   removedCount = storage.removeOutliers(above: threshold, category: category)
            case .everything: removedCount = storage.removeOutliers(above: threshold)
            }
        case .solves(let type):
            removedCount = solveStorage.removeSlower(than: threshold, type: extent == .everything ? nil : type)
        }
    }
}

#Preview {
    StatsView(bluetooth: BluetoothManager())
        .environmentObject(TimesStorage.shared)
        .environmentObject(SolveTimesStorage.shared)
}
