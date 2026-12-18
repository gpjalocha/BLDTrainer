import Foundation

/// The three things a backup file can carry — the export/import picker's toggles.
enum BackupSection: String, CaseIterable, Identifiable, Codable {
    case solves
    case training
    case algsAndSettings

    var id: String { rawValue }

    var title: String {
        switch self {
        case .solves:          return "Solves"
        case .training:        return "Training times"
        case .algsAndSettings: return "Algs & settings"
        }
    }

    var detail: String {
        switch self {
        case .solves:
            return "Full solves of every type (normal, corners only, edges only) with their raw move streams, so reconstructions come across too."
        case .training:
            return "Every recorded alg attempt: corners, edges, LTCT, T2C, parity, 3-twists, 2-twists, e-flips."
        case .algsAndSettings:
            return "Your main algs and custom algs, plus lettering scheme, memo words, buffers, solving orientation and solving order."
        }
    }
}

/// Everything the app knows how to move between devices, in one JSON file. Sections the user
/// didn't pick are simply nil, so a file always describes exactly what it carries.
///
/// Training times are keyed by CANONICAL letters (see `DisplayLetters`), so importing another
/// device's times is safe even when the two devices use different lettering schemes — the
/// scheme is a display layer and never touches stored keys.
struct BackupFile: Codable {
    /// Bump when the payload shape changes incompatibly; `decode` refuses newer formats.
    static let currentFormat = 1

    var format: Int = BackupFile.currentFormat
    var appVersion: String?
    var exportedAt: Date = Date()

    /// SolveType.rawValue -> entries.
    var solves: [String: [SolveEntry]]?
    /// category -> buffer -> pair -> attempts (the `TimesStorage` shape).
    var training: [String: [String: [String: TimesStorage.TimingEntry]]]?
    var algs: BackupAlgPayload?

    var sections: Set<BackupSection> {
        var out: Set<BackupSection> = []
        if solves != nil   { out.insert(.solves) }
        if training != nil { out.insert(.training) }
        if algs != nil     { out.insert(.algsAndSettings) }
        return out
    }

    var solveCount: Int { (solves ?? [:]).values.reduce(0) { $0 + $1.count } }

    /// Total recorded training attempts (not cases).
    var trainingAttemptCount: Int {
        (training ?? [:]).values.reduce(0) { acc, buffers in
            acc + buffers.values.reduce(0) { $0 + $1.values.reduce(0) { $0 + $1.count } }
        }
    }

    var trainingCaseCount: Int {
        (training ?? [:]).values.reduce(0) { $0 + $1.values.reduce(0) { $0 + $1.count } }
    }
}

/// Algs plus the settings that describe how the user solves. Settings are single-valued, so a
/// merge import applies them wholesale (except `memoWords`, which merges key-by-key).
struct BackupAlgPayload: Codable {
    var mainAlgs: [String: String] = [:]
    /// Case key -> the user's alternative algs (see `UserAlgStore`). Optional so a file
    /// written before alternatives existed still decodes (synthesized Codable has no
    /// default-value fallback for a missing key).
    var altAlgs: [String: [String]]?
    /// Case key -> the candidate algs a recorded execution could have been, still unanswered
    /// (`UserAlgStore.requestChoice`). Optional for the same reason as `altAlgs`.
    var pendingAlgs: [String: [String]]?
    var customAlgs: [CustomAlgEntry] = []
    var solveOrder: String?
    var topColor: String?
    var frontColor: String?
    var edgeBuffers: [String]?
    var cornerBuffers: [String]?
    var cornerLetters: [String: String]?
    var edgeLetters: [String: String]?
    var memoWords: [String: String]?
}

enum BackupImportMode: String, CaseIterable, Identifiable {
    /// Keep everything already on this device and add what it doesn't have.
    case merge
    /// Throw away this device's copy of the imported sections and take the file's.
    case replace

    var id: String { rawValue }
    var label: String { self == .merge ? "Merge" : "Replace" }
}

/// What an import actually did, for the confirmation alert.
struct BackupImportReport {
    var solvesAdded = 0
    var solvesSkipped = 0
    var trainingAttemptsAdded = 0
    var trainingCasesAdded = 0
    /// Attempts recorded before per-attempt timestamps existed, in a case this device already
    /// has. They can't be matched against local attempts, so a merge leaves them out (Replace
    /// takes them). Never a loss on the source device.
    var trainingAttemptsUnmatched = 0
    /// Cases whose main alg or alternatives gained something from the file.
    var algCasesUpdated = 0
    var customAlgsAdded = 0
    var settingsApplied = false
    var replaced = false

    var lines: [String] {
        var out: [String] = []
        if replaced {
            if solvesAdded > 0 || solvesSkipped > 0 { out.append("Solves replaced: \(solvesAdded)") }
            if trainingAttemptsAdded > 0 { out.append("Training attempts replaced: \(trainingAttemptsAdded)") }
        } else {
            if solvesAdded > 0 { out.append("Solves added: \(solvesAdded)") }
            if solvesSkipped > 0 { out.append("Solves already here: \(solvesSkipped)") }
            if trainingAttemptsAdded > 0 {
                out.append("Training attempts added: \(trainingAttemptsAdded)"
                           + (trainingCasesAdded > 0 ? " (\(trainingCasesAdded) new cases)" : ""))
            }
            if trainingAttemptsUnmatched > 0 {
                out.append("Skipped \(trainingAttemptsUnmatched) old attempts with no timestamp — use Replace to take them.")
            }
        }
        if algCasesUpdated > 0 { out.append("Alg cases updated: \(algCasesUpdated)") }
        if customAlgsAdded > 0 { out.append("Custom algs added: \(customAlgsAdded)") }
        if settingsApplied     { out.append("Settings applied.") }
        if out.isEmpty         { out.append("Nothing new to import.") }
        return out
    }
}

enum BackupTransferError: LocalizedError {
    case unreadable
    case futureFormat(Int)

    var errorDescription: String? {
        switch self {
        case .unreadable:
            return "This file isn't a BLDTrainer backup (or it's damaged)."
        case .futureFormat(let v):
            return "This backup was made by a newer version of BLDTrainer (format \(v)). Update the app first."
        }
    }
}

/// Builds and applies backup files. Everything here runs on the main thread — the stores are
/// `@Published` and their saves are whole-file rewrites of at most a few hundred KB.
enum BackupTransfer {

    // MARK: - Export

    static func makeBackup(sections: Set<BackupSection>) -> BackupFile {
        var file = BackupFile()
        file.appVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String

        if sections.contains(.solves) {
            file.solves = SolveTimesStorage.shared.data
        }
        if sections.contains(.training) {
            file.training = TimesStorage.shared.data
        }
        if sections.contains(.algsAndSettings) {
            let settings = AppSettings.shared
            file.algs = BackupAlgPayload(
                mainAlgs: UserAlgStore.shared.allMainAlgs(),
                altAlgs: UserAlgStore.shared.allAlternatives(),
                pendingAlgs: UserAlgStore.shared.allPendingChoices(),
                customAlgs: UserCustomAlgStore.shared.all(),
                solveOrder: settings.solveOrder.rawValue,
                topColor: settings.topColor.rawValue,
                frontColor: settings.frontColor.rawValue,
                edgeBuffers: settings.edgeBuffers,
                cornerBuffers: settings.cornerBuffers,
                cornerLetters: settings.cornerLetters,
                edgeLetters: settings.edgeLetters,
                memoWords: settings.memoWords
            )
        }
        return file
    }

    /// Writes the backup to a uniquely-named temp file and returns its URL (for the share
    /// sheet). The name carries the date so several exports don't collide in Files.
    static func writeTemporaryFile(_ backup: BackupFile) throws -> URL {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(backup)

        let stamp = DateFormatter()
        stamp.dateFormat = "yyyy-MM-dd-HHmm"
        let name = "BLDTrainer-\(stamp.string(from: backup.exportedAt)).json"

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("export-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent(name)
        try data.write(to: url)
        return url
    }

    // MARK: - Import

    static func decode(_ data: Data) throws -> BackupFile {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let file = try? decoder.decode(BackupFile.self, from: data) else {
            throw BackupTransferError.unreadable
        }
        guard file.format <= BackupFile.currentFormat else {
            throw BackupTransferError.futureFormat(file.format)
        }
        return file
    }

    @discardableResult
    static func apply(_ file: BackupFile,
                      sections: Set<BackupSection>,
                      mode: BackupImportMode) -> BackupImportReport {
        var report = BackupImportReport()
        report.replaced = (mode == .replace)

        if sections.contains(.solves), let solves = file.solves {
            applySolves(solves, mode: mode, report: &report)
        }
        if sections.contains(.training), let training = file.training {
            applyTraining(training, mode: mode, report: &report)
        }
        if sections.contains(.algsAndSettings), let algs = file.algs {
            applyAlgsAndSettings(algs, mode: mode, report: &report)
        }
        return report
    }

    // MARK: - Solves

    private static func applySolves(_ incoming: [String: [SolveEntry]],
                                    mode: BackupImportMode,
                                    report: inout BackupImportReport) {
        let storage = SolveTimesStorage.shared

        if mode == .replace {
            storage.data = incoming
            report.solvesAdded = incoming.values.reduce(0) { $0 + $1.count }
        } else {
            storage.data = mergedSolves(existing: storage.data, incoming: incoming, report: &report)
            guard report.solvesAdded > 0 else { return }
        }
        storage.save()
        storage.objectWillChange.send()
    }

    /// Solves carry a stable UUID, so merging is an exact union by id — re-importing the same
    /// file twice can never duplicate a solve. Touched types are re-sorted by date so attempt
    /// numbers and the rolling stat windows stay chronological.
    static func mergedSolves(existing: [String: [SolveEntry]],
                             incoming: [String: [SolveEntry]],
                             report: inout BackupImportReport) -> [String: [SolveEntry]] {
        var out = existing
        for (type, entries) in incoming {
            var merged = out[type] ?? []
            let known = Set(merged.map(\.id))
            var appended = false
            for entry in entries {
                if known.contains(entry.id) {
                    report.solvesSkipped += 1
                } else {
                    merged.append(entry)
                    report.solvesAdded += 1
                    appended = true
                }
            }
            if appended {
                merged.sort { $0.date < $1.date }
                out[type] = merged
            }
        }
        return out
    }

    // MARK: - Training times

    private static func applyTraining(_ incoming: [String: [String: [String: TimesStorage.TimingEntry]]],
                                      mode: BackupImportMode,
                                      report: inout BackupImportReport) {
        let storage = TimesStorage.shared

        if mode == .replace {
            storage.data = incoming
            report.trainingAttemptsAdded = incoming.values.reduce(0) { acc, buffers in
                acc + buffers.values.reduce(0) { $0 + $1.values.reduce(0) { $0 + $1.count } }
            }
            storage.save()
            storage.objectWillChange.send()
            return
        }

        let before = report.trainingAttemptsAdded + report.trainingCasesAdded
        storage.data = mergedTraining(existing: storage.data, incoming: incoming, report: &report)
        guard report.trainingAttemptsAdded + report.trainingCasesAdded > before else { return }
        storage.save()
        storage.objectWillChange.send()
    }

    /// Per-case union of attempt histories. A case this device has never trained is taken
    /// whole (pre-timestamp attempts included); in a case it already has, attempts are matched
    /// by timestamp, so re-importing adds nothing and attempts recorded on either device since
    /// the last exchange all survive. Untimestamped attempts in a shared case can't be matched
    /// and are counted as unmatched rather than risking a duplicate.
    static func mergedTraining(existing: [String: [String: [String: TimesStorage.TimingEntry]]],
                               incoming: [String: [String: [String: TimesStorage.TimingEntry]]],
                               report: inout BackupImportReport)
    -> [String: [String: [String: TimesStorage.TimingEntry]]] {
        var out = existing
        for (category, buffers) in incoming {
            for (buffer, pairs) in buffers {
                for (pair, incomingEntry) in pairs {
                    guard var entry = out[category]?[buffer]?[pair] else {
                        out[category, default: [:]][buffer, default: [:]][pair] = incomingEntry
                        report.trainingAttemptsAdded += incomingEntry.count
                        report.trainingCasesAdded += 1
                        continue
                    }

                    var known = Set(entry.timestamps.map(millisecondKey))
                    var added = 0
                    for i in 0..<incomingEntry.count {
                        guard let ts = incomingEntry.timestamp(forAttempt: i) else {
                            report.trainingAttemptsUnmatched += 1
                            continue
                        }
                        let key = millisecondKey(ts)
                        guard !known.contains(key) else { continue }
                        known.insert(key)
                        entry.appendAttempt(
                            reaction: incomingEntry.reaction(forAttempt: i) ?? 0,
                            exec: incomingEntry.exec(forAttempt: i) ?? 0,
                            total: incomingEntry.totalTime[i],
                            tps: incomingEntry.tps(forAttempt: i) ?? 0,
                            fluency: incomingEntry.fluency(forAttempt: i),
                            timestamp: ts)
                        added += 1
                    }
                    if added > 0 {
                        entry.sortAttemptsByTimestamp()
                        out[category]?[buffer]?[pair] = entry
                        report.trainingAttemptsAdded += added
                    }
                }
            }
        }
        return out
    }

    private static func millisecondKey(_ date: Date) -> Int {
        Int((date.timeIntervalSinceReferenceDate * 1000).rounded())
    }

    // MARK: - Algs & settings

    private static func applyAlgsAndSettings(_ payload: BackupAlgPayload,
                                             mode: BackupImportMode,
                                             report: inout BackupImportReport) {
        report.algCasesUpdated = UserAlgStore.shared.merge(mains: payload.mainAlgs,
                                                         alternatives: payload.altAlgs ?? [:],
                                                         pending: payload.pendingAlgs ?? [:],
                                                         overwriting: mode == .replace)
        report.customAlgsAdded = UserCustomAlgStore.shared.merge(payload.customAlgs)

        let settings = AppSettings.shared
        var applied = false

        if let raw = payload.solveOrder, let order = SolveOrder(rawValue: raw) {
            settings.solveOrder = order
            applied = true
        }
        // Top first: its didSet auto-fixes a front color the new top invalidates, and the
        // explicit front below then only lands when the pair is actually legal.
        if let raw = payload.topColor, let top = CubeColor(rawValue: raw) {
            settings.topColor = top
            applied = true
        }
        if let raw = payload.frontColor, let front = CubeColor(rawValue: raw),
           CubeOrientation.isValidPair(top: settings.topColor, front: front) {
            settings.frontColor = front
            applied = true
        }
        if let buffers = payload.edgeBuffers, !buffers.isEmpty {
            settings.edgeBuffers = buffers
            applied = true
        }
        if let buffers = payload.cornerBuffers, !buffers.isEmpty {
            settings.cornerBuffers = buffers
            applied = true
        }
        if let letters = payload.cornerLetters, !letters.isEmpty {
            settings.cornerLetters = letters
            applied = true
        }
        if let letters = payload.edgeLetters, !letters.isEmpty {
            settings.edgeLetters = letters
            applied = true
        }
        if let words = payload.memoWords, !words.isEmpty {
            if mode == .replace {
                settings.memoWords = words
            } else {
                // Key-by-key: the file fills in pairs this device has no word for, local
                // wording wins every conflict.
                var merged = settings.memoWords
                for (pair, word) in words where merged[pair] == nil { merged[pair] = word }
                settings.memoWords = merged
            }
            applied = true
        }
        report.settingsApplied = applied
    }
}
