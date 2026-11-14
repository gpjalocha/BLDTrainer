import Foundation
@testable import BLDTrainer

/// Records every `CubeDriverDelegate` callback so tests can assert on what a driver reported,
/// without any CoreBluetooth involvement.
final class MockCubeDriverDelegate: CubeDriverDelegate {
    private(set) var moveCalls: [[Int]] = [] // one entry per didDecodeMoves call, in call order
    private(set) var batteryLevels: [Int] = []
    private(set) var gyroStates: [Bool] = []
    private(set) var gyroPromptCount = 0
    private(set) var manualMACRequests: [String?] = []
    private(set) var confirmedMACs: [String] = []
    private(set) var stateResetCount = 0
    private(set) var logs: [String] = []

    /// On by default here (unlike the app, where it is an opt-in battery cost) so tests still see
    /// the drivers' per-packet raw-hex lines — that is what `logs` is for.
    var verboseLogging = true

    /// All decoded moves flattened across calls, in order — usually what you want to assert against.
    var allMoves: [Int] { moveCalls.flatMap { $0 } }

    func driver(_ driver: CubeDriver, didDecodeMoves wcaIndices: [Int]) {
        moveCalls.append(wcaIndices)
    }

    func driver(_ driver: CubeDriver, didUpdateBattery level: Int) {
        batteryLevels.append(level)
    }

    func driver(_ driver: CubeDriver, didUpdateGyroEnabled enabled: Bool) {
        gyroStates.append(enabled)
    }

    func driverRequestsGyroDisablePrompt(_ driver: CubeDriver) {
        gyroPromptCount += 1
    }

    func driverNeedsManualMAC(_ driver: CubeDriver, suggested: String?) {
        manualMACRequests.append(suggested)
    }

    func driver(_ driver: CubeDriver, didConfirmMAC mac: String) {
        confirmedMACs.append(mac)
    }

    func driverRequestsStateReset(_ driver: CubeDriver) {
        stateResetCount += 1
    }

    func driver(_ driver: CubeDriver, log message: String) {
        logs.append(message)
    }

    /// Clears everything recorded so far, for tests that assert on what happened *after* some
    /// setup step (e.g. "no write was suppressed once the key was confirmed").
    func reset() {
        moveCalls = []
        batteryLevels = []
        gyroStates = []
        gyroPromptCount = 0
        manualMACRequests = []
        confirmedMACs = []
        stateResetCount = 0
        logs = []
    }
}
