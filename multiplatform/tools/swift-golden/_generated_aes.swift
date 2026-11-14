import Foundation
import CryptoKit
import CommonCrypto

/// Ports the AES-128 ECB block decrypt/encrypt used by the Moyu cube protocol.
/// The cube uses a custom scheme: decrypt last 16 bytes XOR'd with IV, then first 16 bytes XOR'd with IV.
struct AESHelper {

    // MARK: - Key / IV derivation

    /// Compressed base keys from the JS source (LZString-decompressed JSON arrays).
    /// These are the raw key/iv seed arrays before MAC-based modification.
    static let baseKey: [UInt8] = [
        0x15, 0x77, 0x3a, 0x5c, 0x67, 0x0e, 0x2d, 0x1f,
        0x17, 0x67, 0x2a, 0x13, 0x9b, 0x67, 0x52, 0x57
    ]
    static let baseIV: [UInt8] = [
        0x11, 0x23, 0x26, 0x25, 0x86, 0x2a, 0x2c, 0x3b,
        0x55, 0x06, 0x7f, 0x31, 0x7e, 0x67, 0x21, 0x57
    ]

    /// Derives key and IV from the 6-byte MAC value array (same logic as JS getKeyAndIv).
    /// - Parameter macBytes: 6 bytes parsed from the MAC address string
    static func deriveKeyAndIV(macBytes: [UInt8]) -> (key: [UInt8], iv: [UInt8]) {
        var key = baseKey
        var iv = baseIV
        for i in 0..<6 {
            // Must add in full precision before the %255 — JS numbers don't wrap at 8 bits, so
            // using UInt8 wraparound addition (&+) here would silently diverge from the reference
            // (e.g. (200+100)%255 = 45 in JS, but ((200+100) mod 256)%255 = 44 with 8-bit wraparound).
            key[i] = UInt8((Int(key[i]) + Int(macBytes[5 - i])) % 255)
            iv[i]  = UInt8((Int(iv[i])  + Int(macBytes[5 - i])) % 255)
        }
        return (key, iv)
    }

    // MARK: - MAC parsing

    /// Parse a MAC string like "cf:30:16:02:1f:b0" into 6 bytes.
    ///
    /// Accepts the forms a user actually has to hand — `:` or `-` separated, or 12 bare hex digits,
    /// any case — because the manual-entry field is filled by copying from a BLE scanner app or a
    /// cube's own app, and those disagree on formatting.
    static func parseMAC(_ mac: String) -> [UInt8]? {
        let digits = mac.filter { $0.isHexDigit }
        guard digits.count == 12,
              digits.count == mac.filter({ !":-. ".contains($0) }).count else { return nil }
        var bytes: [UInt8] = []
        var index = digits.startIndex
        while index < digits.endIndex {
            let next = digits.index(index, offsetBy: 2)
            guard let byte = UInt8(digits[index..<next], radix: 16) else { return nil }
            bytes.append(byte)
            index = next
        }
        return bytes
    }

    /// The canonical `aa:bb:cc:dd:ee:ff` spelling of any accepted MAC form, or nil if it isn't one.
    /// Manual entry goes through this before being stored, so what's persisted and logged is always
    /// comparable with the MACs derived from a device name.
    static func normalizedMAC(_ mac: String) -> String? {
        guard let bytes = parseMAC(mac) else { return nil }
        return bytes.map { String(format: "%02x", $0) }.joined(separator: ":")
    }

    /// The first four MAC bytes are NOT known — they are an assumption verified against exactly one
    /// cube (the author's). cstimer's `moyu32cube.js` uses `CF:30:16:00` for the same name pattern,
    /// and a beta tester's cube (same model as the author's) turned out to match neither: it
    /// connected, decoded everything to noise and reported no moves until its real MAC was typed in.
    ///
    /// So the name-derived MAC is a **last resort**, not the primary route. cstimer reads the real
    /// MAC out of the advertisement's manufacturer data (`macFromManufacturerData`) and only falls
    /// back to `CF:30:16:00:XXYY` as the *prefill for its manual-entry prompt* — it never uses a
    /// guessed prefix as a key silently. `MoyuCubeDriver` orders its candidates the same way.
    static let moyuMACPrefix = "cf:30:16:00"

    /// Every 4-byte prefix `MoyuCubeDriver` will fall back to when neither the advertisement nor the
    /// user supplied a MAC, best guess first.
    ///
    /// Deliberately short. Trying a candidate on the READ side is free (one packet decrypt, 0.71 µs
    /// measured `-O`) — but this hardware does not stream until a handshake it can *decrypt* arrives,
    /// so a candidate only really gets tested by encrypting the handshake with it, and every wrong
    /// one puts an arbitrary opcode on a cube reported to be brickable. Both budgets — that one and
    /// the confirmation oracle's false-positive rate — scale with the candidate count, so widen this
    /// list only with a reason, and never into a sweep of all 256 fourth bytes.
    static let moyuMACPrefixCandidates = ["cf:30:16:01", "cf:30:16:00", "cf:30:16:02"]

    #if DEBUG
    /// Test hook: replaces `moyuMACPrefix` so the unconfirmed-key path can be exercised against a
    /// cube that otherwise connects fine — set it to e.g. "cf:30:16:00" before connecting. The
    /// driver must then send NOTHING to the cube; that is the property worth testing, since a
    /// garbage write is decrypted by the cube into an arbitrary opcode.
    static var debugMACPrefixOverride: String?
    #endif

    private static var activeMoyuMACPrefix: String {
        #if DEBUG
        return debugMACPrefixOverride ?? moyuMACPrefix
        #else
        return moyuMACPrefix
        #endif
    }

    /// The last two MAC bytes, which the device name *does* carry: "WCU_MY32_1FB0" → "1f:b0".
    ///
    /// The four hex digits are validated as hex (cstimer matches `^WCU_MY32_[0-9A-F]{4}$`): a name
    /// that merely starts right would otherwise yield a MAC ending in something that isn't a byte,
    /// which `parseMAC` then rejects further down as an unexplained "MAC parse failed".
    private static func moyuMACSuffix(fromDeviceName name: String) -> String? {
        // Name format: WCU_MY32_XXYY  where XXYY are hex digits
        let prefix = "WCU_MY32_"
        guard name.hasPrefix(prefix) else { return nil }
        let suffix = name.dropFirst(prefix.count)
        guard suffix.count == 4, suffix.allSatisfy(\.isHexDigit) else { return nil }
        return "\(suffix.prefix(2).lowercased()):\(suffix.suffix(2).lowercased())"
    }

    /// The MAC a cube advertises in its BLE manufacturer-specific data, if the blob is shaped like
    /// one: the trailing 6 bytes, little-endian, i.e. reversed for display.
    ///
    /// Shared by GAN and Moyu because it is the same layout in both protocols (cstimer's
    /// `gancube.js` and `moyu32cube.js` read it identically). `data` is CoreBluetooth's raw blob,
    /// which still carries the 2-byte company identifier — Web Bluetooth strips that into the map
    /// key, so cstimer's length check is against the payload alone and this one adds the 2 back.
    ///
    /// Best-effort by nature: iOS concatenates every manufacturer-data AD structure in an
    /// advertisement into one blob, so a cube that ships more than its own can produce a MAC-shaped
    /// read of the wrong bytes. Callers must treat the result as a candidate to be proven, never as
    /// a fact — which for Moyu is what the key-confirmation oracle is for.
    static func macFromManufacturerData(_ data: Data) -> String? {
        let bytes = [UInt8](data)
        guard bytes.count >= 8 else { return nil }   // 2-byte company id + at least the 6 MAC bytes
        let mac = (0..<6).map { bytes[bytes.count - 1 - $0] }
        return mac.map { String(format: "%02x", $0) }.joined(separator: ":")
    }

    /// Derive MAC from device name like "WCU_MY32_1FB0".
    /// Uses the hardcoded `moyuMACPrefix` + last 4 hex chars of device name as the final 2 bytes.
    static func macFromDeviceName(_ name: String) -> String? {
        guard let suffix = moyuMACSuffix(fromDeviceName: name) else { return nil }
        return "\(activeMoyuMACPrefix):\(suffix)"
    }

    /// Every MAC `MoyuCubeDriver` should try for this cube, in the order to try them: the active
    /// prefix (`macFromDeviceName`, i.e. the best guess or the DEBUG override) first, then the
    /// remaining `moyuMACPrefixCandidates`. Deduplicated, so the active prefix is never tried twice.
    static func moyuMACCandidates(forDeviceName name: String) -> [String] {
        guard let suffix = moyuMACSuffix(fromDeviceName: name) else { return [] }
        var macs = ["\(activeMoyuMACPrefix):\(suffix)"]
        for prefix in moyuMACPrefixCandidates {
            let mac = "\(prefix):\(suffix)"
            if !macs.contains(mac) { macs.append(mac) }
        }
        return macs
    }

    // MARK: - Packet decryption

    /// Decrypts a Moyu cube BLE packet.
    /// Mirrors the JS decrypt() function exactly.
    static func decrypt(_ data: [UInt8], key: [UInt8], iv: [UInt8]) -> [UInt8]? {
        guard data.count > 16 else { return nil }
        var value = data

        let offset = value.count - 16

        // Decrypt last 16 bytes, XOR with IV
        guard let endPlain = aesDecryptBlock(Array(value[offset..<offset+16]), key: key) else { return nil }
        for i in 0..<16 {
            value[offset + i] = endPlain[i] ^ iv[i]
        }

        // Decrypt first 16 bytes, XOR with IV
        guard let startPlain = aesDecryptBlock(Array(value[0..<16]), key: key) else { return nil }
        for i in 0..<16 {
            value[i] = startPlain[i] ^ iv[i]
        }

        return value
    }

    /// Encrypts a Moyu cube BLE packet (for sending requests).
    static func encrypt(_ data: [UInt8], key: [UInt8], iv: [UInt8]) -> [UInt8]? {
        guard data.count > 16 else { return nil }
        var result = data

        // XOR first 16 bytes with IV, then encrypt
        for i in 0..<16 {
            result[i] ^= iv[i]
        }
        guard let encFirst = aesEncryptBlock(Array(result[0..<16]), key: key) else { return nil }
        for i in 0..<16 {
            result[i] = encFirst[i]
        }

        // XOR last 16 bytes with IV, then encrypt
        let offset = result.count - 16
        for i in 0..<16 {
            result[offset + i] ^= iv[i]
        }
        guard let encLast = aesEncryptBlock(Array(result[offset..<offset+16]), key: key) else { return nil }
        for i in 0..<16 {
            result[offset + i] = encLast[i]
        }

        return result
    }

    // MARK: - AES-128 ECB block operations

    static func aesDecryptBlock(_ block: [UInt8], key: [UInt8]) -> [UInt8]? {
        return aesECBOperation(block, key: key, operation: CCOperation(kCCDecrypt))
    }

    static func aesEncryptBlock(_ block: [UInt8], key: [UInt8]) -> [UInt8]? {
        return aesECBOperation(block, key: key, operation: CCOperation(kCCEncrypt))
    }

    private static func aesECBOperation(_ data: [UInt8], key: [UInt8], operation: CCOperation) -> [UInt8]? {
        guard data.count == 16, key.count == 16 else { return nil }
        var output = [UInt8](repeating: 0, count: 16)
        var bytesProcessed = 0
        let status = CCCrypt(
            operation,
            CCAlgorithm(kCCAlgorithmAES),
            CCOptions(kCCOptionECBMode), // ECB, no padding
            key, kCCKeySizeAES128,
            nil,         // no IV for ECB
            data, 16,
            &output, 16,
            &bytesProcessed
        )
        guard status == kCCSuccess else { return nil }
        return output
    }
}

// MARK: - Bit extraction helper

extension Array where Element == UInt8 {
    /// Extract `count` bits starting at bit position `start` (MSB first).
    /// Mirrors the JS extractBits() function.
    func extractBits(start: Int, count: Int) -> Int {
        var result = 0
        for i in 0..<count {
            let bit = start + i
            result <<= 1
            let byteIndex = bit / 8
            let bitIndex  = 7 - (bit % 8)
            if byteIndex < self.count && (self[byteIndex] & (1 << bitIndex)) != 0 {
                result |= 1
            }
        }
        return result
    }
}

func hx(_ b: [UInt8]) -> String { b.map { String(format: "%02x", $0) }.joined() }

func setBits(_ bytes: inout [UInt8], _ start: Int, _ count: Int, _ value: Int) {
    for i in 0..<count {
        let bit = start + i
        let byteIndex = bit / 8, bitIndex = 7 - (bit % 8)
        guard byteIndex < bytes.count else { continue }
        if (value >> (count - 1 - i)) & 1 == 1 { bytes[byteIndex] |= (1 << bitIndex) }
        else { bytes[byteIndex] &= ~(1 << bitIndex) }
    }
}

print("### KEYIV")
for mac in ["cf:30:16:00:1f:b0", "cf:30:16:01:1f:b0", "cf:30:16:02:1f:b0", "aa:bb:cc:dd:ee:ff", "00:00:00:00:00:00", "ff:ff:ff:ff:ff:ff"] {
    let b = AESHelper.parseMAC(mac)!
    let kv = AESHelper.deriveKeyAndIV(macBytes: b)
    print("\(mac)|\(hx(kv.key))|\(hx(kv.iv))")
}

print("### ECB")
let tk: [UInt8] = (0..<16).map { UInt8($0) }
let tp: [UInt8] = [0x00,0x11,0x22,0x33,0x44,0x55,0x66,0x77,0x88,0x99,0xaa,0xbb,0xcc,0xdd,0xee,0xff]
print("enc|\(hx(AESHelper.aesEncryptBlock(tp, key: tk)!))")

print("### PACKETS")
let mac = "cf:30:16:00:1f:b0"
let kv = AESHelper.deriveKeyAndIV(macBytes: AESHelper.parseMAC(mac)!)
// move packet: type 165, moveCnt 11, slots [7,4,3,2,1]
var mv = [UInt8](repeating: 0, count: 20)
setBits(&mv, 0, 8, 165); setBits(&mv, 88, 8, 11)
for (i, s) in [7,4,3,2,1].enumerated() { setBits(&mv, 96 + i*5, 5, s) }
print("move|\(hx(mv))|\(hx(AESHelper.encrypt(mv, key: kv.key, iv: kv.iv)!))")
// status packet with solved facelets
var st = [UInt8](repeating: 0, count: 20)
setBits(&st, 0, 8, 163)
for i in 0..<48 { setBits(&st, 8 + i*3, 3, i / 8) }
setBits(&st, 152, 8, 42)
print("status|\(hx(st))|\(hx(AESHelper.encrypt(st, key: kv.key, iv: kv.iv)!))")
// request packet: opcode 164, 20 bytes
var rq = [UInt8](repeating: 0, count: 20); rq[0] = 164
print("req164|\(hx(rq))|\(hx(AESHelper.encrypt(rq, key: kv.key, iv: kv.iv)!))")

print("### EXTRACTBITS")
let sample: [UInt8] = [0b10110010, 0b01011100, 0xff, 0x00, 0x5a]
for (s, c) in [(0,8),(4,8),(0,3),(13,5),(30,10)] {
    print("\(s),\(c)|\(sample.extractBits(start: s, count: c))")
}
