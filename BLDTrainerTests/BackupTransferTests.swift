import XCTest
@testable import BLDTrainer

/// Merge correctness for backup import. Both merge functions are pure (dictionary in,
/// dictionary out) so nothing here touches the shared stores or the Documents directory.
final class BackupTransferTests: XCTestCase {

    // MARK: - Helpers

    private func entry(times: [Double], from start: Date, spacingSeconds: Double = 60) -> TimesStorage.TimingEntry {
        var e = TimesStorage.TimingEntry()
        for (i, t) in times.enumerated() {
            e.appendAttempt(reaction: 0.5, exec: t - 0.5, total: t, tps: 6, fluency: 0.8,
                            timestamp: start.addingTimeInterval(Double(i) * spacingSeconds))
        }
        return e
    }

    /// An entry as it looks on data recorded before timestamps/fluency existed: the parallel
    /// arrays are shorter and align to the END of the history.
    private func legacyEntry(legacyCount: Int, modern: [Double], from start: Date) -> TimesStorage.TimingEntry {
        var e = TimesStorage.TimingEntry()
        e.totalTime = Array(repeating: 4.0, count: legacyCount)
        e.reaction  = Array(repeating: 1.0, count: legacyCount)
        e.execTime  = Array(repeating: 3.0, count: legacyCount)
        e.tps       = Array(repeating: 3.0, count: legacyCount)
        for (i, t) in modern.enumerated() {
            e.appendAttempt(reaction: 0.5, exec: t - 0.5, total: t, tps: 6, fluency: 0.8,
                            timestamp: start.addingTimeInterval(Double(i) * 60))
        }
        return e
    }

    private func wrap(_ e: TimesStorage.TimingEntry,
                      pair: String = "AB") -> [String: [String: [String: TimesStorage.TimingEntry]]] {
        ["corners BLD": ["UFR": [pair: e]]]
    }

    private func solve(_ date: Date, total: Double) -> SolveEntry {
        SolveEntry(scramble: "R U", memoTime: 10, solveTime: total - 10, totalTime: total,
                   dnf: false, date: date)
    }

    // MARK: - Training merge

    func testMergeAddsOnlyUnseenAttempts() {
        let t0 = Date(timeIntervalSinceReferenceDate: 800_000_000)
        let local = wrap(entry(times: [3.0, 2.8], from: t0))
        // Same two attempts plus a third recorded later on the other device.
        let remote = wrap(entry(times: [3.0, 2.8, 2.5], from: t0))

        var report = BackupImportReport()
        let merged = BackupTransfer.mergedTraining(existing: local, incoming: remote, report: &report)

        let result = merged["corners BLD"]!["UFR"]!["AB"]!
        XCTAssertEqual(result.count, 3)
        XCTAssertEqual(result.totalTime, [3.0, 2.8, 2.5])
        XCTAssertEqual(report.trainingAttemptsAdded, 1)
        XCTAssertEqual(report.trainingCasesAdded, 0)
        XCTAssertEqual(report.trainingAttemptsUnmatched, 0)
    }

    func testMergeIsIdempotent() {
        let t0 = Date(timeIntervalSinceReferenceDate: 800_000_000)
        let local = wrap(entry(times: [3.0, 2.8, 2.5], from: t0))

        var first = BackupImportReport()
        let once = BackupTransfer.mergedTraining(existing: local, incoming: local, report: &first)
        var second = BackupImportReport()
        let twice = BackupTransfer.mergedTraining(existing: once, incoming: local, report: &second)

        XCTAssertEqual(once["corners BLD"]!["UFR"]!["AB"]!.count, 3)
        XCTAssertEqual(twice["corners BLD"]!["UFR"]!["AB"]!.count, 3)
        XCTAssertEqual(first.trainingAttemptsAdded, 0)
        XCTAssertEqual(second.trainingAttemptsAdded, 0)
    }

    /// Attempts recorded on the other device *between* local ones must interleave, not tail —
    /// "last 5" and the attempt list both read the history as chronological.
    func testInterleavedAttemptsSortChronologically() {
        let t0 = Date(timeIntervalSinceReferenceDate: 800_000_000)
        var local = TimesStorage.TimingEntry()
        local.appendAttempt(reaction: 0.5, exec: 2.5, total: 3.0, tps: 6, fluency: 0.8, timestamp: t0)
        local.appendAttempt(reaction: 0.5, exec: 2.5, total: 5.0, tps: 6, fluency: 0.8,
                            timestamp: t0.addingTimeInterval(300))

        var remote = TimesStorage.TimingEntry()
        remote.appendAttempt(reaction: 0.5, exec: 2.5, total: 4.0, tps: 6, fluency: 0.8,
                             timestamp: t0.addingTimeInterval(150))

        var report = BackupImportReport()
        let merged = BackupTransfer.mergedTraining(existing: wrap(local), incoming: wrap(remote),
                                                   report: &report)
        let result = merged["corners BLD"]!["UFR"]!["AB"]!
        XCTAssertEqual(result.totalTime, [3.0, 4.0, 5.0])
        XCTAssertEqual(result.timestamps.map(\.timeIntervalSinceReferenceDate),
                       [t0, t0.addingTimeInterval(150), t0.addingTimeInterval(300)]
                        .map(\.timeIntervalSinceReferenceDate))
        // The whole attempt travels together, not just its total.
        XCTAssertEqual(result.lastTotal, 5.0)
    }

    func testUntrainedCaseIsTakenWhole() {
        let t0 = Date(timeIntervalSinceReferenceDate: 800_000_000)
        let remote = wrap(entry(times: [3.0, 2.8], from: t0), pair: "CD")

        var report = BackupImportReport()
        let merged = BackupTransfer.mergedTraining(existing: [:], incoming: remote, report: &report)

        XCTAssertEqual(merged["corners BLD"]!["UFR"]!["CD"]!.count, 2)
        XCTAssertEqual(report.trainingCasesAdded, 1)
        XCTAssertEqual(report.trainingAttemptsAdded, 2)
    }

    /// Pre-timestamp attempts can't be matched against local ones, so a merge reports them
    /// instead of risking duplicates — but only for a case that already exists locally.
    func testLegacyAttemptsAreReportedNotDuplicated() {
        let t0 = Date(timeIntervalSinceReferenceDate: 800_000_000)
        let local = wrap(legacyEntry(legacyCount: 3, modern: [3.0], from: t0))
        let remote = wrap(legacyEntry(legacyCount: 3, modern: [3.0, 2.9], from: t0))

        var report = BackupImportReport()
        let merged = BackupTransfer.mergedTraining(existing: local, incoming: remote, report: &report)

        let result = merged["corners BLD"]!["UFR"]!["AB"]!
        XCTAssertEqual(result.count, 5, "3 legacy + 1 shared modern + 1 new modern")
        XCTAssertEqual(report.trainingAttemptsAdded, 1)
        XCTAssertEqual(report.trainingAttemptsUnmatched, 3)
        // End-alignment survives: the legacy attempts still report no timestamp.
        XCTAssertNil(result.timestamp(forAttempt: 0))
        XCTAssertNotNil(result.timestamp(forAttempt: 4))
        XCTAssertEqual(result.totalTime.last, 2.9)
    }

    /// The end-aligned arrays must keep pointing at the same attempts after an append.
    func testAppendPreservesEndAlignment() {
        let t0 = Date(timeIntervalSinceReferenceDate: 800_000_000)
        var e = legacyEntry(legacyCount: 2, modern: [3.0], from: t0)
        e.appendAttempt(reaction: 0.4, exec: 2.0, total: 2.4, tps: 8, fluency: 0.9,
                        timestamp: t0.addingTimeInterval(600))

        XCTAssertEqual(e.count, 4)
        XCTAssertNil(e.timestamp(forAttempt: 1))
        XCTAssertEqual(e.timestamp(forAttempt: 3)?.timeIntervalSinceReferenceDate,
                       t0.addingTimeInterval(600).timeIntervalSinceReferenceDate)
        XCTAssertEqual(e.fluency(forAttempt: 3), 0.9)
        XCTAssertNil(e.fluency(forAttempt: 0))
        XCTAssertEqual(e.tps(forAttempt: 3), 8)
    }

    // MARK: - Solve merge

    func testSolvesMergeByIDAndSortByDate() {
        let t0 = Date(timeIntervalSinceReferenceDate: 800_000_000)
        let a = solve(t0, total: 60)
        let b = solve(t0.addingTimeInterval(600), total: 70)
        let c = solve(t0.addingTimeInterval(300), total: 65)

        var report = BackupImportReport()
        let merged = BackupTransfer.mergedSolves(existing: ["normal": [a, b]],
                                                 incoming: ["normal": [a, c]],
                                                 report: &report)

        XCTAssertEqual(merged["normal"]!.map(\.totalTime), [60, 65, 70])
        XCTAssertEqual(report.solvesAdded, 1)
        XCTAssertEqual(report.solvesSkipped, 1)
    }

    func testSolveMergeIsIdempotent() {
        let t0 = Date(timeIntervalSinceReferenceDate: 800_000_000)
        let entries = ["normal": [solve(t0, total: 60), solve(t0.addingTimeInterval(60), total: 62)]]

        var report = BackupImportReport()
        let merged = BackupTransfer.mergedSolves(existing: entries, incoming: entries, report: &report)

        XCTAssertEqual(merged["normal"]!.count, 2)
        XCTAssertEqual(report.solvesAdded, 0)
        XCTAssertEqual(report.solvesSkipped, 2)
    }

    func testNewSolveTypeIsCreated() {
        let t0 = Date(timeIntervalSinceReferenceDate: 800_000_000)
        var report = BackupImportReport()
        let merged = BackupTransfer.mergedSolves(existing: [:],
                                                 incoming: ["edgesOnly": [solve(t0, total: 30)]],
                                                 report: &report)
        XCTAssertEqual(merged["edgesOnly"]?.count, 1)
        XCTAssertEqual(report.solvesAdded, 1)
    }

    // MARK: - File round trip

    func testBackupFileRoundTrips() throws {
        let t0 = Date(timeIntervalSinceReferenceDate: 800_000_000)
        var file = BackupFile()
        file.solves = ["normal": [solve(t0, total: 60)]]
        file.training = wrap(entry(times: [3.0, 2.8], from: t0))
        file.algs = BackupAlgPayload(mainAlgs: ["state": "R U R'"],
                                     customAlgs: [],
                                     solveOrder: "ceec",
                                     topColor: "white",
                                     frontColor: "red",
                                     edgeBuffers: ["UF"],
                                     cornerBuffers: ["UFR"],
                                     cornerLetters: ["UFR": "X"],
                                     edgeLetters: ["UF": "X"],
                                     memoWords: ["AB": "abba"])

        let url = try BackupTransfer.writeTemporaryFile(file)
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let decoded = try BackupTransfer.decode(try Data(contentsOf: url))

        XCTAssertEqual(decoded.sections, Set(BackupSection.allCases))
        XCTAssertEqual(decoded.solveCount, 1)
        XCTAssertEqual(decoded.trainingAttemptCount, 2)
        XCTAssertEqual(decoded.trainingCaseCount, 1)
        XCTAssertEqual(decoded.algs?.mainAlgs["state"], "R U R'")
        XCTAssertEqual(decoded.algs?.memoWords?["AB"], "abba")
        // Attempt timestamps must survive the encoding exactly, or the merge can't match them.
        let ts = decoded.training?["corners BLD"]?["UFR"]?["AB"]?.timestamp(forAttempt: 0)
        XCTAssertEqual(ts?.timeIntervalSinceReferenceDate, t0.timeIntervalSinceReferenceDate)
    }

    func testRoundTrippedFileMergesWithoutDuplicating() throws {
        let t0 = Date(timeIntervalSinceReferenceDate: 800_000_000)
        var file = BackupFile()
        file.training = wrap(entry(times: [3.0, 2.8, 2.5], from: t0))

        let url = try BackupTransfer.writeTemporaryFile(file)
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let decoded = try BackupTransfer.decode(try Data(contentsOf: url))

        var report = BackupImportReport()
        let merged = BackupTransfer.mergedTraining(existing: file.training!,
                                                   incoming: decoded.training!,
                                                   report: &report)
        XCTAssertEqual(merged["corners BLD"]!["UFR"]!["AB"]!.count, 3)
        XCTAssertEqual(report.trainingAttemptsAdded, 0)
    }

    func testDecodeRejectsGarbageAndFutureFormats() throws {
        XCTAssertThrowsError(try BackupTransfer.decode(Data("nonsense".utf8)))

        var file = BackupFile()
        file.format = BackupFile.currentFormat + 1
        file.solves = [:]
        let url = try BackupTransfer.writeTemporaryFile(file)
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        XCTAssertThrowsError(try BackupTransfer.decode(try Data(contentsOf: url)))
    }
}
