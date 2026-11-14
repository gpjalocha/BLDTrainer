import CoreBluetooth
import Foundation

/// Driver for GoCube / Rubik's Connected cubes. Ported from cstimer's `gocube.js` — the simplest
/// of the supported protocols: no encryption, and each BLE notification already carries exactly
/// one fully-resolved move (no move-counter/redundancy scheme to reconcile, unlike Moyu/GAN).
final class GoCubeDriver: CubeDriver {
    static let namePrefixes = ["GoCube", "Rubiks"]
    static var serviceUUIDs: [CBUUID] { [serviceUUID] }
    let supportsGyro = false
    let usesManualMAC = false
    weak var delegate: CubeDriverDelegate?

    private static let serviceUUID = CBUUID(string: "6e400001-b5a3-f393-e0a9-e50e24dcca9e")
    private static let writeUUID   = CBUUID(string: "6e400002-b5a3-f393-e0a9-e50e24dcca9e")
    private static let readUUID    = CBUUID(string: "6e400003-b5a3-f393-e0a9-e50e24dcca9e")

    private static let opcodeBattery: UInt8 = 50
    private static let opcodeState: UInt8 = 51

    // GoCube's own hardware axis order differs from "URFDLB"; this maps it to that canonical
    // order before going through WCAAxis.wcaIndex (see cstimer's `axisPerm`).
    private static let axisPerm: [Int] = [5, 2, 0, 3, 1, 4]

    private weak var peripheral: CBPeripheral?
    private var writeCharacteristic: CBCharacteristic?
    private var readCharacteristic: CBCharacteristic?

    init() {}

    func setDeviceName(_ name: String) {}
    func setAdvertisementManufacturerData(_ data: Data?) {}
    func setStoredMAC(_ mac: String?) {}
    func provideManualMAC(_ mac: String) {}

    func didDiscoverServices(_ services: [CBService], peripheral: CBPeripheral) {
        self.peripheral = peripheral
        guard let service = services.first(where: { $0.uuid == Self.serviceUUID }) else {
            delegate?.driver(self, log: "⚠️ GoCube: data service not found")
            return
        }
        peripheral.discoverCharacteristics([Self.writeUUID, Self.readUUID], for: service)
    }

    func didDiscoverCharacteristics(_ characteristics: [CBCharacteristic], for service: CBService, peripheral: CBPeripheral) {
        for char in characteristics {
            if char.uuid == Self.writeUUID { writeCharacteristic = char }
            if char.uuid == Self.readUUID  { readCharacteristic  = char }
        }
        guard let rc = readCharacteristic else {
            delegate?.driver(self, log: "⚠️ GoCube: read characteristic not found")
            return
        }
        peripheral.setNotifyValue(true, for: rc)
        delegate?.driver(self, log: "GoCube: subscribed to notifications")
        // Mirrors cstimer's init(): request a full state sync once at connect time.
        send([Self.opcodeState], to: peripheral)
    }

    func requestBattery() {
        guard let p = peripheral else { return }
        send([Self.opcodeBattery], to: p)
    }

    private func send(_ bytes: [UInt8], to peripheral: CBPeripheral) {
        guard let wc = writeCharacteristic else { return }
        peripheral.writeValue(Data(bytes), for: wc, type: .withResponse)
    }

    func setGyroscopeEnabled(_ enabled: Bool) {}

    func didUpdateValue(_ data: Data, for characteristic: CBCharacteristic, peripheral: CBPeripheral) {
        guard characteristic.uuid == Self.readUUID else { return }
        parsePacket([UInt8](data))
    }

    /// Decodes one raw on-the-wire frame — no CoreBluetooth dependency, so integration tests can
    /// call this directly with captured/synthesized bytes and assert on a mock delegate.
    func parsePacket(_ bytes: [UInt8]) {
        guard bytes.count >= 6,
              bytes[0] == 0x2a,
              bytes[bytes.count - 2] == 0x0d,
              bytes[bytes.count - 1] == 0x0a else { return }

        let msgType = bytes[2]
        let msgLen = bytes.count - 6 // header (3 bytes) + checksum (1 byte) + trailer (2 bytes)

        switch msgType {
        case 1: // move — each pair of payload bytes is one move (rawAxis<<1|dir byte, then a second byte unused here)
            var wcaIndices: [Int] = []
            var i = 0
            while i < msgLen {
                let raw = Int(bytes[3 + i])
                i += 2
                // cstimer indexes axisPerm unchecked (a bad byte just yields `undefined` in JS);
                // in Swift the same read on a corrupt/unknown frame would trap, so drop it.
                let code = raw >> 1
                guard code < Self.axisPerm.count else {
                    delegate?.driver(self, log: "⚠️ GoCube: move byte 0x\(String(raw, radix: 16)) out of range, skipped")
                    continue
                }
                wcaIndices.append(WCAAxis.wcaIndex(axis: Self.axisPerm[code], pow: raw & 1))
            }
            if !wcaIndices.isEmpty {
                delegate?.driver(self, didDecodeMoves: wcaIndices)
            }
        case 5: // battery level
            guard bytes.count > 3 else { return }
            delegate?.driver(self, didUpdateBattery: Int(bytes[3]))
        default:
            break
        }
    }

    func clear() {
        peripheral = nil
        writeCharacteristic = nil
        readCharacteristic = nil
    }
}
