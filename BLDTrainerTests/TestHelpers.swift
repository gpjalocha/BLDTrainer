import Foundation
@testable import BLDTrainer

/// Parses a hex string like "fe10aa..." (whitespace tolerated) into raw bytes — the format to
/// paste captured/synthesized packets in from the app's Debug Log or a BLE sniffer.
func bytes(fromHex hex: String) -> [UInt8] {
    let clean = hex.filter { !$0.isWhitespace }
    var result: [UInt8] = []
    result.reserveCapacity(clean.count / 2)
    var index = clean.startIndex
    while index < clean.endIndex {
        let next = clean.index(index, offsetBy: 2, limitedBy: clean.endIndex) ?? clean.endIndex
        if let byte = UInt8(clean[index..<next], radix: 16) {
            result.append(byte)
        }
        index = next
    }
    return result
}

/// Converts a move string in the default solving orientation (red-front, white-top — e.g.
/// "R", "R'", "U") to the canonical wcaIndex (0-11) drivers report — the reverse of
/// `CubeOrientation.default.userMoves` — so test expectations can be written as readable
/// move strings instead of bare integers. Pinned to the default orientation so tests don't
/// depend on the simulator's persisted Settings.
func wcaIndex(forMoveString move: String) -> Int? {
    CubeOrientation.default.userMoves.firstIndex(of: move)
}

