import Foundation

/// One solve's worth of graphable metrics for the stats page. Times in seconds.
struct SolveStatPoint: Identifiable {
    /// 1-based attempt number within the solve type's full history — the graphs' x value.
    let attempt: Int
    let memo: Double
    let exec: Double
    let total: Double
    let dnf: Bool
    // Derived from the raw move stream — nil for entries recorded before moves/moveTimes
    // were stored (those solves simply leave a gap in the move-derived graphs).
    let tps: Double?
    let avgPause: Double?
    let avgAlgExec: Double?

    var id: Int { attempt }
}

/// Per-solve metrics derived from the raw move stream — the idle stats table's second page.
/// The raw move stream stays the source of truth: these are recomputed from it (see
/// `SolveSessionViewModel.rebuildDerivedMetrics()`), with completed computations cached on
/// disk via `DerivedMetricsCache`. The cache is stamped with
/// `SolveDerivedStats.formulaVersion` and discarded wholesale on mismatch, so formula changes
/// still retroactively apply to the whole history — bump the version when changing one.
struct DerivedSolveMetrics: Codable {
    /// Moves per second over the exec span (first move → stop).
    let tps: Double?
    /// Exec time divided by the number of reconstructed algs.
    let execPerAlg: Double?
    /// Pacing-evenness score in 0...1 (1 = perfectly even) — see `SolveDerivedStats.fluency`.
    let fluency: Double?
}

enum SolveDerivedStats {
    /// Version of the derived-metric formulas (tps / exec-per-alg / fluency) INCLUDING the
    /// `SolveAnalyzer` reconstruction behind exec-per-alg's alg count. Bump on any meaningful
    /// change to either — `DerivedMetricsCache` drops its whole file on mismatch, forcing the
    /// full-history recompute that used to happen every launch.
    /// 3: the analyzer's cancel-seam search gained depth 3, so solves whose seam cancelled three
    /// moves now split into two algs where they used to register as one mistake block — a
    /// different alg count, hence a different exec-per-alg.
    static let formulaVersion = 3

    /// Whether `entry` carries a usable raw move stream — the same predicate the stats table
    /// uses to decide whether a metrics value can ever exist for the entry (entries recorded
    /// before raw capture existed are dropped from the move-derived series entirely).
    static func hasRawData(_ entry: SolveEntry) -> Bool {
        guard let moves = entry.decodedMoves, let times = entry.decodedMoveTimes else { return false }
        return !moves.isEmpty && moves.count == times.count
    }

    /// The analyzer-free metrics only — TPS and fluency are pure arithmetic over the move
    /// timestamps (microseconds per entry), unlike exec-per-alg which needs the full
    /// `SolveAnalyzer` reconstruction (up to its 1.5 s wall-clock cap on messy solves).
    /// `execPerAlg` is left nil for a later `compute` pass to fill in.
    static func computeCheap(for entry: SolveEntry) -> DerivedSolveMetrics? {
        guard hasRawData(entry),
              let moves = entry.decodedMoves, let times = entry.decodedMoveTimes else { return nil }
        let tps = entry.solveTime > 0 ? Double(moves.count) / entry.solveTime : nil
        return DerivedSolveMetrics(tps: tps, execPerAlg: nil, fluency: fluency(times: times))
    }

    /// Metrics for one entry; nil if it has no usable raw data. Runs `SolveAnalyzer` when
    /// `algCount` isn't supplied — call off the main thread in that case.
    static func compute(for entry: SolveEntry, algCount: Int? = nil) -> DerivedSolveMetrics? {
        guard hasRawData(entry),
              let moves = entry.decodedMoves, let times = entry.decodedMoveTimes else { return nil }
        var tps: Double?
        var execPerAlg: Double?
        if entry.solveTime > 0 {
            tps = Double(moves.count) / entry.solveTime
            let count = algCount ?? SolveAnalyzer.analyze(moves: moves, times: times).count
            if count > 0 { execPerAlg = entry.solveTime / Double(count) }
        }
        return DerivedSolveMetrics(tps: tps, execPerAlg: execPerAlg, fluency: fluency(times: times))
    }

    /// Experimental "fluency": how evenly the execution was paced. `times` are seconds from
    /// timer start (times[0] = first move ≈ memo). With m moves, each move n compares its
    /// completed-moves fraction n/m against its exec-elapsed fraction
    /// (t[n] − t[first]) / (t[last] − t[first]); deviations from that diagonal cost quadratically:
    ///     fluency = Σ_{n=1}^{m} (1 − 2·|n/m − execFraction(n)|)² / m
    /// The exec-span normalization (not total time) makes a perfectly even-paced solve score
    /// exactly 1 regardless of memo length. nil for fewer than 2 moves (no exec span).
    static func fluency(times: [Double]) -> Double? {
        let m = times.count
        guard m >= 2, let first = times.first, let last = times.last, last > first else { return nil }
        let execSpan = last - first
        var sum = 0.0
        for n in 1...m {
            let moveFraction = Double(n) / Double(m)
            let timeFraction = (times[n - 1] - first) / execSpan
            let term = 1 - 2 * abs(moveFraction - timeFraction)
            sum += term * term
        }
        return sum / Double(m)
    }
}

/// Disk cache of completed `DerivedSolveMetrics`, keyed by `SolveEntry.id` and stamped with
/// `SolveDerivedStats.formulaVersion` — a version mismatch discards the whole file, so formula
/// changes still recompute the entire history. Only COMPLETE computations may be stored (never
/// `computeCheap`'s execPerAlg-less partials — a cached partial would read as "computed" and
/// its exec-per-alg would stay blank forever). All access is funneled through one serial queue
/// because two detached tasks can write concurrently (launch rebuild + a solve finishing).
enum DerivedMetricsCache {
    private struct File: Codable {
        let version: Int
        let metrics: [String: DerivedSolveMetrics]  // key = SolveEntry.id.uuidString
    }

    private static let fileURL: URL = {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return docs.appendingPathComponent("solve_derived_metrics.json")
    }()

    private static let queue = DispatchQueue(label: "DerivedMetricsCache")

    /// Cached metrics, or empty when the file is absent/unreadable or was written by a
    /// different formula version (the next `merge` overwrites it with the current version).
    static func load() -> [String: DerivedSolveMetrics] {
        queue.sync {
            guard let data = try? Data(contentsOf: fileURL),
                  let file = try? JSONDecoder().decode(File.self, from: data),
                  file.version == SolveDerivedStats.formulaVersion
            else { return [:] }
            return file.metrics
        }
    }

    /// Read-merge-writes `new` into the on-disk cache. When `pruningTo` is given, rows for ids
    /// outside it (deleted solves) are dropped in the same write; pass nil when the caller
    /// doesn't have the full id set at hand (a single fresh solve) — stale rows are harmless
    /// and get pruned by the next launch's rebuild.
    static func merge(_ new: [String: DerivedSolveMetrics], pruningTo validIDs: Set<String>? = nil) {
        queue.sync {
            var all: [String: DerivedSolveMetrics] = [:]
            if let data = try? Data(contentsOf: fileURL),
               let file = try? JSONDecoder().decode(File.self, from: data),
               file.version == SolveDerivedStats.formulaVersion {
                all = file.metrics
            }
            all.merge(new) { _, new in new }
            if let validIDs { all = all.filter { validIDs.contains($0.key) } }
            let file = File(version: SolveDerivedStats.formulaVersion, metrics: all)
            if let data = try? JSONEncoder().encode(file) {
                try? data.write(to: fileURL)
            }
        }
    }
}

enum SolveGraphStats {
    /// Computes graph points for `entries` (chronological). `startAttempt` is the absolute
    /// attempt number of `entries.first`, so a "last N" slice keeps its true x positions.
    /// Runs `SolveAnalyzer` per entry — call off the main thread for large slices.
    static func points(for entries: [SolveEntry], startAttempt: Int) -> [SolveStatPoint] {
        entries.enumerated().map { offset, entry in
            var tps: Double?
            var avgPause: Double?
            var avgAlgExec: Double?

            if let moves = entry.decodedMoves, let times = entry.decodedMoveTimes,
               !moves.isEmpty, moves.count == times.count {
                // TPS from the first move: total moves over the exec span (first move → stop).
                if entry.solveTime > 0 {
                    tps = Double(moves.count) / entry.solveTime
                }
                let algs = SolveAnalyzer.analyze(moves: moves, times: times)
                if !algs.isEmpty {
                    let durations = algs.map { $0.endTime - $0.startTime }
                    avgAlgExec = durations.reduce(0, +) / Double(durations.count)
                }
                if algs.count >= 2 {
                    let pauses = (1..<algs.count).map { max(0, algs[$0].startTime - algs[$0 - 1].endTime) }
                    avgPause = pauses.reduce(0, +) / Double(pauses.count)
                }
            }

            return SolveStatPoint(
                attempt: startAttempt + offset,
                memo: entry.memoTime,
                exec: entry.solveTime,
                total: entry.totalTime,
                dnf: entry.dnf,
                tps: tps,
                avgPause: avgPause,
                avgAlgExec: avgAlgExec
            )
        }
    }
}
