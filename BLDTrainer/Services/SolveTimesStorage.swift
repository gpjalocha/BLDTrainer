import Foundation

/// Codec for the compact raw-move representation in `SolveEntry`. The hardware only ever emits
/// the 12 quarter turns, so each move is one character — "URFDLB" clockwise, "urfdlb" counter-
/// clockwise — and timestamps are stored as integer-millisecond deltas (small numbers = few JSON
/// digits). Measured ~3.5× smaller per solve than the original [String] + full-precision [Double].
enum SolveMoveCodec {
    private static let moveToChar: [String: Character] = [
        "U": "U", "U'": "u", "R": "R", "R'": "r", "F": "F", "F'": "f",
        "D": "D", "D'": "d", "L": "L", "L'": "l", "B": "B", "B'": "b",
    ]
    private static let charToMove: [Character: String] =
        Dictionary(uniqueKeysWithValues: moveToChar.map { ($1, $0) })

    /// Returns nil if any move isn't one of the 12 quarter turns (caller keeps the verbose form).
    static func encodeMoves(_ moves: [String]) -> String? {
        var out = ""
        out.reserveCapacity(moves.count)
        for m in moves {
            guard let c = moveToChar[m] else { return nil }
            out.append(c)
        }
        return out
    }

    static func decodeMoves(_ s: String) -> [String] {
        s.compactMap { charToMove[$0] }
    }

    /// deltas[0] = ms from timer start to the first move; deltas[i] = ms since the previous move.
    /// Rounding happens on the absolute values, so errors don't accumulate across deltas.
    static func encodeDeltasMs(_ times: [Double]) -> [Int] {
        var deltas: [Int] = []
        deltas.reserveCapacity(times.count)
        var prev = 0
        for t in times {
            let ms = Int((t * 1000).rounded())
            deltas.append(ms - prev)
            prev = ms
        }
        return deltas
    }

    static func decodeDeltasMs(_ deltas: [Int]) -> [Double] {
        var out: [Double] = []
        out.reserveCapacity(deltas.count)
        var acc = 0
        for d in deltas {
            acc += d
            out.append(Double(acc) / 1000.0)
        }
        return out
    }
}

struct SolveEntry: Codable, Identifiable {
    var id = UUID()
    let scramble: String
    let memoTime: Double
    let solveTime: Double
    let totalTime: Double
    /// Mutable so a mis-recorded solve can be turned into a DNF after the fact (the Solve tab's
    /// last-solve DNF button) — nothing else ever rewrites it.
    var dnf: Bool
    var plusTwo: Bool = false
    let date: Date
    /// Legacy verbose raw-move fields — the first raw-data version stored full move strings and
    /// full-precision timestamps. Still decoded so old files load; `SolveTimesStorage.load()`
    /// migrates them to the compact fields below once and nils them out. New code reads via
    /// `decodedMoves`/`decodedMoveTimes` and should never write these.
    var moves: [String]? = nil
    var moveTimes: [Double]? = nil
    /// Compact raw-move stream (see `SolveMoveCodec`): one character per executed move, and
    /// integer-millisecond deltas ([0] = timer start → first move, so it lands at ~memoTime).
    /// Optional so entries recorded before raw data existed still decode; the graphs skip such
    /// entries for move-derived metrics.
    var movesCompact: String? = nil
    var moveDeltasMs: [Int]? = nil
    /// "Which alg did I actually do on this row" — reconstruction-row index (as a string, so
    /// it survives JSON dictionary keying) -> the full published alg text the user picked.
    /// Only rows the user explicitly picked are stored, so the field is absent (0 bytes) on
    /// every solve where the display resolved by itself; ~45 B per pick otherwise. Nil-able
    /// for entries written before picks existed.
    var algPicks: [String: String]? = nil

    /// Row index -> picked alg, in the form the analysis view consumes.
    var decodedAlgPicks: [Int: String] {
        guard let algPicks else { return [:] }
        return Dictionary(uniqueKeysWithValues: algPicks.compactMap { key, value in
            Int(key).map { ($0, value) }
        })
    }

    /// The raw move stream regardless of which representation this entry carries.
    var decodedMoves: [String]? {
        if let s = movesCompact { return SolveMoveCodec.decodeMoves(s) }
        return moves
    }

    /// Per-move seconds-from-timer-start, regardless of representation.
    var decodedMoveTimes: [Double]? {
        if let d = moveDeltasMs { return SolveMoveCodec.decodeDeltasMs(d) }
        return moveTimes
    }
}

class SolveTimesStorage: ObservableObject {
    static let shared = SolveTimesStorage()

    private let fileURL: URL = {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return docs.appendingPathComponent("solve_times.json")
    }()

    @Published var data: [String: [SolveEntry]] = [:]  // keyed by SolveType.rawValue

    init() { load() }

    func load() {
        guard let d = try? Data(contentsOf: fileURL),
              let decoded = try? JSONDecoder().decode([String: [SolveEntry]].self, from: d)
        else { return }
        data = decoded
        migrateLegacyRawData()
    }

    /// One-time conversion of entries recorded with the verbose raw-move format (full move
    /// strings + full-precision timestamps) to the compact codec form. Rewrites the file once
    /// if anything changed.
    private func migrateLegacyRawData() {
        var migrated = false
        for (key, entries) in data {
            data[key] = entries.map { entry in
                var e = entry
                if e.movesCompact == nil, let m = e.moves, let t = e.moveTimes,
                   m.count == t.count, let encoded = SolveMoveCodec.encodeMoves(m) {
                    e.movesCompact = encoded
                    e.moveDeltasMs = SolveMoveCodec.encodeDeltasMs(t)
                    e.moves = nil
                    e.moveTimes = nil
                    migrated = true
                }
                return e
            }
        }
        if migrated { save() }
    }

    func save() {
        guard let encoded = try? JSONEncoder().encode(data) else { return }
        try? encoded.write(to: fileURL)
    }

    func record(type: SolveType, entry: SolveEntry) {
        data[type.rawValue, default: []].append(entry)
        save()
        objectWillChange.send()
    }

    func entries(for type: SolveType) -> [SolveEntry] {
        data[type.rawValue] ?? []
    }

    /// Retroactively flips a recorded solve's DNF flag, in either direction. Any +2 is dropped
    /// with it (a DNF has no penalty to carry, and a solve rescued out of DNF was never judged
    /// off-by-one-face) but the recorded times and raw move stream stay untouched, so the
    /// reconstruction and the DNF localizer still work on it.
    func setDNF(type: SolveType, id: UUID, dnf: Bool) {
        guard let idx = data[type.rawValue]?.firstIndex(where: { $0.id == id }) else { return }
        data[type.rawValue]?[idx].dnf = dnf
        data[type.rawValue]?[idx].plusTwo = false
        save()
        objectWillChange.send()
    }

    /// Records (or, with a nil alg, clears) which alg the user says they executed on one
    /// reconstruction row of a stored solve. The pick is display-only — it never changes the
    /// recorded times or move stream — but it makes that solve's reconstruction reopen showing
    /// the alg the user actually did, when the executed moves alone can't tell the forms apart.
    func setAlgPick(type: SolveType, id: UUID, row: Int, alg: String?) {
        guard let idx = data[type.rawValue]?.firstIndex(where: { $0.id == id }) else { return }
        var picks = data[type.rawValue]?[idx].algPicks ?? [:]
        picks["\(row)"] = alg
        data[type.rawValue]?[idx].algPicks = picks.isEmpty ? nil : picks
        save()
        objectWillChange.send()
    }

    func delete(type: SolveType, id: UUID) {
        data[type.rawValue]?.removeAll { $0.id == id }
        save()
        objectWillChange.send()
    }

    func deleteAll(type: SolveType) {
        data[type.rawValue] = []
        save()
        objectWillChange.send()
    }

    /// Solves whose total time exceeds `threshold` seconds — `type` nil means every type.
    /// DNFs are never counted: a DNF's total time is whatever the user happened to stop at,
    /// so it isn't a slow *solve*, and deleting one would silently rewrite the accuracy stats.
    func countSlower(than threshold: Double, type: SolveType?) -> Int {
        data.filter { type == nil || $0.key == type!.rawValue }
            .values
            .reduce(0) { $0 + $1.filter { !$0.dnf && $0.totalTime > threshold }.count }
    }

    /// Deletes those solves, returning how many went.
    @discardableResult
    func removeSlower(than threshold: Double, type: SolveType?) -> Int {
        var removed = 0
        for (key, entries) in data where type == nil || key == type!.rawValue {
            let kept = entries.filter { $0.dnf || $0.totalTime <= threshold }
            removed += entries.count - kept.count
            data[key] = kept
        }
        guard removed > 0 else { return 0 }
        save()
        objectWillChange.send()
        return removed
    }
}
