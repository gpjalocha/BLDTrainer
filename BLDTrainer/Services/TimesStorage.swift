import CoreData
import Foundation

struct PersistenceController {
    static let shared = PersistenceController()

    let container: NSPersistentContainer

    init(inMemory: Bool = false) {
        container = NSPersistentContainer(name: "BLDTrainer")
        if inMemory {
            container.persistentStoreDescriptions.first?.url = URL(fileURLWithPath: "/dev/null")
        }
        container.loadPersistentStores { _, error in
            if let error = error as NSError? {
                fatalError("CoreData error: \(error), \(error.userInfo)")
            }
        }
        container.viewContext.automaticallyMergesChangesFromParent = true
    }

    func save() {
        let ctx = container.viewContext
        if ctx.hasChanges {
            try? ctx.save()
        }
    }
}

// MARK: - Training Result Entity (manual, no .xcdatamodeld needed for v1)
// We use a lightweight JSON file approach instead of Core Data to avoid
// needing the .xcdatamodeld file in the zip output.

class TimesStorage: ObservableObject {
    static let shared = TimesStorage()

    private let fileURL: URL = {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return docs.appendingPathComponent("bld_times.json")
    }()

    // Structure: [category: [buffer: [pair: TimingEntry]]]
    @Published var data: [String: [String: [String: TimingEntry]]] = [:]

    struct TimingEntry: Codable {
        var reaction: [Double] = []
        var execTime: [Double] = []
        var totalTime: [Double] = []
        var tps: [Double] = []
        /// Pacing evenness per attempt (0...1, see `SolveDerivedStats.fluency`), nil for an
        /// attempt with fewer than 2 moves. Added later than the other arrays, so on legacy
        /// data it is SHORTER — end-aligned like `timestamps`; use `fluency(forAttempt:)`.
        var fluency: [Double?] = []
        /// When each attempt was recorded. Added later than the other arrays, so on legacy
        /// data it is SHORTER — it covers only the most recent attempts. Use
        /// `timestamp(forAttempt:)` for the index mapping; never index it directly.
        var timestamps: [Date] = []

        init() {}

        // Custom decoding: entries persisted before `timestamps` existed lack the key, and
        // synthesized Codable would fail the whole decode on it.
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            reaction   = try c.decodeIfPresent([Double].self,  forKey: .reaction)   ?? []
            execTime   = try c.decodeIfPresent([Double].self,  forKey: .execTime)   ?? []
            totalTime  = try c.decodeIfPresent([Double].self,  forKey: .totalTime)  ?? []
            tps        = try c.decodeIfPresent([Double].self,  forKey: .tps)        ?? []
            fluency    = try c.decodeIfPresent([Double?].self, forKey: .fluency)    ?? []
            timestamps = try c.decodeIfPresent([Date].self,    forKey: .timestamps) ?? []
        }

        var avgTotal5: Double {
            let last = Array(totalTime.suffix(5))
            guard !last.isEmpty else { return 0 }
            return last.reduce(0, +) / Double(last.count)
        }
        var avgReaction5: Double {
            let last = Array(reaction.suffix(5))
            guard !last.isEmpty else { return 0 }
            return last.reduce(0, +) / Double(last.count)
        }
        /// Mean execution time (first move → finish) over the last 5 attempts; 0 = no data.
        var avgExec5: Double {
            let last = Array(execTime.suffix(5))
            guard !last.isEmpty else { return 0 }
            return last.reduce(0, +) / Double(last.count)
        }
        /// Mean turns-per-second over the last 5 attempts; 0 = no data.
        var avgTPS5: Double {
            let last = Array(tps.suffix(5))
            guard !last.isEmpty else { return 0 }
            return last.reduce(0, +) / Double(last.count)
        }
        /// Mean fluency over the last 5 attempts that have one; 0 = no data (legacy attempts
        /// and single-move algs carry none).
        var avgFluency5: Double {
            let last = fluency.compactMap { $0 }.suffix(5)
            guard !last.isEmpty else { return 0 }
            return last.reduce(0, +) / Double(last.count)
        }
        /// Mean of ALL attempts with the 5% best and 5% worst dropped (floor(n·0.05) from
        /// each end, so under 20 attempts it's a plain mean).
        var avgTrimmed: Double {
            guard !totalTime.isEmpty else { return 0 }
            let sorted = totalTime.sorted()
            let trim = sorted.count / 20
            let kept = sorted[trim..<(sorted.count - trim)]
            return kept.reduce(0, +) / Double(kept.count)
        }
        var lastTotal: Double? { totalTime.last }
        var lastReaction: Double? { reaction.last }
        var count: Int { totalTime.count }

        /// Timestamp of attempt `index` (0-based into `totalTime`), nil for attempts recorded
        /// before timestamps existed (the timestamps array aligns to the END of the history).
        func timestamp(forAttempt index: Int) -> Date? {
            let offset = index - (totalTime.count - timestamps.count)
            guard offset >= 0, offset < timestamps.count else { return nil }
            return timestamps[offset]
        }

        /// Fluency of attempt `index`, nil when it wasn't recorded (legacy attempt — the array
        /// is end-aligned like `timestamps`) or couldn't be computed (fewer than 2 moves).
        func fluency(forAttempt index: Int) -> Double? {
            let offset = index - (totalTime.count - fluency.count)
            guard offset >= 0, offset < fluency.count else { return nil }
            return fluency[offset]
        }

        /// Value of a parallel per-attempt array (`reaction`/`execTime`/`tps`) for attempt
        /// `index`, nil when that array doesn't reach back this far.
        private func value(_ array: [Double], forAttempt index: Int) -> Double? {
            let offset = index - (totalTime.count - array.count)
            guard offset >= 0, offset < array.count else { return nil }
            return array[offset]
        }
        func reaction(forAttempt index: Int) -> Double? { value(reaction, forAttempt: index) }
        func exec(forAttempt index: Int)     -> Double? { value(execTime, forAttempt: index) }
        func tps(forAttempt index: Int)      -> Double? { value(tps,      forAttempt: index) }

        /// Appends one complete attempt, preserving the end-aligned invariant: a shorter
        /// (legacy) array grows by one too, so it still covers exactly the most recent
        /// attempts. Only used by backup import — `record` writes the arrays directly.
        /// The timestamp is required: an untimestamped append would make `timestamps` claim
        /// the new attempt while holding the previous attempt's value.
        mutating func appendAttempt(reaction r: Double, exec e: Double, total: Double,
                                    tps t: Double, fluency f: Double?, timestamp: Date) {
            totalTime.append(total)
            reaction.append(r)
            execTime.append(e)
            tps.append(t)
            fluency.append(f)
            timestamps.append(timestamp)
        }

        /// Re-sorts every parallel array chronologically — needed after an import appends
        /// attempts that are older than ones already recorded, since "last 5" and the attempt
        /// list both read history as chronological.
        ///
        /// No-op unless every array is full length: on legacy data the end-aligned arrays
        /// carry no value for the oldest attempts, and rebuilding them would have to invent
        /// one. Those entries keep append order (imported attempts land at the end).
        mutating func sortAttemptsByTimestamp() {
            let n = totalTime.count
            guard reaction.count == n, execTime.count == n, tps.count == n,
                  fluency.count == n, timestamps.count == n else { return }
            let order = (0..<n).sorted { a, b in
                timestamps[a] == timestamps[b] ? a < b : timestamps[a] < timestamps[b]
            }
            guard order != Array(0..<n) else { return }
            totalTime  = order.map { totalTime[$0] }
            reaction   = order.map { reaction[$0] }
            execTime   = order.map { execTime[$0] }
            tps        = order.map { tps[$0] }
            fluency    = order.map { fluency[$0] }
            timestamps = order.map { timestamps[$0] }
        }

        /// Drops one attempt from every parallel array. `timestamps`/`fluency` are end-aligned
        /// (shorter on legacy data), so they're indexed through their own offset mapping.
        mutating func removeAttempt(at index: Int) {
            guard totalTime.indices.contains(index) else { return }
            let tsIndex  = index - (totalTime.count - timestamps.count)
            let fluIndex = index - (totalTime.count - fluency.count)
            if timestamps.indices.contains(tsIndex)  { timestamps.remove(at: tsIndex) }
            if fluency.indices.contains(fluIndex)    { fluency.remove(at: fluIndex) }
            if reaction.indices.contains(index)      { reaction.remove(at: index) }
            if execTime.indices.contains(index)      { execTime.remove(at: index) }
            if tps.indices.contains(index)           { tps.remove(at: index) }
            totalTime.remove(at: index)
        }
    }

    init() { load() }

    func load() {
        guard let d = try? Data(contentsOf: fileURL),
              let decoded = try? JSONDecoder().decode([String:[String:[String:TimingEntry]]].self, from: d)
        else { return }
        data = decoded
    }

    func save() {
        guard let encoded = try? JSONEncoder().encode(data) else { return }
        try? encoded.write(to: fileURL)
    }

    func record(category: String, buffer: String, pair: String,
                reaction: Double, execTime: Double, totalTime: Double, tps: Double,
                fluency: Double?) {
        if data[category] == nil { data[category] = [:] }
        if data[category]![buffer] == nil { data[category]![buffer] = [:] }
        if data[category]![buffer]![pair] == nil { data[category]![buffer]![pair] = TimingEntry() }
        data[category]![buffer]![pair]!.reaction.append(reaction)
        data[category]![buffer]![pair]!.execTime.append(execTime)
        data[category]![buffer]![pair]!.totalTime.append(totalTime)
        data[category]![buffer]![pair]!.tps.append(tps)
        data[category]![buffer]![pair]!.fluency.append(fluency)
        data[category]![buffer]![pair]!.timestamps.append(Date())
        save()
        objectWillChange.send()
    }

    /// Delete one recorded attempt (`index` is 0-based into the entry's history). Removes the
    /// whole pair key when its last attempt goes, so it disappears from `allPairs`.
    func deleteAttempt(category: String, buffer: String, pair: String, at index: Int) {
        guard var entry = data[category]?[buffer]?[pair],
              entry.totalTime.indices.contains(index) else { return }
        entry.removeAttempt(at: index)
        data[category]?[buffer]?[pair] = entry.totalTime.isEmpty ? nil : entry
        save()
        objectWillChange.send()
    }

    // MARK: - Outlier cleanup

    /// Every attempt slower than `threshold` seconds, as (category, buffer, pair, index)
    /// tuples — the shared basis of the cleanup sheet's live count and its delete pass.
    /// A nil `category`/`buffer` means "all of them".
    private func outlierLocations(above threshold: Double,
                                  category: String?, buffer: String?) -> [(String, String, String, Int)] {
        var out: [(String, String, String, Int)] = []
        for (cat, buffers) in data where category == nil || category == cat {
            for (buf, pairs) in buffers where buffer == nil || buffer == buf {
                for (pair, entry) in pairs {
                    for (i, t) in entry.totalTime.enumerated() where t > threshold {
                        out.append((cat, buf, pair, i))
                    }
                }
            }
        }
        return out
    }

    /// How many recorded attempts exceed `threshold` seconds in the given scope.
    func outlierCount(above threshold: Double, category: String? = nil, buffer: String? = nil) -> Int {
        outlierLocations(above: threshold, category: category, buffer: buffer).count
    }

    /// Deletes every attempt slower than `threshold` seconds in the given scope (nil = all),
    /// returning how many were removed. Pair keys whose last attempt goes are removed too, so
    /// the case disappears from `allPairs` exactly as it would after single deletions.
    @discardableResult
    func removeOutliers(above threshold: Double, category: String? = nil, buffer: String? = nil) -> Int {
        let locations = outlierLocations(above: threshold, category: category, buffer: buffer)
        guard !locations.isEmpty else { return 0 }
        // Group per pair and delete high indices first, so earlier removals can't shift the
        // indices still to be removed.
        var byPair: [String: [Int]] = [:]
        for (cat, buf, pair, i) in locations {
            byPair["\(cat)\u{0}\(buf)\u{0}\(pair)", default: []].append(i)
        }
        for (key, indices) in byPair {
            let parts = key.components(separatedBy: "\u{0}")
            guard parts.count == 3, var entry = data[parts[0]]?[parts[1]]?[parts[2]] else { continue }
            for i in indices.sorted(by: >) { entry.removeAttempt(at: i) }
            data[parts[0]]?[parts[1]]?[parts[2]] = entry.totalTime.isEmpty ? nil : entry
        }
        save()
        objectWillChange.send()
        return locations.count
    }

    func entry(category: String, buffer: String, pair: String) -> TimingEntry {
        data[category]?[buffer]?[pair] ?? TimingEntry()
    }

    func allPairs(category: String, buffer: String) -> [String] {
        Array((data[category]?[buffer] ?? [:]).keys).sorted()
    }

    /// Buffer keys that have any recorded data for a category. Used where the buffer axis
    /// isn't a fixed table — parity keys are "buffer swap" combinations, so the Stats picker
    /// lists only the combinations actually trained.
    func buffers(category: String) -> [String] {
        Array((data[category] ?? [:]).keys).sorted()
    }

    /// Color code: white=fast, yellow=medium, red=slow (matches HTML version)
    func color(for avgTime: Double) -> String {
        if avgTime == 0 { return "gray" }
        if avgTime < 2  { return "white" }
        if avgTime < 3  { return "yellow" }
        return "red"
    }
}
