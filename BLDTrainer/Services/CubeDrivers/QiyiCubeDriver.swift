import CoreBluetooth
import Foundation

/// Driver for Qiyi / Moyu Tornado V4 cubes ("QY-QYSC"/"XMD-TornadoV4-i" BLE names). Ported from
/// cstimer's `qiyicube.js`.
///
/// Distinct from every other driver here in two ways:
/// - AES-128 **ECB** with a single hardcoded key (no per-device MAC-derived key at all) — every
///   16-byte block is encrypted/decrypted independently, no IV/chaining.
/// - Messages are framed with a length byte + CRC16/MODBUS trailer, and the cube expects an ACK
///   write back for every message it sends (`sendMessage(msg.slice(2,7))` in the reference) or it
///   will stop pushing updates — this is the "write command" needed to keep the stream alive.
///
/// Its MAC (needed only inside the handshake payload, not for the encryption key) can usually be
/// derived directly from the device name (`CC:A3:00:00:XXYY` where XXYY is embedded in the BLE
/// name) — much more reliable than GAN's BLE-advertisement guess, so this is trusted automatically
/// like Moyu's name-embedded scheme; manual entry is only a fallback if the name doesn't match.
final class QiyiCubeDriver: CubeDriver {
    static let namePrefixes = ["QY-QYSC", "XMD-TornadoV4-i"]
    static var serviceUUIDs: [CBUUID] { [serviceUUID] }
    let supportsGyro = false
    let usesManualMAC = true
    weak var delegate: CubeDriverDelegate?

    private static let serviceUUID = CBUUID(string: "0000fff0-0000-1000-8000-00805f9b34fb")
    private static let charUUID    = CBUUID(string: "0000fff6-0000-1000-8000-00805f9b34fb")

    private static let aesKey: [UInt8] = [87, 177, 249, 171, 205, 90, 232, 167, 156, 185, 140, 231, 87, 140, 81, 8]

    // Raw move-code half-index (0-5) -> "URFDLB" axis, per cstimer's `[4,1,3,0,2,5]` lookup.
    private static let codeHalfToAxis: [Int] = [4, 1, 3, 0, 2, 5]

    private var deviceName: String?
    private var mac: String?
    private weak var peripheral: CBPeripheral?
    private var characteristic: CBCharacteristic?

    private var lastTs: Int = 0
    private var batteryLevel: Int = -1

    init() {}

    func setDeviceName(_ name: String) {
        deviceName = name
        mac = Self.defaultMAC(forDeviceName: name)
    }

    func setAdvertisementManufacturerData(_ data: Data?) {}

    func setStoredMAC(_ storedMAC: String?) {
        if mac == nil { mac = storedMAC }
    }

    func provideManualMAC(_ enteredMAC: String) {
        mac = enteredMAC
        guard let p = peripheral, let c = characteristic else { return }
        sendHello(mac: enteredMAC, peripheral: p, characteristic: c)
    }

    /// `^(QY-QYSC|XMD-TornadoV4-i)-.-[0-9A-F]{4}$` in cstimer — the last 4 hex chars of the name
    /// encode the device-specific MAC suffix; the rest of the MAC is a fixed Qiyi OUI-style prefix.
    private static func defaultMAC(forDeviceName name: String) -> String? {
        guard name.range(of: "^(QY-QYSC|XMD-TornadoV4-i)-.-[0-9A-F]{4}$", options: .regularExpression) != nil,
              name.count >= 4 else { return nil }
        let suffix = String(name.suffix(4))
        let b1 = suffix.prefix(2)
        let b2 = suffix.suffix(2)
        return "CC:A3:00:00:\(b1):\(b2)"
    }

    // MARK: - Connection setup

    func didDiscoverServices(_ services: [CBService], peripheral: CBPeripheral) {
        self.peripheral = peripheral
        guard let service = services.first(where: { $0.uuid == Self.serviceUUID }) else {
            delegate?.driver(self, log: "⚠️ Qiyi: data service not found")
            return
        }
        peripheral.discoverCharacteristics([Self.charUUID], for: service)
    }

    func didDiscoverCharacteristics(_ characteristics: [CBCharacteristic], for service: CBService, peripheral: CBPeripheral) {
        guard let c = characteristics.first(where: { $0.uuid == Self.charUUID }) else {
            delegate?.driver(self, log: "⚠️ Qiyi: characteristic not found")
            return
        }
        characteristic = c
        peripheral.setNotifyValue(true, for: c)
        delegate?.driver(self, log: "Qiyi: subscribed to notifications")

        if let mac {
            sendHello(mac: mac, peripheral: peripheral, characteristic: c)
        } else {
            delegate?.driverNeedsManualMAC(self, suggested: nil)
        }
    }

    func requestBattery() {
        // No dedicated battery request — it's embedded in every state/hello packet already.
    }

    func setGyroscopeEnabled(_ enabled: Bool) {}

    // MARK: - Framing / crypto

    private static func crc16Modbus(_ data: [UInt8]) -> Int {
        var crc = 0xFFFF
        for byte in data {
            crc ^= Int(byte)
            for _ in 0..<8 {
                crc = (crc & 0x1) != 0 ? (crc >> 1) ^ 0xa001 : crc >> 1
            }
        }
        return crc & 0xFFFF
    }

    private func encryptECB(_ blockData: [UInt8]) -> [UInt8]? {
        var result: [UInt8] = []
        var i = 0
        while i < blockData.count {
            guard let block = AESHelper.aesEncryptBlock(Array(blockData[i..<i+16]), key: Self.aesKey) else { return nil }
            result.append(contentsOf: block)
            i += 16
        }
        return result
    }

    private func decryptECB(_ blockData: [UInt8]) -> [UInt8]? {
        var result: [UInt8] = []
        var i = 0
        while i + 16 <= blockData.count {
            guard let block = AESHelper.aesDecryptBlock(Array(blockData[i..<i+16]), key: Self.aesKey) else { return nil }
            result.append(contentsOf: block)
            i += 16
        }
        return result
    }

    private func sendMessage(_ content: [UInt8], peripheral: CBPeripheral, characteristic: CBCharacteristic) {
        var msg: [UInt8] = [0xfe]
        msg.append(UInt8(4 + content.count)) // 1 (op) + content + 2 (crc) ... mirrors cstimer's length field
        msg.append(contentsOf: content)
        let crc = Self.crc16Modbus(msg)
        msg.append(UInt8(crc & 0xff))
        msg.append(UInt8(crc >> 8))
        let padding = (16 - msg.count % 16) % 16
        msg.append(contentsOf: Array(repeating: 0, count: padding))
        guard let encrypted = encryptECB(msg) else {
            delegate?.driver(self, log: "⚠️ Qiyi: encrypt failed")
            return
        }
        peripheral.writeValue(Data(encrypted), for: characteristic, type: .withResponse)
    }

    private func sendHello(mac: String, peripheral: CBPeripheral, characteristic: CBCharacteristic) {
        guard let macBytes = AESHelper.parseMAC(mac) else {
            delegate?.driver(self, log: "⚠️ Qiyi: could not parse MAC '\(mac)'")
            return
        }
        var content: [UInt8] = [0x00, 0x6b, 0x01, 0x00, 0x00, 0x22, 0x06, 0x00, 0x02, 0x08, 0x00]
        for i in stride(from: 5, through: 0, by: -1) {
            content.append(macBytes[i])
        }
        sendMessage(content, peripheral: peripheral, characteristic: characteristic)
        delegate?.driver(self, log: "Qiyi: sent hello with MAC \(mac)")
    }

    private func sendAck(opcode: UInt8, ts: [UInt8], peripheral: CBPeripheral, characteristic: CBCharacteristic) {
        // Mirrors cstimer's `sendMessage(msg.slice(2,7))` — echoes opcode + the message's own
        // 4-byte timestamp back to the cube. Without this the cube stops pushing updates.
        sendMessage([opcode] + ts, peripheral: peripheral, characteristic: characteristic)
    }

    // MARK: - Packet parsing

    func didUpdateValue(_ data: Data, for characteristic: CBCharacteristic, peripheral: CBPeripheral) {
        guard characteristic.uuid == Self.charUUID else { return }
        parsePacket([UInt8](data)) { [weak self] opcode, ts in
            self?.sendAck(opcode: opcode, ts: ts, peripheral: peripheral, characteristic: characteristic)
        }
    }

    /// Decrypts, CRC-checks, and dispatches one raw on-the-wire packet — no CoreBluetooth
    /// dependency, so integration tests can call this directly with captured/synthesized bytes
    /// and assert on a mock delegate. `sendAck` receives the (opcode, timestamp) the real cube
    /// would need ACKed back; tests can pass a no-op closure (the default) since there's no real
    /// peripheral to write to.
    func parsePacket(_ rawBytes: [UInt8], sendAck: (UInt8, [UInt8]) -> Void = { _, _ in }) {
        guard let decrypted = decryptECB(rawBytes) else {
            delegate?.driver(self, log: "⚠️ Qiyi: decrypt failed")
            return
        }
        guard decrypted.count > 1 else { return }
        let msg = Array(decrypted.prefix(Int(decrypted[1])))
        guard msg.count >= 3, Self.crc16Modbus(msg) == 0 else {
            delegate?.driver(self, log: "⚠️ Qiyi: CRC check failed")
            return
        }
        parseCubeData(msg, sendAck: sendAck)
    }

    private func parseCubeData(_ msg: [UInt8], sendAck: (UInt8, [UInt8]) -> Void) {
        guard msg.count > 6, msg[0] == 0xfe else { return }
        let opcode = msg[2]
        let ts = Array(msg[3...6])
        let tsValue = Int(ts[0]) << 24 | Int(ts[1]) << 16 | Int(ts[2]) << 8 | Int(ts[3])

        if opcode == 0x2 { // cube hello — initial state, no move history to process
            guard msg.count > 35 else { return }
            reportBatteryIfChanged(Int(msg[35]))
            sendAck(opcode, ts)
        } else if opcode == 0x3 { // state change — current move + up to 9 historical moves
            sendAck(opcode, ts)
            guard msg.count > 34 else { return }

            var todoMoves: [(code: Int, ts: Int)] = [(Int(msg[34]), tsValue)]
            while todoMoves.count < 10 {
                let off = 91 - 5 * todoMoves.count
                guard off >= 0, msg.count > off + 4 else { break }
                let hisTs = Int(msg[off]) << 24 | Int(msg[off + 1]) << 16 | Int(msg[off + 2]) << 8 | Int(msg[off + 3])
                let hisMv = Int(msg[off + 4])
                guard hisTs > lastTs else { break }
                todoMoves.append((hisMv, hisTs))
            }
            if todoMoves.count > 1 {
                delegate?.driver(self, log: "⚠️ Qiyi: recovered \(todoMoves.count - 1) missed move(s) from history")
            }

            var wcaIndices: [Int] = []
            for entry in todoMoves.reversed() { // oldest first
                let code = entry.code
                guard code >= 1 else { continue }
                let halfIndex = (code - 1) >> 1
                guard halfIndex >= 0 && halfIndex < Self.codeHalfToAxis.count else { continue }
                let axis = Self.codeHalfToAxis[halfIndex]
                let pow = code & 1
                wcaIndices.append(WCAAxis.wcaIndex(axis: axis, pow: pow))
            }
            if !wcaIndices.isEmpty {
                delegate?.driver(self, didDecodeMoves: wcaIndices)
            }

            if msg.count > 35 {
                reportBatteryIfChanged(Int(msg[35]))
            }
        }
        lastTs = tsValue
    }

    private func reportBatteryIfChanged(_ level: Int) {
        guard level != batteryLevel else { return }
        batteryLevel = level
        delegate?.driver(self, didUpdateBattery: level)
    }

    func clear() {
        peripheral = nil
        characteristic = nil
        lastTs = 0
        batteryLevel = -1
    }
}
