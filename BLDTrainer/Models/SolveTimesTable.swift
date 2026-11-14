import Foundation

/// The times table's rows — one recorded solve per row, carrying the rolling averages that
/// ENDED on it.
///
/// The complement of the idle stats table above the scramble, not a second copy of it: that
/// one shows a single window per row ("what is my ao5 right now"), this one shows a single
/// SOLVE per row, so the averages read *down* the column as the shape of the session — whether
/// the ao5 was climbing, or whether one solve dragged it.
///
/// The averages go through `SolveSessionViewModel.windowValue`, which is why that method and
/// `StatSample` stopped being private: the WCA conventions behind mo3/ao5/ao12 (a single DNF is
/// the dropped worst, two make the average a DNF, mo3 is untrimmed and any DNF voids it) are
/// subtle enough that a second implementation of them here would eventually disagree with the
/// table two panels away about the very same five solves.
///
/// Pure — entries in, rows out — so `SolveTimesTableTests` can pin the window offsets without a
/// storage, a session or a view. Being one solve out of step still renders as a plausible
/// column of numbers, which is exactly the kind of bug that survives being looked at.
enum SolveTimesTable {

    /// The kinds a row carries, in column order after the solve's own time.
    static let kinds: [SolveSessionViewModel.SolveStatKind] = [.mo3, .ao5, .ao12]

    struct Row: Identifiable {
        let entry: SolveEntry
        /// 1-based attempt number in chronological order — the numbering the history list uses.
        let attempt: Int
        /// Trailing averages ending on this solve, in `kinds` order. `.unavailable` = the
        /// window does not exist yet (too few solves), which is a different thing from `.dnf`.
        let windows: [SolveSessionViewModel.WindowResult]

        var id: UUID { entry.id }
        var isDNF: Bool { entry.dnf }
    }

    /// Per-solve rows with trailing mo3 / ao5 / ao12, oldest first.
    ///
    /// Only the TOTAL is averaged; the memo and exec columns are the solve's own splits, since
    /// a rolling memo average is already a column of the stats table and a second one here
    /// would say nothing new about the solve the row is about.
    ///
    /// `limit` bounds how many rows are BUILT, not what the averages see: the sample pass still
    /// runs over the whole history, so the oldest returned row's ao12 is the same number it
    /// would be without a limit. It exists because the view lives on a screen that re-renders on
    /// every BLE packet, and a row carries a whole `SolveEntry` — building thousands of them
    /// thirty times a second is the per-packet cost this app has been bitten by before.
    static func rows(for entries: [SolveEntry], limit: Int? = nil) -> [Row] {
        // One cheap pass over everything; the sorting happens per window below.
        let samples: [SolveSessionViewModel.StatSample] = entries.map {
            $0.dnf ? .dnf($0.totalTime) : .value($0.totalTime)
        }
        let start = limit.map { Swift.max(0, entries.count - $0) } ?? 0
        return (start..<entries.count).map { i in
            let windows = kinds.map { kind -> SolveSessionViewModel.WindowResult in
                let size = kind.windowSize
                guard i + 1 >= size else { return .unavailable }
                // Lower-is-better throughout: every column here is a time.
                return SolveSessionViewModel.windowValue(samples[(i + 1 - size)..<(i + 1)],
                                                         kind: kind, higherIsBetter: false)
            }
            return Row(entry: entries[i], attempt: i + 1, windows: windows)
        }
    }
}
