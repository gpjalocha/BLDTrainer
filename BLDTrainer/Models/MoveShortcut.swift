import Foundation

/// Recognizes short "gesture" patterns in the live move stream, so the user can drive the app
/// from the cube instead of reaching for the phone mid-session (training: reset / pause /
/// resume; solve: DNF the last solve / remove it).
///
/// Every pattern is deliberately **net-identity** (four quarter turns of one face, or a turn
/// and its inverse): performing one leaves the cube exactly as it was, so a shortcut can never
/// corrupt the tracked state, complete a case by accident, or leave a scramble half-turned.
/// The trade-off is that a genuine `U U'` mistake-correction looks identical to the resume
/// gesture — which is why `U U'` is only ever matched while a session is *paused* and no moves
/// are being tracked.
///
/// Moves are the user-orientation strings `CubeMoveEvent.moveString` carries, so "U" means the
/// face the user actually has on top.
struct MoveShortcutDetector {
    /// Longest gap tolerated between two consecutive moves of one pattern. A shortcut is a
    /// deliberate flick of one face; anything slower is the user thinking, and the buffer is
    /// dropped so half a shortcut can't sit around waiting to be completed by a later turn.
    var maxGap: TimeInterval = 1.2

    private var recent: [String] = []
    private var lastTime: Date?
    /// Only as long as the longest pattern the app matches (`U U U U`).
    private let capacity = 4

    mutating func register(_ move: String, at time: Date) {
        if let last = lastTime, time.timeIntervalSince(last) > maxGap {
            recent.removeAll()
        }
        lastTime = time
        recent.append(move)
        if recent.count > capacity {
            recent.removeFirst(recent.count - capacity)
        }
    }

    /// True when the moves just registered end with `pattern`. Consumes the buffer on a hit,
    /// so a fifth `U` after a `U4` starts a fresh pattern instead of firing it again.
    mutating func consume(_ pattern: [String]) -> Bool {
        guard pattern.count <= recent.count,
              Array(recent.suffix(pattern.count)) == pattern else { return false }
        reset()
        return true
    }

    /// As `consume(_:)`, but for a pattern whose direction doesn't matter (`U U U U` and
    /// `U' U' U' U'` are the same gesture). Returns true on either.
    mutating func consumeQuadEitherDirection(face: String) -> Bool {
        consume(Array(repeating: face, count: 4))
            || consume(Array(repeating: face + "'", count: 4))
    }

    mutating func reset() {
        recent.removeAll()
        lastTime = nil
    }
}

/// The move patterns the app listens for, named once so the UI labels and the matchers can't
/// drift apart.
enum MoveShortcut {
    /// Four quarter turns of U — training's "reset the cube", solve's "(un)mark the last solve
    /// as a DNF".
    static let uQuadLabel = "U4"
    /// Four quarter turns of U in the counter-clockwise direction — solve's "remove the last
    /// solve". Spelled out because, unlike the others, direction is what distinguishes it.
    static let uPrimeQuadLabel = "U'4"
    /// Four quarter turns of D — training's "pause".
    static let dQuadLabel = "D4"
    /// A turn and its inverse — training's "resume" (only matched while paused, where nothing
    /// else reads the move stream).
    static let uInverseLabel = "U U'"

    static let uQuad = Array(repeating: "U", count: 4)
    static let uPrimeQuad = Array(repeating: "U'", count: 4)
    static let dQuad = Array(repeating: "D", count: 4)
    static let uInverse = ["U", "U'"]
    static let uPrimeInverse = ["U'", "U"]
}
