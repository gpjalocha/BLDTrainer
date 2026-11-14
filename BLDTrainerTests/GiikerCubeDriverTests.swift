import XCTest
@testable import BLDTrainer

/// Giiker has no move counter, so its dropped-move recovery runs entirely off the absolute cube
/// state in every packet. There is no hardware here to capture from, but the packet layout is
/// fully specified, so these tests **synthesise** packets from a `CubeState` plus a move history
/// and drive the real `parsePacket`. That exercises the whole reconciliation path — baseline
/// anchoring, the normal one-move case, recovery of notifications that never arrived, repeat
/// notifications, and the unrecoverable case.
///
/// What this cannot prove is that a real Giiker lays its nibbles out the way `decodeState` reads
/// them (encoder and decoder share that assumption). It proves the machinery around it, and the
/// driver falls back to the old newest-move-only behavior if a real cube disagrees.
final class GiikerCubeDriverTests: XCTestCase {

    private var driver: GiikerCubeDriver!
    private var delegate: MockCubeDriverDelegate!

    override func setUp() {
        super.setUp()
        driver = GiikerCubeDriver()
        delegate = MockCubeDriverDelegate()
        driver.delegate = delegate
    }

    /// `MockCubeDriverDelegate` only appends, so "what happened next" means a fresh recorder.
    private func resetRecorder() {
        delegate = MockCubeDriverDelegate()
        driver.delegate = delegate
    }

    // MARK: - Packet synthesis

    /// Face order in the history nibbles is "BDLURF" (1-based).
    private static let bdlurf = ["B", "D", "L", "U", "R", "F"]

    /// Builds the 20 raw bytes for one notification: absolute `state` plus `history` newest-first,
    /// each entry a move string like "R" / "R'" / "R2".
    private func packet(state: CubeState, history: [String]) -> [UInt8] {
        var nibbles = [Int](repeating: 0, count: 40)
        let coMask = [-1, 1, -1, 1, 1, -1, 1, -1]
        for i in 0..<8 {
            nibbles[i] = state.cp[i] + 1
            // Inverse of the driver's decode: twist * coMask[i] ≡ co[i] (mod 3).
            nibbles[i + 8] = (0...2).first { ((3 + $0 * coMask[i]) % 3 + 3) % 3 == state.co[i] }!
        }
        for i in 0..<12 {
            nibbles[i + 16] = state.ep[i] + 1
            if state.eo[i] == 1 { nibbles[28 + i / 4] |= 1 << (3 - i % 4) }
        }
        for (k, move) in history.prefix(4).enumerated() {
            let face = String(move.prefix(1))
            nibbles[32 + k * 2] = Self.bdlurf.firstIndex(of: face)! + 1
            let suffix = move.dropFirst()
            nibbles[33 + k * 2] = (suffix == "2" ? 2 : suffix == "'" ? 3 : 1)
        }
        // Two nibbles per byte, high first. Byte 18 must not be 0xa7 or the de-obfuscation path
        // triggers; a valid history nibble is 1...6, so 0xa7 can never occur here.
        return (0..<20).map { UInt8(nibbles[$0 * 2] << 4 | nibbles[$0 * 2 + 1]) }
    }

    private func state(_ moves: String) -> CubeState {
        var s = CubeState.solved
        for m in moves.split(separator: " ") { s.applyMoveString(String(m)) }
        return s
    }

    /// wcaIndex list for a move string, in the driver's F,B,U,D,L,R pair order.
    private func wca(_ moves: String) -> [Int] {
        let pair = ["F": 0, "B": 1, "U": 2, "D": 3, "L": 4, "R": 5]
        return moves.split(separator: " ").flatMap { token -> [Int] in
            let p = pair[String(token.prefix(1))]!
            if token.hasSuffix("2") { return [p * 2, p * 2] }
            return [p * 2 + (token.hasSuffix("'") ? 1 : 0)]
        }
    }

    // MARK: - Layout

    /// The synthesised packet must decode back to the state it was built from, or every other
    /// test here is vacuous.
    func testStateRoundTripsThroughTheNibbleLayout() {
        for alg in ["", "R", "R U R' U'", "F R U' B2 L D' R2"] {
            let s = state(alg)
            let nibbles = packet(state: s, history: []).flatMap { [Int($0) >> 4, Int($0) & 0xf] }
            XCTAssertEqual(GiikerCubeDriver.decodeState(nibbles), s, "round trip for '\(alg)'")
        }
    }

    func testMalformedStateIsRejectedRatherThanDecodedWrong() {
        var nibbles = packet(state: .solved, history: []).flatMap { [Int($0) >> 4, Int($0) & 0xf] }
        nibbles[0] = 0                    // corner index 0 is invalid (permutation is 1-based)
        XCTAssertNil(GiikerCubeDriver.decodeState(nibbles))

        nibbles = packet(state: .solved, history: []).flatMap { [Int($0) >> 4, Int($0) & 0xf] }
        nibbles[1] = nibbles[0]           // duplicate corner — not a permutation
        XCTAssertNil(GiikerCubeDriver.decodeState(nibbles))

        XCTAssertNil(GiikerCubeDriver.decodeState([1, 2, 3]))   // too short
    }

    func testHistoryEntryDecodesFaceAndDirection() {
        // Face nibble 5 = "R" in the BDLURF order; direction 1/2/3 = CW/double/CCW.
        XCTAssertEqual(GiikerCubeDriver.decodeHistoryEntry(face: 5, direction: 1), wca("R"))
        XCTAssertEqual(GiikerCubeDriver.decodeHistoryEntry(face: 5, direction: 2), wca("R2"))
        XCTAssertEqual(GiikerCubeDriver.decodeHistoryEntry(face: 5, direction: 3), wca("R'"))
        XCTAssertEqual(GiikerCubeDriver.decodeHistoryEntry(face: 0, direction: 1), [])
        XCTAssertEqual(GiikerCubeDriver.decodeHistoryEntry(face: 7, direction: 1), [])
    }

    // MARK: - Reconciliation

    /// The cube may already be scrambled when we connect; those turns are not ours to report.
    func testFirstPacketAnchorsAndEmitsNothing() {
        driver.parsePacket(packet(state: state("R U"), history: ["U", "R"]))
        XCTAssertTrue(delegate.allMoves.isEmpty)
    }

    func testSingleMoveEmitsThatMove() {
        driver.parsePacket(packet(state: .solved, history: []))
        driver.parsePacket(packet(state: state("R"), history: ["R"]))
        XCTAssertEqual(delegate.allMoves, wca("R"))
    }

    func testHalfTurnEmitsTwoQuarterTurns() {
        driver.parsePacket(packet(state: .solved, history: []))
        driver.parsePacket(packet(state: state("R2"), history: ["R2"]))
        XCTAssertEqual(delegate.allMoves, wca("R2"))
    }

    /// The whole point: a notification that never arrived is recovered from the next packet's
    /// history, because the state only reconciles after replaying both moves.
    func testDroppedNotificationIsRecovered() {
        driver.parsePacket(packet(state: .solved, history: []))
        // The packet for "R" is never delivered; the next one reports the state after "R U".
        driver.parsePacket(packet(state: state("R U"), history: ["U", "R"]))
        XCTAssertEqual(delegate.allMoves, wca("R U"), "both moves, oldest first")
    }

    func testThreeDroppedNotificationsAreRecovered() {
        driver.parsePacket(packet(state: .solved, history: []))
        driver.parsePacket(packet(state: state("R U F' L"),
                                  history: ["L", "F'", "U", "R"]))
        XCTAssertEqual(delegate.allMoves, wca("R U F' L"))
    }

    /// A repeat of the same notification must not replay its move — the old driver emitted the
    /// newest history entry unconditionally, which turned one turn into two.
    func testRepeatedNotificationEmitsNothing() {
        driver.parsePacket(packet(state: .solved, history: []))
        driver.parsePacket(packet(state: state("R"), history: ["R"]))
        resetRecorder()
        driver.parsePacket(packet(state: state("R"), history: ["R"]))
        XCTAssertTrue(delegate.allMoves.isEmpty)
    }

    /// A half turn reported as two separate quarter-turn entries must not double-count: the
    /// suffix search stops at the shortest reconciling k.
    func testShortestReconcilingSuffixWins() {
        driver.parsePacket(packet(state: .solved, history: []))
        // History still carries the older "U", but only "R" is new.
        driver.parsePacket(packet(state: state("R"), history: ["R", "U", "F", "L"]))
        XCTAssertEqual(delegate.allMoves, wca("R"))
    }

    /// Beyond the 4-move history nothing can be reconstructed. The driver must still land the
    /// newest turn and re-anchor, rather than wedging or replaying garbage.
    func testMoreThanHistoryLostFallsBackToNewestAndReanchors() {
        driver.parsePacket(packet(state: .solved, history: []))
        driver.parsePacket(packet(state: state("R U F' L D B"),
                                  history: ["B", "D", "L", "F'"]))
        XCTAssertEqual(delegate.allMoves, wca("B"), "newest move only")

        // Re-anchored: the following single move reconciles normally again.
        resetRecorder()
        driver.parsePacket(packet(state: state("R U F' L D B R"),
                                  history: ["R", "B", "D", "L"]))
        XCTAssertEqual(delegate.allMoves, wca("R"))
    }

    /// A disconnect drops the ledger — the cube can be turned while away, so the next connection
    /// must anchor afresh instead of emitting a bogus recovery.
    func testClearResetsTheBaseline() {
        driver.parsePacket(packet(state: .solved, history: []))
        driver.clear()
        resetRecorder()
        resetRecorder()
        driver.parsePacket(packet(state: state("R U"), history: ["U", "R"]))
        XCTAssertTrue(delegate.allMoves.isEmpty, "first packet after clear re-anchors")
    }
}
