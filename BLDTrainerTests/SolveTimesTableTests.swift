import XCTest
@testable import BLDTrainer

/// The Solve tab's times table — one row per solve with the rolling averages that ended on it.
///
/// Worth testing rather than eyeballing: an average that is one solve out of step, or that
/// mishandles a DNF, still renders as a perfectly plausible column of two-decimal numbers.
/// These are the same assertions the TypeScript port makes over `solveTimesRows`, so the two
/// implementations can be compared line for line.
final class SolveTimesTableTests: XCTestCase {

    /// A solve of `total` seconds, split 40/60 into memo and exec so the columns stay
    /// distinguishable in a failure message.
    private func solve(_ total: Double, dnf: Bool = false, plusTwo: Bool = false) -> SolveEntry {
        SolveEntry(scramble: "", memoTime: total * 0.4, solveTime: total * 0.6,
                   totalTime: total, dnf: dnf, plusTwo: plusTwo, date: Date())
    }

    private func value(_ result: SolveSessionViewModel.WindowResult) -> Double? {
        if case .value(let v) = result { return v }
        return nil
    }

    private func isDNF(_ result: SolveSessionViewModel.WindowResult) -> Bool {
        if case .dnf = result { return true }
        return false
    }

    private func isUnavailable(_ result: SolveSessionViewModel.WindowResult) -> Bool {
        if case .unavailable = result { return true }
        return false
    }

    /// Column order is (mo3, ao5, ao12) — `SolveTimesTable.kinds`.
    private func mo3(_ row: SolveTimesTable.Row) -> SolveSessionViewModel.WindowResult { row.windows[0] }
    private func ao5(_ row: SolveTimesTable.Row) -> SolveSessionViewModel.WindowResult { row.windows[1] }
    private func ao12(_ row: SolveTimesTable.Row) -> SolveSessionViewModel.WindowResult { row.windows[2] }

    func testNumbersRowsChronologically() {
        let rows = SolveTimesTable.rows(for: [solve(10), solve(20), solve(30)])
        XCTAssertEqual(rows.map(\.attempt), [1, 2, 3])
        XCTAssertEqual(rows[2].entry.totalTime, 30)
        XCTAssertEqual(rows[2].entry.memoTime, 12, accuracy: 1e-9)
        XCTAssertEqual(rows[2].entry.solveTime, 18, accuracy: 1e-9)
    }

    func testWindowIsUnavailableUntilEnoughSolvesExist() {
        let two = SolveTimesTable.rows(for: [solve(10), solve(20)])
        XCTAssertTrue(isUnavailable(mo3(two[0])))
        XCTAssertTrue(isUnavailable(mo3(two[1])))
        XCTAssertTrue(isUnavailable(ao5(two[1])))

        let three = SolveTimesTable.rows(for: [solve(10), solve(20), solve(30)])
        XCTAssertEqual(value(mo3(three[2])) ?? .nan, 20, accuracy: 1e-9)
        XCTAssertTrue(isUnavailable(ao5(three[2])))
    }

    func testAveragesTheTrailingWindowSoEachRowDiffersFromTheNext() {
        let rows = SolveTimesTable.rows(for: [solve(10), solve(20), solve(30), solve(40)])
        XCTAssertEqual(value(mo3(rows[2])) ?? .nan, 20, accuracy: 1e-9)   // 10, 20, 30
        XCTAssertEqual(value(mo3(rows[3])) ?? .nan, 30, accuracy: 1e-9)   // 20, 30, 40
    }

    func testAo5DropsBestAndWorstButMo3DoesNot() {
        // 1,2,3,4,100 -> drop 1 and 100, mean(2,3,4) = 3. The untrimmed mo3 over the last three
        // keeps the 100, which is what makes the trimming visible at all.
        let rows = SolveTimesTable.rows(for: [solve(1), solve(2), solve(3), solve(4), solve(100)])
        XCTAssertEqual(value(ao5(rows[4])) ?? .nan, 3, accuracy: 1e-9)
        XCTAssertEqual(value(mo3(rows[4])) ?? .nan, (3 + 4 + 100) / 3, accuracy: 1e-9)
    }

    func testSingleDNFVoidsMo3ButIsAo5sDroppedWorst() {
        let rows = SolveTimesTable.rows(
            for: [solve(1), solve(2), solve(3), solve(4), solve(9, dnf: true)])
        XCTAssertTrue(isDNF(mo3(rows[4])))
        XCTAssertEqual(value(ao5(rows[4])) ?? .nan, (2 + 3 + 4) / 3, accuracy: 1e-9)
    }

    func testTwoDNFsInAWindowVoidAo5() {
        let rows = SolveTimesTable.rows(
            for: [solve(1), solve(2), solve(3, dnf: true), solve(4), solve(5, dnf: true)])
        XCTAssertTrue(isDNF(ao5(rows[4])))
    }

    func testADNFKeepsItsOwnRecordedTotalFlaggedRatherThanHidden() {
        let rows = SolveTimesTable.rows(for: [solve(12.5, dnf: true)])
        XCTAssertTrue(rows[0].isDNF)
        XCTAssertEqual(rows[0].entry.totalTime, 12.5)
    }

    func testLimitBoundsTheRowsBuiltWithoutChangingWhatTheAveragesSaw() {
        // 20 solves, last 5 kept. The oldest kept row is attempt 16, and its ao12 must still be
        // the average of attempts 5-16 — a limit that also truncated the samples would either
        // report `.unavailable` here or average a shorter window.
        let all = (1...20).map { solve(Double($0)) }
        let limited = SolveTimesTable.rows(for: all, limit: 5)
        XCTAssertEqual(limited.map(\.attempt), [16, 17, 18, 19, 20])
        XCTAssertEqual(value(ao12(limited[0])) ?? .nan, 10.5, accuracy: 1e-9)

        let full = SolveTimesTable.rows(for: all)
        XCTAssertEqual(limited.map { value(ao12($0)) ?? .nan },
                       full.suffix(5).map { value(ao12($0)) ?? .nan })

        // A limit past the end is simply everything.
        XCTAssertEqual(SolveTimesTable.rows(for: all, limit: 500).count, 20)
    }

    func testAo12OverTwelveSolves() {
        // 1...12: drop 1 and 12, mean(2...11) = 6.5.
        let rows = SolveTimesTable.rows(for: (1...12).map { solve(Double($0)) })
        XCTAssertEqual(value(ao12(rows[11])) ?? .nan, 6.5, accuracy: 1e-9)
        XCTAssertTrue(isUnavailable(ao12(rows[10])))
    }
}
