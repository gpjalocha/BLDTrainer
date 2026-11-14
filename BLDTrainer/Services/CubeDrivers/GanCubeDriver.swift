import CoreBluetooth
import Foundation

/// Driver for GAN smart cubes (GAN/MG/AiCube BLE names), covering the three protocol
/// generations GAN currently ships ("v2", "v3", "v4" — named after cstimer's internal
/// versioning, not GAN's own marketing). The generation is auto-detected from which BLE
/// service UUID the peripheral advertises, exactly like cstimer's `gancube.js`.
///
/// Unlike Moyu, GAN's AES key is derived from the cube's *real* Bluetooth MAC address, which
/// iOS does not expose to apps. We attempt to recover it from BLE manufacturer-data advertising
/// (works only for cubes "bound" to a GAN account) and otherwise ask the user to type it in once
/// (see `CubeDriverDelegate.driverNeedsManualMAC`); `BluetoothManager` persists it afterwards.
///
/// Known limitation: v3/v4 cubes report only the single newest move per packet (no redundant
/// history slots like Moyu/v2), so a dropped BLE notification permanently loses that move until
/// the user resets. GAN's own firmware supports a move-history re-request to recover from this,
/// but it isn't implemented here yet.
final class GanCubeDriver: CubeDriver {
    static let namePrefixes = ["GAN", "MG", "AiCube"]
    static var serviceUUIDs: [CBUUID] { [serviceUUIDv2, serviceUUIDv3, serviceUUIDv4] }
    let supportsGyro = false
    let usesManualMAC = true
    weak var delegate: CubeDriverDelegate?

    private enum Generation {
        case v2, v3, v4
    }

    private static let serviceUUIDv2 = CBUUID(string: "6e400001-b5a3-f393-e0a9-e50e24dc4179")
    private static let readUUIDv2    = CBUUID(string: "28be4cb6-cd67-11e9-a32f-2a2ae2dbcce4")
    private static let writeUUIDv2   = CBUUID(string: "28be4a4a-cd67-11e9-a32f-2a2ae2dbcce4")

    private static let serviceUUIDv3 = CBUUID(string: "8653000a-43e6-47b7-9cb0-5fc21d4ae340")
    private static let readUUIDv3    = CBUUID(string: "8653000b-43e6-47b7-9cb0-5fc21d4ae340")
    private static let writeUUIDv3   = CBUUID(string: "8653000c-43e6-47b7-9cb0-5fc21d4ae340")

    private static let serviceUUIDv4 = CBUUID(string: "00000010-0000-fff7-fff6-fff5fff4fff0")
    private static let readUUIDv4    = CBUUID(string: "0000fff6-0000-1000-8000-00805f9b34fb")
    private static let writeUUIDv4   = CBUUID(string: "0000fff5-0000-1000-8000-00805f9b34fb")

    // Base key/IV (LZString-decompressed from cstimer's gancube.js KEYS[2]/[3]), shared by v2/v3/v4
    // for non-AiCube devices.
    private static let baseKey: [UInt8] = [1,2,66,40,49,145,22,7,32,5,24,84,66,17,18,83]
    private static let baseIV:  [UInt8] = [17,3,50,40,33,1,118,39,32,149,120,20,50,18,2,67]
    // AiCube variant uses KEYS[4]/[5] instead.
    private static let aiCubeKey: [UInt8] = [5,18,2,69,2,1,41,86,18,120,18,118,129,1,8,3]
    private static let aiCubeIV:  [UInt8] = [1,68,40,6,134,33,34,40,81,5,8,49,130,2,33,6]

    private var deviceName: String?
    private var isAiCube = false
    private var manualMACPending = false
    private var advertisedMAC: String?
    private var storedMAC: String?

    private var generation: Generation?
    private weak var peripheral: CBPeripheral?
    private var readCharacteristic: CBCharacteristic?
    private var writeCharacteristic: CBCharacteristic?

    private var aesKey: [UInt8] = []
    private var aesIV: [UInt8] = []
    private var keyInitialized = false

    private var prevMoveCnt: Int = -1
    // v2 only: local mirror of the hardware's 7-slot rolling buffer (wcaIndex per slot, newest first).
    private var localHwBuffer: [Int] = Array(repeating: -1, count: 7)

    init() {}

    func setDeviceName(_ name: String) {
        deviceName = name
        isAiCube = name.hasPrefix("AiCube")
    }

    func setAdvertisementManufacturerData(_ data: Data?) {
        // Same layout as Moyu's, hence the shared parser: the MAC reversed in the blob's trailing
        // six bytes, mirroring cstimer's getManufacturerDataBytes()/init(). Unlike Moyu this driver
        // never trusts the result on its own — see `driverNeedsManualMAC` below — because GAN has no
        // oracle that could prove it, and on iOS the blob is a concatenation of every
        // manufacturer-data structure in the advertisement rather than just this cube's.
        guard let data, let mac = AESHelper.macFromManufacturerData(data) else { return }
        advertisedMAC = mac
    }

    func setStoredMAC(_ mac: String?) {
        storedMAC = mac
    }

    func provideManualMAC(_ mac: String) {
        manualMACPending = false
        initKey(fromMAC: mac)
        guard keyInitialized, let peripheral, let writeCharacteristic else { return }
        sendInitRequests(peripheral: peripheral, writeChar: writeCharacteristic)
    }

    private func initKey(fromMAC mac: String) {
        guard let macBytes = AESHelper.parseMAC(mac) else {
            delegate?.driver(self, log: "⚠️ GAN: could not parse MAC '\(mac)'")
            return
        }
        let baseKey = isAiCube ? Self.aiCubeKey : Self.baseKey
        let baseIV  = isAiCube ? Self.aiCubeIV  : Self.baseIV
        var key = baseKey
        var iv = baseIV
        for i in 0..<6 {
            // Full-precision addition before %255 — see AESHelper.deriveKeyAndIV for why 8-bit
            // wraparound addition (&+) here would silently diverge from the JS reference.
            key[i] = UInt8((Int(key[i]) + Int(macBytes[5 - i])) % 255)
            iv[i]  = UInt8((Int(iv[i])  + Int(macBytes[5 - i])) % 255)
        }
        aesKey = key
        aesIV = iv
        keyInitialized = true
        delegate?.driver(self, log: "GAN: AES key initialised from MAC \(mac)")
    }

    // MARK: - Connection setup

    func didDiscoverServices(_ services: [CBService], peripheral: CBPeripheral) {
        self.peripheral = peripheral
        if let service = services.first(where: { $0.uuid == Self.serviceUUIDv2 }) {
            generation = .v2
            peripheral.discoverCharacteristics([Self.readUUIDv2, Self.writeUUIDv2], for: service)
        } else if let service = services.first(where: { $0.uuid == Self.serviceUUIDv3 }) {
            generation = .v3
            peripheral.discoverCharacteristics([Self.readUUIDv3, Self.writeUUIDv3], for: service)
        } else if let service = services.first(where: { $0.uuid == Self.serviceUUIDv4 }) {
            generation = .v4
            peripheral.discoverCharacteristics([Self.readUUIDv4, Self.writeUUIDv4], for: service)
        } else {
            delegate?.driver(self, log: "⚠️ GAN: no recognised data service found")
        }
    }

    func didDiscoverCharacteristics(_ characteristics: [CBCharacteristic], for service: CBService, peripheral: CBPeripheral) {
        guard let generation else { return }
        let readUUID: CBUUID
        let writeUUID: CBUUID
        switch generation {
        case .v2: readUUID = Self.readUUIDv2; writeUUID = Self.writeUUIDv2
        case .v3: readUUID = Self.readUUIDv3; writeUUID = Self.writeUUIDv3
        case .v4: readUUID = Self.readUUIDv4; writeUUID = Self.writeUUIDv4
        }
        for char in characteristics {
            if char.uuid == readUUID  { readCharacteristic  = char }
            if char.uuid == writeUUID { writeCharacteristic = char }
        }
        guard let rc = readCharacteristic else {
            delegate?.driver(self, log: "⚠️ GAN: read characteristic not found")
            return
        }
        peripheral.setNotifyValue(true, for: rc)
        delegate?.driver(self, log: "GAN: subscribed to notifications (\(generation))")

        // Only a MAC the user has previously confirmed (persisted after manual entry) is trusted
        // automatically. `advertisedMAC` is just a best-effort guess offered as a prefill — see
        // CubeDriverDelegate.driverNeedsManualMAC doc comment for why it can't be trusted blindly.
        if let mac = storedMAC {
            initKey(fromMAC: mac)
        } else {
            manualMACPending = true
            delegate?.driverNeedsManualMAC(self, suggested: advertisedMAC)
        }

        guard keyInitialized, let wc = writeCharacteristic else { return }
        sendInitRequests(peripheral: peripheral, writeChar: wc)
    }

    private func sendInitRequests(peripheral: CBPeripheral, writeChar: CBCharacteristic) {
        guard let generation else { return }
        switch generation {
        case .v2:
            send(simpleRequest(opcode: 5), to: peripheral, writeChar: writeChar)   // hardware info
            send(simpleRequest(opcode: 4), to: peripheral, writeChar: writeChar)   // facelets (baseline)
            send(simpleRequest(opcode: 9), to: peripheral, writeChar: writeChar)   // battery
        case .v3:
            send(v3Request(opcode: 4), to: peripheral, writeChar: writeChar)       // hardware info
            send(v3Request(opcode: 1), to: peripheral, writeChar: writeChar)       // facelets (baseline)
            send(v3Request(opcode: 7), to: peripheral, writeChar: writeChar)       // battery
        case .v4:
            var facelets = [UInt8](repeating: 0, count: 20)
            facelets[0] = 0xDD; facelets[1] = 0x04; facelets[3] = 0xED
            send(facelets, to: peripheral, writeChar: writeChar)
            var battery = [UInt8](repeating: 0, count: 20)
            battery[0] = 0xDD; battery[1] = 0x04; battery[3] = 0xEF
            send(battery, to: peripheral, writeChar: writeChar)
        }
    }

    private func simpleRequest(opcode: UInt8) -> [UInt8] {
        var req = [UInt8](repeating: 0, count: 20)
        req[0] = opcode
        return req
    }

    private func v3Request(opcode: UInt8) -> [UInt8] {
        var req = [UInt8](repeating: 0, count: 16)
        req[0] = 0x68
        req[1] = opcode
        return req
    }

    private func send(_ req: [UInt8], to peripheral: CBPeripheral, writeChar: CBCharacteristic) {
        guard let encrypted = AESHelper.encrypt(req, key: aesKey, iv: aesIV) else { return }
        peripheral.writeValue(Data(encrypted), for: writeChar, type: .withResponse)
    }

    func requestBattery() {
        guard keyInitialized, let p = peripheral, let wc = writeCharacteristic, let generation else { return }
        switch generation {
        case .v2: send(simpleRequest(opcode: 9), to: p, writeChar: wc)
        case .v3: send(v3Request(opcode: 7), to: p, writeChar: wc)
        case .v4:
            var battery = [UInt8](repeating: 0, count: 20)
            battery[0] = 0xDD; battery[1] = 0x04; battery[3] = 0xEF
            send(battery, to: p, writeChar: wc)
        }
    }

    func setGyroscopeEnabled(_ enabled: Bool) {
        // GAN gyroscope control isn't exposed in this app; supportsGyro == false.
    }

    // MARK: - Packet parsing

    func didUpdateValue(_ data: Data, for characteristic: CBCharacteristic, peripheral: CBPeripheral) {
        guard characteristic.uuid == readCharacteristic?.uuid else { return }
        parsePacket([UInt8](data))
    }

    /// Decrypts and dispatches one raw (still-encrypted) on-the-wire packet, with no CoreBluetooth
    /// dependency. Needs a real key (`configureForTesting`, below) — use this for true end-to-end
    /// tests against bytes captured by a BLE sniffer.
    func parsePacket(_ rawBytes: [UInt8]) {
        guard keyInitialized else { return } // mirrors cstimer: ignore notifications until key is ready
        guard let decrypted = AESHelper.decrypt(rawBytes, key: aesKey, iv: aesIV) else {
            delegate?.driver(self, log: "⚠️ GAN: decryption failed")
            return
        }
        // Verbose-gated — this is a per-packet path (see `CubeDriverDelegate.verboseLogging`).
        if delegate?.verboseLogging == true {
            let gen = generation.map { String(describing: $0) } ?? "?"
            delegate?.driver(self, log: "GAN[\(gen)] raw: \(HexDump.string(decrypted))")
        }
        dispatchDecryptedPacket(decrypted)
    }

    /// Dispatches one already-decrypted/plaintext packet — the easier entry point for tests,
    /// since this needs no key/MAC at all (only `generation`, via `configureForTesting`). Matches
    /// exactly what the app's Debug Log shows in its "GAN[v2/v3/v4] raw: <hex>" lines.
    func dispatchDecryptedPacket(_ decrypted: [UInt8]) {
        switch generation {
        case .v2: parseV2(decrypted)
        case .v3: parseV3v4(decrypted, isV4: false)
        case .v4: parseV3v4(decrypted, isV4: true)
        case nil: break
        }
    }

    /// V2 packets are bit-packed (not byte-aligned), so we use the same MSB-first bit-extraction
    /// helper as the Moyu driver (`extractBits`, mirroring cstimer's binary-string approach).
    private func parseV2(_ bytes: [UInt8]) {
        let mode = bytes.extractBits(start: 0, count: 4)
        switch mode {
        case 2: // cube move
            let moveCnt = bytes.extractBits(start: 4, count: 8)
            guard prevMoveCnt != -1 else {
                prevMoveCnt = moveCnt
                delegate?.driver(self, log: "GAN v2: first move packet, baseline moveCnt=\(moveCnt)")
                return
            }
            guard moveCnt != prevMoveCnt else { return }

            var hwBuffer: [Int] = Array(repeating: -1, count: 7)
            var invalid = false
            for i in 0..<7 {
                let m = bytes.extractBits(start: 12 + i * 5, count: 5)
                if m >= 12 {
                    invalid = true
                } else {
                    let axis = m >> 1
                    let pow = m & 1
                    hwBuffer[i] = WCAAxis.wcaIndex(axis: axis, pow: pow)
                }
            }
            if invalid {
                delegate?.driver(self, log: "⚠️ GAN v2: invalid move slot, packet skipped")
                localHwBuffer = hwBuffer
                prevMoveCnt = moveCnt
                return
            }

            let moveDiff = (moveCnt - prevMoveCnt) & 0xFF
            if moveDiff > 7 {
                delegate?.driver(self, log: "⚠️ GAN v2: moveDiff=\(moveDiff) > 7, cannot recover all missed moves")
            }
            let movesToApply = min(moveDiff, 7)
            var wcaIndices: [Int] = []
            for i in stride(from: movesToApply - 1, through: 0, by: -1) {
                wcaIndices.append(hwBuffer[i])
            }
            if !wcaIndices.isEmpty {
                delegate?.driver(self, didDecodeMoves: wcaIndices)
            }
            localHwBuffer = hwBuffer
            prevMoveCnt = moveCnt
        case 4: // cube state (baseline only — we don't decode facelets, see class doc)
            if prevMoveCnt == -1 {
                prevMoveCnt = bytes.extractBits(start: 4, count: 8)
                delegate?.driver(self, log: "GAN v2: baseline moveCnt=\(prevMoveCnt) from state event")
            }
        case 9: // battery
            let level = bytes.extractBits(start: 8, count: 8)
            delegate?.driver(self, didUpdateBattery: level)
        default:
            break
        }
    }

    /// V3/v4 packets are byte-aligned (magic + mode + len header, then byte-aligned fields), so we
    /// index the decrypted byte array directly instead of using bit-level extraction.
    private func parseV3v4(_ bytes: [UInt8], isV4: Bool) {
        guard bytes.count > 9 else { return }
        let magic = isV4 ? nil : bytes[0] // v4 has no magic byte
        let mode = isV4 ? bytes[0] : bytes[1]
        if !isV4, magic != 0x55 { return }

        let moveMode: UInt8 = 1
        let stateMode: UInt8 = isV4 ? 0xED : 2
        let batteryMode: UInt8 = isV4 ? 0xEF : 16

        switch mode {
        case moveMode:
            // byte layout after header: ts(4 bytes LE) , moveCnt(2 bytes LE), pow+axis (1 byte)
            let base = isV4 ? 2 : 3
            guard bytes.count >= base + 7 else { return }
            let moveCnt = Int(bytes[base + 4]) | Int(bytes[base + 5]) << 8
            guard prevMoveCnt != -1 else {
                prevMoveCnt = moveCnt
                delegate?.driver(self, log: "GAN \(isV4 ? "v4" : "v3"): first move packet, baseline moveCnt=\(moveCnt)")
                return
            }
            guard moveCnt != prevMoveCnt else { return }
            let moveDiff = (moveCnt - prevMoveCnt) & 0xFF
            if moveDiff > 1 {
                delegate?.driver(self, log: "⚠️ GAN \(isV4 ? "v4" : "v3"): missed \(moveDiff - 1) move(s) — no recovery for this generation")
            }
            let powAxisByte = bytes[base + 6]
            let pow = Int((powAxisByte >> 6) & 0x3) & 1
            let axisRaw = Int(powAxisByte & 0x3F)
            guard let axis = [2, 32, 8, 1, 16, 4].firstIndex(of: axisRaw) else {
                delegate?.driver(self, log: "⚠️ GAN: invalid axis in move packet")
                prevMoveCnt = moveCnt
                return
            }
            let wcaIndex = WCAAxis.wcaIndex(axis: axis, pow: pow)
            delegate?.driver(self, didDecodeMoves: [wcaIndex])
            prevMoveCnt = moveCnt
        case stateMode:
            if prevMoveCnt == -1 {
                let base = isV4 ? 2 : 3
                guard bytes.count >= base + 2 else { return }
                prevMoveCnt = Int(bytes[base]) | Int(bytes[base + 1]) << 8
                delegate?.driver(self, log: "GAN \(isV4 ? "v4" : "v3"): baseline moveCnt=\(prevMoveCnt) from state event")
            }
        case batteryMode:
            // v3's battery byte sits at a fixed offset; v4's position depends on the `len`
            // field (byte[1]) per cstimer's `8 + len*8` bit offset.
            let base = isV4 ? 1 + Int(bytes[1]) : 3
            guard bytes.count > base else { return }
            let level = Int(bytes[base])
            delegate?.driver(self, didUpdateBattery: level)
        default:
            break
        }
    }

    func clear() {
        peripheral = nil
        readCharacteristic = nil
        writeCharacteristic = nil
        keyInitialized = false
        prevMoveCnt = -1
        localHwBuffer = Array(repeating: -1, count: 7)
        manualMACPending = false
        advertisedMAC = nil
    }
}

#if DEBUG
/// Test-only setup that bypasses the normal CoreBluetooth discovery flow (which is how
/// `generation`/the AES key would normally get set) — lets integration tests configure a driver
/// instance directly, then feed it raw bytes via `parsePacket(_:)` and assert on a mock delegate.
extension GanCubeDriver {
    enum TestGeneration {
        case v2, v3, v4
    }

    /// `mac` is only needed if you'll call `parsePacket` (full decrypt+dispatch pipeline) — leave
    /// it nil to test `dispatchDecryptedPacket` with already-plaintext bytes, e.g. copied from the
    /// app's Debug Log.
    func configureForTesting(generation testGeneration: TestGeneration, mac: String? = nil, isAiCube: Bool = false) {
        self.isAiCube = isAiCube
        switch testGeneration {
        case .v2: self.generation = .v2
        case .v3: self.generation = .v3
        case .v4: self.generation = .v4
        }
        if let mac { initKey(fromMAC: mac) }
    }
}
#endif
