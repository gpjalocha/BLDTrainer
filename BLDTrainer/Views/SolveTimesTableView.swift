import SwiftUI

/// The Solve tab's swipe-LEFT page: every recorded solve of the current type, newest first,
/// with the rolling averages that ended on it.
///
/// It sits opposite the analysis page for a reason. Swiping right asks "what did I just do";
/// swiping left asks "how has the session been going" — and the stats table above the scramble
/// answers neither, because it only ever shows the newest window of each kind. Reading mo3 /
/// ao5 / ao12 *down* a column is what tells the user whether an average is drifting or whether
/// one solve is dragging it.
///
/// Read-only by design: there is no `NavigationStack` on this tab, and the reconstruction the
/// rows would open is already one swipe away in the other direction. Deleting and sorting live
/// in the Stats tab's solve history, which is the screen for editing history rather than
/// watching it.
struct SolveTimesTableView: View {
    let entries: [SolveEntry]
    let solveType: SolveType

    /// Column widths, in points. Seven columns have to fit the narrowest phone, so every one of
    /// them is sized for its widest real content ("DNF", "100.00") and nothing more.
    private static let numberWidth: CGFloat = 30
    private static let timeWidth: CGFloat = 56
    private static let avgWidth: CGFloat = 46
    private static let splitWidth: CGFloat = 42

    /// How many solves the page holds. Beyond this it is history, which the Stats tab owns —
    /// and this body is re-evaluated on every BLE packet (`SolveContentView` observes the
    /// connection), so the row count has to be bounded rather than however many solves the user
    /// has ever done. The averages are unaffected; see `SolveTimesTable.rows(for:limit:)`.
    private static let rowLimit = 200

    /// Newest first: the row the user wants is nearly always the solve they just finished.
    private var rows: [SolveTimesTable.Row] {
        SolveTimesTable.rows(for: entries, limit: Self.rowLimit).reversed()
    }

    var body: some View {
        VStack(spacing: 0) {
            Text(solveType.label)
                .font(.caption)
                .foregroundColor(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 16)
                .padding(.bottom, 4)

            if entries.isEmpty {
                Spacer()
                Text("No solves recorded yet")
                    .foregroundColor(.secondary)
                Spacer()
            } else {
                ScrollView {
                    // The header pins while the rows scroll under it — with 24 columns' worth
                    // of two-decimal numbers on screen, a scrolled-away header makes the whole
                    // table unreadable.
                    LazyVStack(spacing: 0, pinnedViews: [.sectionHeaders]) {
                        Section {
                            ForEach(rows) { row in
                                rowContent(row)
                                Divider().opacity(0.4)
                            }
                        } header: {
                            header
                        }
                    }
                }
            }
        }
        .padding(.top, 8)
        .padding(.bottom, 24)   // clear of the pager's page-indicator dots
    }

    private var header: some View {
        HStack(spacing: 0) {
            headerCell("#").frame(width: Self.numberWidth, alignment: .leading)
            Spacer(minLength: 0)
            headerCell("time").frame(width: Self.timeWidth, alignment: .trailing)
            headerCell("mo3").frame(width: Self.avgWidth, alignment: .trailing)
            headerCell("ao5").frame(width: Self.avgWidth, alignment: .trailing)
            headerCell("ao12").frame(width: Self.avgWidth, alignment: .trailing)
            headerCell("memo").frame(width: Self.splitWidth, alignment: .trailing)
            headerCell("exec").frame(width: Self.splitWidth, alignment: .trailing)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 5)
        // Opaque: the rows scroll underneath it.
        .background(Color(.systemBackground))
    }

    private func headerCell(_ title: String) -> some View {
        Text(title)
            .font(.caption2.bold())
            .foregroundColor(.secondary)
    }

    private func rowContent(_ row: SolveTimesTable.Row) -> some View {
        let entry = row.entry
        return HStack(spacing: 0) {
            Text("\(row.attempt)")
                .font(.caption2.monospacedDigit())
                .foregroundColor(.secondary)
                .frame(width: Self.numberWidth, alignment: .leading)

            Spacer(minLength: 0)

            // An orange total means a +2 is included in it; red means the solve was a DNF.
            Text(entry.dnf ? "DNF" : String(format: "%.2f", entry.totalTime))
                .font(.caption.monospacedDigit().bold())
                .foregroundColor(entry.dnf ? .red : (entry.plusTwo ? .orange : .primary))
                .frame(width: Self.timeWidth, alignment: .trailing)

            ForEach(Array(row.windows.enumerated()), id: \.offset) { _, window in
                windowCell(window).frame(width: Self.avgWidth, alignment: .trailing)
            }

            splitCell(entry.memoTime).frame(width: Self.splitWidth, alignment: .trailing)
            splitCell(entry.solveTime).frame(width: Self.splitWidth, alignment: .trailing)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 3)
    }

    /// A window that does not exist yet reads as an en dash; one the DNF convention voided
    /// reads as DNF — the two mean different things and must not share a glyph.
    @ViewBuilder
    private func windowCell(_ window: SolveSessionViewModel.WindowResult) -> some View {
        switch window {
        case .value(let v):
            Text(String(format: "%.2f", v))
                .font(.caption.monospacedDigit())
                .foregroundColor(.secondary)
        case .dnf:
            Text("DNF")
                .font(.caption2.monospacedDigit())
                .foregroundColor(.red)
        case .unavailable:
            Text("–")
                .font(.caption.monospacedDigit())
                .foregroundColor(.secondary)
        }
    }

    private func splitCell(_ v: Double) -> some View {
        Text(String(format: "%.2f", v))
            .font(.caption2.monospacedDigit())
            .foregroundColor(.secondary)
    }
}
