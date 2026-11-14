import XCTest
@testable import BLDTrainer

/// The exportable beta log. Pure in-memory bookkeeping — no BLE, no UI — so the parts that decide
/// whether a tester's file is readable (ordering, repeat collapsing, trimming, the provenance
/// header) are all testable directly.
final class DiagnosticsLogTests: XCTestCase {

    /// Strips the "[HH:mm:ss.SSS] " prefix so assertions read as the text that was logged.
    private func texts(_ lines: [String]) -> [String] {
        lines.map { line in
            guard let close = line.firstIndex(of: "]") else { return line }
            return String(line[line.index(close, offsetBy: 2)...])
        }
    }

    // MARK: - Recording

    func testRecordsLinesInOrderWithTimestamps() {
        let log = DiagnosticsLog(capacity: 100, trimSlack: 10)
        log.record("first")
        log.record("second")
        log.record("third")

        XCTAssertEqual(log.lineCount, 3)
        XCTAssertEqual(texts(log.recentLines(10)), ["first", "second", "third"])

        // Every line carries a bracketed local timestamp with milliseconds.
        for line in log.recentLines(10) {
            XCTAssertEqual(line.prefix(1), "[")
            let stamp = line.dropFirst().prefix(while: { $0 != "]" })
            XCTAssertEqual(stamp.count, 12, "expected HH:mm:ss.SSS, got '\(stamp)'")
        }
    }

    func testRecentLinesReturnsNewestSuffix() {
        let log = DiagnosticsLog(capacity: 100, trimSlack: 10)
        for i in 1...10 { log.record("line \(i)") }

        XCTAssertEqual(texts(log.recentLines(3)), ["line 8", "line 9", "line 10"])
    }

    // MARK: - Repeat collapsing

    /// The point of this: a driver whose packet layout is wrong logs the same warning on every
    /// notification. Without collapsing, 500 of them push out every line explaining how the
    /// connection got there — which is the part that actually diagnoses the bug.
    func testIdenticalConsecutiveLinesCollapse() {
        let log = DiagnosticsLog(capacity: 100, trimSlack: 10)
        log.record("connected")
        for _ in 0..<500 { log.record("⚠️ unknown packet type 7") }

        XCTAssertEqual(log.lineCount, 2, "500 repeats must occupy one slot, not 500")
        let lines = log.recentLines(10)
        XCTAssertTrue(lines[1].hasSuffix("(×500)"), "got '\(lines[1])'")
        XCTAssertTrue(lines[1].contains("unknown packet type 7"))
    }

    func testSingleOccurrenceHasNoRepeatSuffix() {
        let log = DiagnosticsLog(capacity: 100, trimSlack: 10)
        log.record("connected")

        XCTAssertFalse(log.recentLines(1)[0].contains("×"))
    }

    func testNonAdjacentRepeatsDoNotCollapse() {
        let log = DiagnosticsLog(capacity: 100, trimSlack: 10)
        log.record("scanning")
        log.record("connected")
        log.record("scanning")

        XCTAssertEqual(texts(log.recentLines(10)), ["scanning", "connected", "scanning"])
    }

    // MARK: - Trimming

    func testTrimsToCapacityKeepingNewest() {
        let log = DiagnosticsLog(capacity: 20, trimSlack: 5)
        for i in 1...100 { log.record("line \(i)") }

        // Trimming happens in blocks (capacity + slack), so the count sits in [capacity, +slack].
        XCTAssertGreaterThanOrEqual(log.lineCount, 20)
        XCTAssertLessThanOrEqual(log.lineCount, 25)

        let kept = texts(log.recentLines(1000))
        XCTAssertEqual(kept.last, "line 100", "the newest line must survive trimming")
        XCTAssertFalse(kept.contains("line 1"), "the oldest lines must be dropped")
    }

    func testExportReportsDroppedLines() {
        let log = DiagnosticsLog(capacity: 20, trimSlack: 5)
        for i in 1...100 { log.record("line \(i)") }

        let text = log.exportText()
        XCTAssertTrue(text.contains("older lines dropped"),
                      "a truncated log must say so, or it reads as the whole session")
        XCTAssertTrue(text.contains("the log keeps the most recent 20"))
    }

    func testNoDroppedNoteWhenNothingTrimmed() {
        let log = DiagnosticsLog(capacity: 100, trimSlack: 10)
        log.record("one")

        XCTAssertFalse(log.exportText().contains("dropped"))
    }

    // MARK: - Export

    /// Without provenance a tester's file is a wall of text with no way to tell which build,
    /// which iOS, or which phone produced it.
    func testExportHeaderCarriesProvenance() {
        let log = DiagnosticsLog(capacity: 100, trimSlack: 10)
        log.record("connected")

        let text = log.exportText()
        for field in ["BLDTrainer diagnostics log", "exported:", "app:", "device:", "config:", "verbose:"] {
            XCTAssertTrue(text.contains(field), "export header is missing '\(field)'")
        }
    }

    func testExportContainsEveryRecordedLine() {
        let log = DiagnosticsLog(capacity: 100, trimSlack: 10)
        for i in 1...30 { log.record("line \(i)") }

        let text = log.exportText()
        for i in 1...30 {
            XCTAssertTrue(text.contains("line \(i)"), "export dropped 'line \(i)'")
        }
    }

    func testExportedFileRoundTrips() throws {
        let log = DiagnosticsLog(capacity: 100, trimSlack: 10)
        log.record("connected to WCU_MY32_1A2B")

        let url = try log.writeTemporaryFile()
        defer { try? FileManager.default.removeItem(at: url) }

        XCTAssertEqual(url.pathExtension, "txt")
        let contents = try String(contentsOf: url, encoding: .utf8)
        XCTAssertEqual(contents, log.exportText())
        XCTAssertTrue(contents.contains("connected to WCU_MY32_1A2B"))
    }

    // MARK: - Clearing

    func testClearEmptiesAndNotesItself() {
        let log = DiagnosticsLog(capacity: 100, trimSlack: 10)
        for i in 1...50 { log.record("line \(i)") }
        log.clear()

        // One line survives: the marker saying the clear happened, so an exported file is never
        // silently missing the history that preceded it.
        XCTAssertEqual(log.lineCount, 1)
        XCTAssertEqual(texts(log.recentLines(10)), ["— log cleared —"])
        XCTAssertFalse(log.exportText().contains("dropped"), "clearing resets the dropped count")
    }
}
