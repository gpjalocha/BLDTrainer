import CoreBluetooth
import Foundation

/// Driver for the older Moyu Weilong AI ("MHC"-prefixed BLE name, not the v10 — see
/// `MoyuCubeDriver` for that). Ported from cstimer's `moyucube.js`.
///
/// Unlike every other supported cube, this hardware doesn't report discrete quarter-turn events
/// directly — it streams a continuous rotation angle (0-8) per face, and a move is only inferred
/// when that angle crosses the 4↔5 boundary (i.e. passes the half-turn point), mirrored exactly
/// from cstimer's threshold logic below. No encryption, and the hardware has no real battery
/// report (cstimer's own implementation is a no-op here too).
final class MoyuMHCCubeDriver: CubeDriver {
    static let namePrefixes = ["MHC"]
    static var serviceUUIDs: [CBUUID] { [serviceUUID] }
    let supportsGyro = false
    let usesManualMAC = false
    weak var delegate: CubeDriverDelegate?

    private static let serviceUUID = CBUUID(string: "00001000-0000-1000-8000-00805f9b34fb")
    private static let writeUUID   = CBUUID(string: "00001001-0000-1000-8000-00805f9b34fb")
    private static let readUUID    = CBUUID(string: "00001002-0000-1000-8000-00805f9b34fb")
    private static let turnUUID    = CBUUID(string: "00001003-0000-1000-8000-00805f9b34fb")
    private static let gyroUUID    = CBUUID(string: "00001004-0000-1000-8000-00805f9b34fb")

    // Hardware face byte (0-5) -> "URFDLB" axis index, per cstimer's `axis = [3,4,5,1,2,0][face]`.
    private static let faceToAxis: [Int] = [3, 4, 5, 1, 2, 0]

    private weak var peripheral: CBPeripheral?
    private var turnCharacteristic: CBCharacteristic?

    /// Rolling rotation position (0-8) per face, mod 9 — mirrors cstimer's `faceStatus`.
    private var faceStatus: [Int] = Array(repeating: 0, count: 6)

    init() {}

    func setDeviceName(_ name: String) {}
    func setAdvertisementManufacturerData(_ data: Data?) {}
    func setStoredMAC(_ mac: String?) {}
    func provideManualMAC(_ mac: String) {}

    func didDiscoverServices(_ services: [CBService], peripheral: CBPeripheral) {
        self.peripheral = peripheral
        guard let service = services.first(where: { $0.uuid == Self.serviceUUID }) else {
            delegate?.driver(self, log: "⚠️ Moyu MHC: service not found")
            return
        }
        peripheral.discoverCharacteristics([Self.writeUUID, Self.readUUID, Self.turnUUID, Self.gyroUUID], for: service)
    }

    func didDiscoverCharacteristics(_ characteristics: [CBCharacteristic], for service: CBService, peripheral: CBPeripheral) {
        for char in characteristics where char.uuid == Self.turnUUID {
            turnCharacteristic = char
        }
        guard let tc = turnCharacteristic else {
            delegate?.driver(self, log: "⚠️ Moyu MHC: turn characteristic not found")
            return
        }
        peripheral.setNotifyValue(true, for: tc)
        // Read/gyro characteristics exist on this hardware but cstimer's reference never parses
        // them beyond logging — left unsubscribed here since nothing actionable comes from them.
        delegate?.driver(self, log: "Moyu MHC: subscribed to turn notifications")
    }

    func requestBattery() {
        // No real battery report on this hardware (cstimer's own implementation is a no-op too).
    }

    func setGyroscopeEnabled(_ enabled: Bool) {}

    func didUpdateValue(_ data: Data, for characteristic: CBCharacteristic, peripheral: CBPeripheral) {
        guard characteristic.uuid == Self.turnUUID else { return }
        parsePacket([UInt8](data))
    }

    /// Decodes one raw turn-characteristic packet — no CoreBluetooth dependency, so integration
    /// tests can call this directly with captured/synthesized bytes and assert on a mock delegate.
    func parsePacket(_ bytes: [UInt8]) {
        guard !bytes.isEmpty else { return }
        let moveCount = Int(bytes[0])
        guard bytes.count >= 1 + moveCount * 6 else { return }

        var wcaIndices: [Int] = []
        for i in 0..<moveCount {
            let offset = 1 + i * 6
            let face = Int(bytes[offset + 4])
            guard face >= 0 && face < 6 else { continue }
            let dir = Int((Double(bytes[offset + 5]) / 36.0).rounded())

            let prevRot = faceStatus[face]
            let curRot = prevRot + dir
            faceStatus[face] = ((curRot % 9) + 9) % 9

            let axis = Self.faceToAxis[face]
            let pow: Int
            if prevRot >= 5 && curRot <= 4 {
                pow = 1 // crossing downward through the boundary = CCW
            } else if prevRot <= 4 && curRot >= 5 {
                pow = 0 // crossing upward = CW
            } else {
                continue // no boundary crossing this update — not a completed quarter turn yet
            }
            wcaIndices.append(WCAAxis.wcaIndex(axis: axis, pow: pow))
        }
        if !wcaIndices.isEmpty {
            delegate?.driver(self, didDecodeMoves: wcaIndices)
        }
    }

    func clear() {
        peripheral = nil
        turnCharacteristic = nil
        faceStatus = Array(repeating: 0, count: 6)
    }
}
