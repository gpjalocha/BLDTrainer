import CoreBluetooth
import Foundation

/// Driver for Giiker / Xiaomi Mi Smart Magic Cube. Ported from cstimer's `giikercube.js`.
///
/// This protocol has **no move counter** — the other drivers reconcile dropped notifications
/// against a rolling counter, and there is nothing here to count. What it does carry, in every
/// notification, is the *entire absolute cube state* (corner/edge permutation + orientation)
/// alongside a 4-move history. That state is the reconciliation mechanism: this driver keeps its
/// own ledger of the physical cube in the hardware's frame and, on each packet, emits the shortest
/// suffix of the history that carries the ledger to the reported state.
///
/// So a dropped notification recovers (the next packet's state won't match after one move, but
/// will after two), a repeated or move-less notification emits nothing instead of a phantom move,
/// and only losing more than 4 moves at once is unrecoverable. Reading just the newest history
/// entry per packet — cstimer's approach, since it drives everything off the absolute state and
/// never needs a move stream — silently dropped moves on fast turning, which for a BLD timer means
/// a wrong reconstruction rather than a visible failure.
///
/// If the state can't be decoded, or no suffix reconciles, the driver falls back to emitting the
/// newest history entry (the old behavior) and re-anchors, so a wrong reading of the state layout
/// degrades to what it did before rather than to a cube that reports nothing. **Untested against
/// real hardware** — that fallback is deliberate insurance.
///
/// Uses two separate BLE services: one for cube-state/move notifications, one for battery
/// request/response (battery is fetched by a one-shot write + listen, not built into move packets).
final class GiikerCubeDriver: CubeDriver {
    static let namePrefixes = ["Gi", "Mi Smart Magic Cube", "Hi-"]
    static var serviceUUIDs: [CBUUID] { [serviceUUIDData, serviceUUIDRW] }
    let supportsGyro = false
    let usesManualMAC = false
    weak var delegate: CubeDriverDelegate?

    private static let serviceUUIDData = CBUUID(string: "0000aadb-0000-1000-8000-00805f9b34fb")
    private static let charUUIDData    = CBUUID(string: "0000aadc-0000-1000-8000-00805f9b34fb")

    private static let serviceUUIDRW = CBUUID(string: "0000aaaa-0000-1000-8000-00805f9b34fb")
    private static let charUUIDRead  = CBUUID(string: "0000aaab-0000-1000-8000-00805f9b34fb")
    private static let charUUIDWrite = CBUUID(string: "0000aaac-0000-1000-8000-00805f9b34fb")

    private static let opcodeBattery: UInt8 = 0xb5

    // De-obfuscation table used only when the packet's last byte is 0xa7 (cstimer's `toHexVal`).
    private static let obfuscationKey: [Int] = [
        176, 81, 104, 224, 86, 137, 237, 119, 38, 26, 193, 161, 210, 126, 150, 81, 93, 13, 236, 249,
        89, 235, 88, 24, 113, 81, 214, 131, 130, 199, 2, 169, 39, 165, 171, 41,
    ]

    // Giiker's move-history byte order is "BDLURF" (face index 0=B,1=D,2=L,3=U,4=R,5=F) — distinct
    // from the "URFDLB" convention other drivers use, so this maps directly to the canonical
    // FBUDLR pair order (0-5) instead of going through WCAAxis.
    private static let bdlurfToFBUDLRPair: [Int] = [1, 3, 4, 2, 5, 0]

    /// wcaIndex -> move string in the HARDWARE's frame, for advancing `hwState`. Pair order is
    /// F,B,U,D,L,R (see `CubeOrientation.userMoves`); the user-orientation remap is
    /// `BluetoothManager`'s job, so the ledger and the packet stay in one frame.
    private static let wcaMoveStrings = ["F", "F'", "B", "B'", "U", "U'",
                                         "D", "D'", "L", "L'", "R", "R'"]

    /// Corner-orientation sign per position (cstimer's `coMask`): half the corners report their
    /// twist in the opposite direction.
    private static let coMask = [-1, 1, -1, 1, 1, -1, 1, -1]

    /// Our ledger of the physical cube in the hardware's own frame, advanced by every move we
    /// emit. Nil until the first packet anchors it. Deliberately NOT reset by
    /// `BluetoothManager.resetCubeState()` — that re-anchors the *app's* state, while this tracks
    /// the physical cube and is re-anchored only by the cube's own reports.
    private var hwState: CubeState?

    private weak var peripheral: CBPeripheral?
    private var dataCharacteristic: CBCharacteristic?
    private var batteryWriteCharacteristic: CBCharacteristic?
    private var batteryReadCharacteristic: CBCharacteristic?

    init() {}

    func setDeviceName(_ name: String) {}
    func setAdvertisementManufacturerData(_ data: Data?) {}
    func setStoredMAC(_ mac: String?) {}
    func provideManualMAC(_ mac: String) {}

    func didDiscoverServices(_ services: [CBService], peripheral: CBPeripheral) {
        self.peripheral = peripheral
        if let dataService = services.first(where: { $0.uuid == Self.serviceUUIDData }) {
            peripheral.discoverCharacteristics([Self.charUUIDData], for: dataService)
        }
        if let rwService = services.first(where: { $0.uuid == Self.serviceUUIDRW }) {
            peripheral.discoverCharacteristics([Self.charUUIDRead, Self.charUUIDWrite], for: rwService)
        }
    }

    func didDiscoverCharacteristics(_ characteristics: [CBCharacteristic], for service: CBService, peripheral: CBPeripheral) {
        if service.uuid == Self.serviceUUIDData {
            guard let dc = characteristics.first(where: { $0.uuid == Self.charUUIDData }) else {
                delegate?.driver(self, log: "⚠️ Giiker: data characteristic not found")
                return
            }
            dataCharacteristic = dc
            peripheral.setNotifyValue(true, for: dc)
            delegate?.driver(self, log: "Giiker: subscribed to data notifications")
        } else if service.uuid == Self.serviceUUIDRW {
            batteryReadCharacteristic  = characteristics.first { $0.uuid == Self.charUUIDRead }
            batteryWriteCharacteristic = characteristics.first { $0.uuid == Self.charUUIDWrite }
        }
    }

    func requestBattery() {
        guard let rc = batteryReadCharacteristic, let wc = batteryWriteCharacteristic, let p = peripheral else { return }
        p.setNotifyValue(true, for: rc)
        p.writeValue(Data([Self.opcodeBattery]), for: wc, type: .withResponse)
    }

    func setGyroscopeEnabled(_ enabled: Bool) {}

    func didUpdateValue(_ data: Data, for characteristic: CBCharacteristic, peripheral: CBPeripheral) {
        if characteristic.uuid == Self.charUUIDData {
            parseState([UInt8](data))
        } else if characteristic.uuid == Self.charUUIDRead {
            guard data.count > 1 else { return }
            delegate?.driver(self, didUpdateBattery: Int([UInt8](data)[1]))
            peripheral.setNotifyValue(false, for: characteristic)
        }
    }

    private func toNibbles(_ rawIn: [UInt8]) -> [Int] {
        var raw = rawIn.map { Int($0) }
        if raw.count > 18, raw[18] == 0xa7 {
            let k1 = (raw[19] >> 4) & 0xf
            let k2 = raw[19] & 0xf
            for i in 0..<18 {
                raw[i] += Self.obfuscationKey[i + k1] + Self.obfuscationKey[i + k2]
            }
            raw = Array(raw.prefix(18))
        }
        var nibbles: [Int] = []
        nibbles.reserveCapacity(raw.count * 2)
        for byte in raw {
            nibbles.append((byte >> 4) & 0xf)
            nibbles.append(byte & 0xf)
        }
        return nibbles
    }

    /// Decodes one raw on-the-wire move/state packet — no CoreBluetooth dependency, so integration
    /// tests can call this directly with captured/synthesized bytes and assert on a mock delegate.
    func parsePacket(_ raw: [UInt8]) {
        parseState(raw)
    }

    private func parseState(_ raw: [UInt8]) {
        guard raw.count >= 20 else { return }
        let nibbles = toNibbles(raw)
        // Move history lives at nibbles[32...] (up to 4 entries of face+direction); bounds-checked
        // since the de-obfuscated path leaves only 36 nibbles, i.e. 2 entries (mirrors cstimer
        // exactly — it has the same truncation behavior, not something introduced here).
        guard nibbles.count >= 34 else { return }
        let historyCount = min(4, (nibbles.count - 32) / 2)
        // Newest first, matching cstimer's `prevMoves` (its debug line reverses to print
        // chronologically). Each entry is the wcaIndex list for that turn — a half turn is two.
        let history: [[Int]] = (0..<historyCount).map {
            Self.decodeHistoryEntry(face: nibbles[32 + $0 * 2], direction: nibbles[33 + $0 * 2])
        }

        guard let reported = Self.decodeState(nibbles) else {
            DebugLog.event("⚠️ Giiker: undecodable cube state, falling back to newest history move")
            emitNewestOnly(history)
            hwState = nil            // re-anchor from the next decodable packet
            return
        }

        // First packet establishes the baseline — the cube may already be scrambled, and the
        // moves that got it there are not ours to report (same rule as Moyu/GAN's first packet).
        guard let previous = hwState else {
            hwState = reported
            DebugLog.event("Giiker: anchored cube state baseline")
            return
        }

        // Shortest suffix of the history that reconciles: k = 0 means nothing changed (a repeat
        // notification), k = 1 the normal case, k > 1 recovers notifications we never saw.
        for k in 0...historyCount {
            let recovered = history.prefix(k).reversed().flatMap { $0 }   // oldest first
            var candidate = previous
            for wcaIndex in recovered {
                candidate.applyMoveString(Self.wcaMoveStrings[wcaIndex])
            }
            guard candidate == reported else { continue }
            hwState = reported
            if k > 1 {
                DebugLog.event("Giiker: recovered \(k - 1) missed move(s) from history")
            }
            if !recovered.isEmpty {
                delegate?.driver(self, didDecodeMoves: recovered)
            }
            return
        }

        // More than `historyCount` moves lost, or the cube was turned while we weren't listening.
        // Report the newest move so a single turn still lands, then trust the reported state.
        DebugLog.event("⚠️ Giiker: state does not match any history suffix — re-anchoring "
                     + "(more than \(historyCount) moves missed?)")
        emitNewestOnly(history)
        hwState = reported
    }

    private func emitNewestOnly(_ history: [[Int]]) {
        guard let newest = history.first, !newest.isEmpty else { return }
        delegate?.driver(self, didDecodeMoves: newest)
    }

    /// One history entry -> wcaIndex list. Empty for an invalid face or one of cstimer's
    /// no-direction codes (its `" 2'".charAt(i)` is out of range for i >= 3).
    static func decodeHistoryEntry(face: Int, direction: Int) -> [Int] {
        guard face >= 1, face <= 6 else { return [] }
        let pair = bdlurfToFBUDLRPair[face - 1]
        switch (direction - 1) % 7 {
        case 0: return [pair * 2]                  // CW
        case 1: return [pair * 2, pair * 2]         // double — wcaIndex has no half-turn slot
        case 2: return [pair * 2 + 1]               // CCW
        default: return []
        }
    }

    /// The absolute cube state carried by every packet, in the hardware's own frame.
    ///
    /// Layout (cstimer's `parseState`): nibbles 0-7 corner permutation (1-based), 8-15 corner
    /// orientation (signed per `coMask`), 16-27 edge permutation (1-based), 28-30 the 12 edge
    /// orientation bits MSB-first. cstimer's `CubieCube.ca[i]`/`ea[i]` mean "the cubie at position
    /// i", which is exactly `CubeState.cp[i]`/`ep[i]` — same Kociemba convention, no remapping.
    ///
    /// Nil on anything malformed, so a bad packet re-anchors rather than corrupting the ledger.
    static func decodeState(_ nibbles: [Int]) -> CubeState? {
        guard nibbles.count >= 31 else { return nil }
        var state = CubeState()
        var seenCorners = Set<Int>(), seenEdges = Set<Int>()

        for i in 0..<8 {
            let piece = nibbles[i] - 1
            guard (0..<8).contains(piece), seenCorners.insert(piece).inserted else { return nil }
            state.cp[i] = piece
            let twist = nibbles[i + 8]
            guard (0...2).contains(twist) else { return nil }
            state.co[i] = ((3 + twist * coMask[i]) % 3 + 3) % 3
        }
        for i in 0..<12 {
            let piece = nibbles[i + 16] - 1
            guard (0..<12).contains(piece), seenEdges.insert(piece).inserted else { return nil }
            state.ep[i] = piece
            // 4 bits per nibble, MSB first: eo[i] is bit (3 - i % 4) of nibble 28 + i / 4.
            state.eo[i] = (nibbles[28 + i / 4] >> (3 - i % 4)) & 1
        }
        return state
    }

    func clear() {
        peripheral = nil
        dataCharacteristic = nil
        batteryWriteCharacteristic = nil
        batteryReadCharacteristic = nil
        // The next connection re-anchors from its own first packet — the physical cube may have
        // been turned while disconnected.
        hwState = nil
    }
}
