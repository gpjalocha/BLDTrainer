import XCTest
@testable import BLDTrainer

/// Feed raw (still-encrypted) packets captured from the v10 straight into the driver and assert on
/// what it reports — no CoreBluetooth/hardware needed to run these.
///
/// To capture real packets: connect the app to the cube, do one isolated move (or note the
/// battery %), open the Debug Log, and copy the hex from a "Moyu raw (encrypted): <hex>" line.
/// Unlike GAN, Moyu's key is always derivable from the device name alone (no manual MAC needed),
/// so `setDeviceName` with the real "WCU_MY32_XXYY" name is all the setup required.
final class MoyuCubeDriverTests: XCTestCase {
    private var delegate: MockCubeDriverDelegate!
    private var driver: MoyuCubeDriver!

    override func setUp() {
        super.setUp()
        delegate = MockCubeDriverDelegate()
        driver = MoyuCubeDriver()
        driver.delegate = delegate
    }

    /// Replace the device name/hex/expected move below with real captured data from the v10.
    /// Note: the very first packet after `setDeviceName` is always treated as the moveCnt
    /// baseline (mirrors the real cube's status packet on connect) and produces no moves — feed
    /// a packet establishing the baseline first if your captured sequence starts mid-session.
    func testDecodesSingleMove() throws {
        throw XCTSkip("Fill in real device name + raw encrypted packet(s) + expected move, then remove this skip.")

        driver.setDeviceName("WCU_MY32_XXXX") // replace XXXX with the real device name suffix
        driver.parsePacket(bytes(fromHex: "PASTE_BASELINE_PACKET_HEX_HERE")) // establishes moveCnt baseline
        driver.parsePacket(bytes(fromHex: "PASTE_MOVE_PACKET_HEX_HERE"))

        XCTAssertEqual(delegate.allMoves, [wcaIndex(forMoveString: "R")])
    }

    func testDecodesBattery() throws {
        throw XCTSkip("Fill in real device name + raw encrypted battery packet + expected level, then remove this skip.")

        driver.setDeviceName("WCU_MY32_XXXX")
        driver.parsePacket(bytes(fromHex: "PASTE_BATTERY_PACKET_HEX_HERE"))

        XCTAssertEqual(delegate.batteryLevels.last, 0) // replace 0 with the real expected percentage
    }

    /// Sanity check the harness itself: a packet received before any key is set should not crash
    /// or report anything.
    func testIgnoresPacketWithoutKey() {
        driver.parsePacket(bytes(fromHex: "00112233445566778899aabbccddeeff0011223344556677"))
        XCTAssertTrue(delegate.allMoves.isEmpty)
        XCTAssertTrue(delegate.batteryLevels.isEmpty)
    }

    // MARK: - Key confirmation
    //
    // These need no captured hardware packets: Moyu's key comes from the device name alone, so a
    // packet can be built as plaintext and encrypted with the very key the driver will derive.
    // They exist because a beta build shipped with the key gate closed over the READ path as well
    // as the write path, which made a connected cube report no moves at all.

    private static let testDeviceName = "WCU_MY32_1FB0"

    /// A candidate prefix that is NOT the one tried first — stands in for a cube whose 4th MAC byte
    /// differs from the author's, which is the case prefix discovery exists for.
    private static let foreignMAC: String = {
        let mine = AESHelper.macFromDeviceName(testDeviceName)!
        return AESHelper.moyuMACCandidates(forDeviceName: testDeviceName).first { $0 != mine }!
    }()

    /// Encrypts a 20-byte plaintext with the key derived from `mac`, defaulting to the one the
    /// driver derives from `testDeviceName` (i.e. this app's first-guess prefix).
    private func encrypted(_ plain: [UInt8], mac: String? = nil) -> [UInt8] {
        let mac = mac ?? AESHelper.macFromDeviceName(Self.testDeviceName)!
        let keyiv = AESHelper.deriveKeyAndIV(macBytes: AESHelper.parseMAC(mac)!)
        return AESHelper.encrypt(plain, key: keyiv.key, iv: keyiv.iv)!
    }

    private func setBits(_ bytes: inout [UInt8], start: Int, count: Int, value: Int) {
        for i in 0..<count {
            let bit = start + i
            let mask = UInt8(1 << (7 - (bit % 8)))
            if (value >> (count - 1 - i)) & 1 == 1 { bytes[bit / 8] |= mask }
            else { bytes[bit / 8] &= ~mask }
        }
    }

    /// Type-165 move packet: rolling counter at bits 88-95, then 5 × 5-bit slots (slot 0 newest).
    private func movePacket(moveCnt: Int, slots: [Int], mac: String? = nil) -> [UInt8] {
        var p = [UInt8](repeating: 0, count: 20)
        setBits(&p, start: 0, count: 8, value: 165)
        setBits(&p, start: 88, count: 8, value: moveCnt)
        for i in 0..<5 { setBits(&p, start: 96 + i * 5, count: 5, value: slots[i]) }
        return encrypted(p, mac: mac)
    }

    /// Type-163 status reply — the connect handshake's answer; bits 152-159 are the moveCnt baseline.
    ///
    /// `facelets` fills bits 8-151 with 48 three-bit values. The default leaves them zero, which is
    /// deliberately NOT a valid cube (48 facelets on one face) so these packets exercise the
    /// baseline path without tripping the facelet key oracle; pass `solvedFacelets` for a real one.
    private func statusPacket(moveCnt: Int, facelets: [Int]? = nil, mac: String? = nil) -> [UInt8] {
        var p = [UInt8](repeating: 0, count: 20)
        setBits(&p, start: 0, count: 8, value: 163)
        for (i, value) in (facelets ?? []).enumerated() {
            setBits(&p, start: 8 + i * 3, count: 3, value: value)
        }
        setBits(&p, start: 152, count: 8, value: moveCnt)
        return encrypted(p, mac: mac)
    }

    /// A solved cube as the protocol spells it: 8 facelets per face, faces in cstimer's FBUDLR order.
    private static let solvedFacelets: [Int] = (0..<6).flatMap { face in [Int](repeating: face, count: 8) }

    /// Type-161 hardware-info reply: 8 ASCII name bytes at bits 8-71, then the version bytes.
    private func infoPacket(name: String, mac: String? = nil) -> [UInt8] {
        var p = [UInt8](repeating: 0, count: 20)
        setBits(&p, start: 0, count: 8, value: 161)
        for (i, byte) in Array(name.utf8).prefix(8).enumerated() {
            setBits(&p, start: 8 + i * 8, count: 8, value: Int(byte))
        }
        setBits(&p, start: 72, count: 8, value: 1)  // hardware major
        setBits(&p, start: 80, count: 8, value: 2)  // hardware minor
        setBits(&p, start: 88, count: 8, value: 3)  // software major
        setBits(&p, start: 96, count: 8, value: 4)  // software minor
        return encrypted(p, mac: mac)
    }

    /// An advertisement's manufacturer-data blob as CoreBluetooth hands it over: 2-byte company id
    /// (0x0000 on an unbound cube — the case cstimer 13babe21 re-enabled), payload, then the MAC
    /// little-endian in the trailing 6 bytes.
    private func manufacturerData(mac: String, companyID: [UInt8] = [0x00, 0x00]) -> Data {
        Data(companyID + [0xaa, 0xbb] + AESHelper.parseMAC(mac)!.reversed())
    }

    /// The regression: with the handshake answered, every move is reported — including the first.
    func testReportsMovesFromTheFirstTurn() {
        driver.setDeviceName(Self.testDeviceName)
        driver.parsePacket(statusPacket(moveCnt: 100))
        driver.parsePacket(movePacket(moveCnt: 101, slots: [3, 1, 5, 0, 9]))
        driver.parsePacket(movePacket(moveCnt: 102, slots: [7, 3, 1, 5, 0]))

        XCTAssertEqual(delegate.allMoves, [3, 7])
    }

    /// Reads must never wait on the key: a cube that answers nothing still reports its moves.
    /// This is the fail-open half of the gate — without it, an oracle that is wrong about real
    /// hardware leaves the cube connected and mute, which is exactly what shipped once.
    func testMovesAreReportedBeforeTheKeyIsConfirmed() {
        driver.setDeviceName(Self.testDeviceName)
        driver.parsePacket(movePacket(moveCnt: 40, slots: [3, 1, 5, 0, 9])) // baseline only
        driver.parsePacket(movePacket(moveCnt: 41, slots: [7, 3, 1, 5, 0]))

        XCTAssertEqual(delegate.allMoves, [7])
    }

    /// The write half stays closed until the key is proven.
    func testSuppressesUIWritesUntilKeyConfirmed() {
        driver.setDeviceName(Self.testDeviceName)
        driver.requestBattery()
        XCTAssertTrue(delegate.logs.contains { $0.contains("Write suppressed") })

        driver.setGyroscopeEnabled(false)
        XCTAssertFalse(driver.gyroEnabled, "a suppressed write must not fake the UI state")

        // Two shift-consistent move packets confirm the key; the same call then gets through
        // (and only fails later, on the absent write characteristic).
        driver.parsePacket(movePacket(moveCnt: 10, slots: [3, 1, 5, 0, 9]))
        driver.parsePacket(movePacket(moveCnt: 11, slots: [7, 3, 1, 5, 0]))
        delegate.reset()
        driver.requestBattery()

        XCTAssertFalse(delegate.logs.contains { $0.contains("Write suppressed") })
        XCTAssertTrue(delegate.logs.contains { $0.contains("no write characteristic") })
    }

    /// A wrong MAC prefix decodes every packet to noise. Confirming off a single packet's worth of
    /// structure lets that happen by luck over a long stream, so the oracle needs two packets that
    /// agree — this asserts noise cannot talk its way past it.
    func testRandomNoiseNeverConfirmsTheKey() {
        driver.setDeviceName(Self.testDeviceName)
        var generator = SystemRandomNumberGenerator()
        for _ in 0..<4000 {
            driver.parsePacket((0..<20).map { _ in UInt8.random(in: 0...255, using: &generator) })
        }
        XCTAssertFalse(delegate.logs.contains { $0.contains("AES key confirmed") })
        XCTAssertTrue(delegate.logs.contains { $0.contains("decoded to noise") })
    }

    // MARK: - MAC prefix discovery
    //
    // Only the last two MAC bytes are actually known (the device name carries them); the first four
    // are a guess verified against exactly one cube. These cover the cube whose prefix is a
    // different candidate — before discovery it connected, decoded every packet to noise and could
    // never be written to.

    /// The whole point: a cube on a different candidate prefix is found from its own packets.
    func testAdoptsAnotherCandidatePrefixFromCubePackets() {
        driver.setDeviceName(Self.testDeviceName)
        driver.parsePacket(movePacket(moveCnt: 10, slots: [3, 1, 5, 0, 9], mac: Self.foreignMAC))
        driver.parsePacket(movePacket(moveCnt: 11, slots: [7, 3, 1, 5, 0], mac: Self.foreignMAC))

        XCTAssertTrue(delegate.logs.contains { $0.contains("AES key confirmed") && $0.contains(Self.foreignMAC) },
                      "expected the foreign candidate to be adopted; logs: \(delegate.logs)")
        XCTAssertEqual(delegate.stateResetCount, 1,
                       "moves decoded before the switch came out of the wrong key — the state must re-anchor")
    }

    /// Adopting a key re-anchors the move counter, so the stream decodes correctly from there on.
    func testDecodesMovesAfterAdoptingAnotherPrefix() {
        driver.setDeviceName(Self.testDeviceName)
        driver.parsePacket(movePacket(moveCnt: 10, slots: [3, 1, 5, 0, 9], mac: Self.foreignMAC))
        driver.parsePacket(movePacket(moveCnt: 11, slots: [7, 3, 1, 5, 0], mac: Self.foreignMAC))
        delegate.reset() // drop whatever the pre-discovery guess made of those two packets

        driver.parsePacket(movePacket(moveCnt: 12, slots: [2, 7, 3, 1, 5], mac: Self.foreignMAC))

        XCTAssertEqual(delegate.allMoves, [2])
    }

    /// The write gate has to open for the ADOPTED key, not the guessed one.
    func testWritesUseTheAdoptedKey() {
        driver.setDeviceName(Self.testDeviceName)
        driver.parsePacket(movePacket(moveCnt: 10, slots: [3, 1, 5, 0, 9], mac: Self.foreignMAC))
        driver.parsePacket(movePacket(moveCnt: 11, slots: [7, 3, 1, 5, 0], mac: Self.foreignMAC))
        delegate.reset()
        driver.requestBattery()

        XCTAssertFalse(delegate.logs.contains { $0.contains("Write suppressed") })
        XCTAssertTrue(delegate.logs.contains { $0.contains("→ write opcode") && $0.contains(Self.foreignMAC) },
                      "the write must be encrypted with the adopted MAC; logs: \(delegate.logs)")
    }

    /// A cube on this app's own first-guess prefix must not be talked out of it by the extra
    /// candidates — no switch, no spurious state reset.
    func testKeepsTheFirstCandidateWhenItIsTheRightOne() {
        driver.setDeviceName(Self.testDeviceName)
        driver.parsePacket(movePacket(moveCnt: 10, slots: [3, 1, 5, 0, 9]))
        driver.parsePacket(movePacket(moveCnt: 11, slots: [7, 3, 1, 5, 0]))

        let mine = AESHelper.macFromDeviceName(Self.testDeviceName)!
        XCTAssertTrue(delegate.logs.contains { $0.contains("AES key confirmed") && $0.contains(mine) })
        XCTAssertEqual(delegate.stateResetCount, 0)
        XCTAssertEqual(delegate.allMoves, [7], "the first-guess path must be untouched by discovery")
    }

    // MARK: - Manual MAC entry
    //
    // The device name only carries the last two MAC bytes and the candidate list covers three
    // guesses at the other four. A user who has read their cube's real MAC out of a BLE scanner can
    // enter it, which is the only route to a prefix that is not a candidate at all.

    /// A MAC no candidate would ever produce, so only manual entry can reach it.
    private static let unguessableMAC = "ab:cd:ef:12:1f:b0"

    func testStoredManualMACOutranksTheDerivedCandidates() {
        driver.setDeviceName(Self.testDeviceName)
        driver.setStoredMAC(Self.unguessableMAC)
        driver.parsePacket(movePacket(moveCnt: 10, slots: [3, 1, 5, 0, 9], mac: Self.unguessableMAC))
        driver.parsePacket(movePacket(moveCnt: 11, slots: [7, 3, 1, 5, 0], mac: Self.unguessableMAC))
        delegate.reset()
        driver.parsePacket(movePacket(moveCnt: 12, slots: [2, 7, 3, 1, 5], mac: Self.unguessableMAC))

        XCTAssertEqual(delegate.allMoves, [2])
    }

    /// Typing a MAC mid-connection re-keys and re-anchors, and any accepted spelling normalises.
    func testProvideManualMACReKeysALiveConnection() {
        driver.setDeviceName(Self.testDeviceName)
        driver.parsePacket(movePacket(moveCnt: 10, slots: [3, 1, 5, 0, 9], mac: Self.unguessableMAC))
        driver.provideManualMAC("AB-CD-EF-12-1F-B0")

        XCTAssertTrue(delegate.logs.contains { $0.contains("Re-keyed from manually entered MAC \(Self.unguessableMAC)") },
                      "logs: \(delegate.logs)")

        delegate.reset()
        driver.parsePacket(movePacket(moveCnt: 11, slots: [7, 3, 1, 5, 0], mac: Self.unguessableMAC))
        driver.parsePacket(movePacket(moveCnt: 12, slots: [2, 7, 3, 1, 5], mac: Self.unguessableMAC))

        XCTAssertEqual(delegate.allMoves, [2])
        XCTAssertTrue(delegate.logs.contains { $0.contains("AES key confirmed") },
                      "a typed MAC is a claim — the oracle must still prove it before writes open")
    }

    /// An unparseable entry must be rejected outright, never installed as a key.
    func testProvideManualMACRejectsGarbage() {
        driver.setDeviceName(Self.testDeviceName)
        driver.provideManualMAC("nonsense")

        XCTAssertTrue(delegate.logs.contains { $0.contains("Could not parse MAC") })
    }

    func testParsesEveryAcceptedMACSpelling() {
        XCTAssertEqual(AESHelper.normalizedMAC("CF:30:16:02:1F:B0"), "cf:30:16:02:1f:b0")
        XCTAssertEqual(AESHelper.normalizedMAC("cf-30-16-02-1f-b0"), "cf:30:16:02:1f:b0")
        XCTAssertEqual(AESHelper.normalizedMAC("CF3016021FB0"), "cf:30:16:02:1f:b0")
        XCTAssertNil(AESHelper.normalizedMAC("cf:30:16:02:1f"))
        XCTAssertNil(AESHelper.normalizedMAC("cf:30:16:02:1f:zz"))
        XCTAssertNil(AESHelper.normalizedMAC("cf:30:16:02:1f:b0:aa"))
    }

    // MARK: - Advertised MAC (cstimer's own route)
    //
    // The cube publishes its real MAC in the advertisement's manufacturer data, which is what
    // cstimer reads and what this driver guessed at for far too long. A beta tester's cube — the
    // same model as the author's — matched none of the guessed prefixes: it connected, decoded
    // everything to noise, reported no moves, and only worked once its MAC was typed in by hand.

    /// A MAC no prefix candidate produces, so only the advertisement can be supplying it.
    private static let advertisedOnlyMAC = "12:34:56:78:1f:b0"

    func testReadsTheMACOutOfManufacturerData() {
        XCTAssertEqual(AESHelper.macFromManufacturerData(manufacturerData(mac: Self.advertisedOnlyMAC)),
                       Self.advertisedOnlyMAC)
        // Unbound cubes advertise under company id 0x0000; on iOS that is just two more bytes.
        XCTAssertEqual(AESHelper.macFromManufacturerData(manufacturerData(mac: Self.advertisedOnlyMAC,
                                                                         companyID: [0x34, 0x12])),
                       Self.advertisedOnlyMAC)
        XCTAssertNil(AESHelper.macFromManufacturerData(Data([0x00, 0x00, 0x01, 0x02])),
                     "too short to hold a MAC — must not read past the front of the blob")
    }

    func testAdvertisedMACDecodesMovesNoCandidateCouldReach() {
        driver.setDeviceName(Self.testDeviceName)
        driver.setAdvertisementManufacturerData(manufacturerData(mac: Self.advertisedOnlyMAC))
        driver.parsePacket(movePacket(moveCnt: 10, slots: [3, 1, 5, 0, 9], mac: Self.advertisedOnlyMAC))
        driver.parsePacket(movePacket(moveCnt: 11, slots: [7, 3, 1, 5, 0], mac: Self.advertisedOnlyMAC))
        delegate.reset()
        driver.parsePacket(movePacket(moveCnt: 12, slots: [2, 7, 3, 1, 5], mac: Self.advertisedOnlyMAC))

        XCTAssertEqual(delegate.allMoves, [2])
    }

    /// The advertised MAC is used ahead of every name-derived guess, so nothing has to go wrong
    /// first for it to take effect.
    func testAdvertisedMACIsTriedBeforeTheNameDerivedGuesses() {
        driver.setDeviceName(Self.testDeviceName)
        delegate.reset()
        driver.setAdvertisementManufacturerData(manufacturerData(mac: Self.advertisedOnlyMAC))

        XCTAssertTrue(delegate.logs.contains { $0.contains("AES key initialised from MAC \(Self.advertisedOnlyMAC)") },
                      "logs: \(delegate.logs)")
    }

    /// A MAC the user typed still wins — it is the only override there is, and the oracle plus the
    /// handshake rotation recover if it turns out to be stale.
    func testTypedMACOutranksTheAdvertisedOne() {
        driver.setDeviceName(Self.testDeviceName)
        driver.setStoredMAC(Self.unguessableMAC)
        delegate.reset()
        driver.setAdvertisementManufacturerData(manufacturerData(mac: Self.advertisedOnlyMAC))

        XCTAssertTrue(delegate.logs.contains { $0.contains("AES key initialised from MAC \(Self.unguessableMAC)") },
                      "logs: \(delegate.logs)")
        XCTAssertTrue(delegate.logs.contains { $0.contains("also trying") && $0.contains(Self.advertisedOnlyMAC) },
                      "the advertised MAC must still be a candidate; logs: \(delegate.logs)")
    }

    // MARK: - Handshake-reply key confirmation
    //
    // The old oracle needed two move packets, i.e. the user turning the cube twice, and threw the
    // handshake replies away as noise. Both replies carry payloads noise cannot fake, and they
    // arrive within a second of connecting.

    /// 48 facelets, every value a real face and exactly eight of each: ~10⁻¹⁰ under noise.
    func testStatusReplyConfirmsTheKeyOnItsOwn() {
        driver.setDeviceName(Self.testDeviceName)
        driver.parsePacket(statusPacket(moveCnt: 7, facelets: Self.solvedFacelets))

        XCTAssertTrue(delegate.logs.contains { $0.contains("AES key confirmed") && $0.contains("valid cube state") },
                      "logs: \(delegate.logs)")
    }

    /// And it confirms the RIGHT candidate — this is the tester's cube, on a MAC only the
    /// advertisement knows, proven before a single move is turned.
    func testStatusReplyConfirmsAnAdvertisedMACBeforeAnyMove() {
        driver.setDeviceName(Self.testDeviceName)
        driver.setAdvertisementManufacturerData(manufacturerData(mac: Self.advertisedOnlyMAC))
        delegate.reset()
        driver.parsePacket(statusPacket(moveCnt: 7, facelets: Self.solvedFacelets, mac: Self.advertisedOnlyMAC))

        XCTAssertTrue(delegate.logs.contains { $0.contains("AES key confirmed") && $0.contains(Self.advertisedOnlyMAC) },
                      "logs: \(delegate.logs)")
        XCTAssertEqual(delegate.confirmedMACs, [Self.advertisedOnlyMAC],
                       "a proven MAC must be remembered for the next connection")
    }

    /// The other reply: the cube states its own name, which the app already knows.
    func testInfoReplyConfirmsTheKeyWhenTheNameMatches() {
        driver.setDeviceName(Self.testDeviceName)
        driver.parsePacket(infoPacket(name: String(Self.testDeviceName.prefix(8))))

        XCTAssertTrue(delegate.logs.contains { $0.contains("AES key confirmed") && $0.contains("own name") },
                      "logs: \(delegate.logs)")
    }

    /// A reply of the right TYPE but the wrong contents proves nothing — noise claims to be a reply
    /// roughly once every 85 packets, which is why the type byte was never enough on its own.
    func testRepliesWithWrongContentsDoNotConfirmTheKey() {
        driver.setDeviceName(Self.testDeviceName)
        driver.parsePacket(infoPacket(name: "NOTACUBE"))
        driver.parsePacket(statusPacket(moveCnt: 7)) // all-zero facelets: 48 stickers on one face

        XCTAssertFalse(delegate.logs.contains { $0.contains("AES key confirmed") },
                       "logs: \(delegate.logs)")
    }

    // MARK: - Invalid-slot packets
    //
    // cstimer drops such a packet whole and leaves `prevMoveCnt` where it was, so the moves it
    // described come back in the next packet's diff. This driver used to advance the baseline as
    // well, which turned "skip this packet" into "lose these moves".

    func testInvalidSlotPacketDoesNotLoseTheMovesItDescribed() {
        driver.setDeviceName(Self.testDeviceName)
        driver.parsePacket(statusPacket(moveCnt: 10))                       // baseline
        driver.parsePacket(movePacket(moveCnt: 11, slots: [3, 31, 31, 31, 31])) // buffer not yet full
        driver.parsePacket(movePacket(moveCnt: 12, slots: [7, 3, 1, 5, 0]))

        XCTAssertEqual(delegate.allMoves, [3, 7],
                       "the skipped packet's move must arrive in the next packet's diff")
    }

    /// Every write is dumped as plaintext + ciphertext at event level, so an exported diagnostics
    /// log from a tester shows exactly what reached (or didn't reach) their cube.
    func testLogsPlaintextAndCiphertextOfEveryWrite() throws {
        driver.setDeviceName(Self.testDeviceName)
        driver.parsePacket(movePacket(moveCnt: 10, slots: [3, 1, 5, 0, 9]))
        driver.parsePacket(movePacket(moveCnt: 11, slots: [7, 3, 1, 5, 0]))
        delegate.reset()
        driver.requestBattery() // opcode 164

        let write = try XCTUnwrap(delegate.logs.first { $0.contains("→ write opcode") })
        XCTAssertTrue(write.contains("0xa4"), "opcode 164; got \(write)")
        XCTAssertTrue(write.contains("plain a400"), "20-byte request, opcode then zeros; got \(write)")
        XCTAssertTrue(write.contains("enc "), "the ciphertext is what identifies the key used")
    }

    /// The dry-run switch that makes the wrong-prefix experiment safe: everything is encrypted and
    /// logged, nothing is written.
    func testDebugSuppressAllWritesLogsButSendsNothing() {
        MoyuCubeDriver.debugSuppressAllWrites = true
        defer { MoyuCubeDriver.debugSuppressAllWrites = false }

        driver.setDeviceName(Self.testDeviceName)
        driver.parsePacket(movePacket(moveCnt: 10, slots: [3, 1, 5, 0, 9]))
        driver.parsePacket(movePacket(moveCnt: 11, slots: [7, 3, 1, 5, 0]))
        delegate.reset()
        driver.requestBattery()

        XCTAssertTrue(delegate.logs.contains { $0.contains("→ write opcode") })
        XCTAssertTrue(delegate.logs.contains { $0.contains("debugSuppressAllWrites") })
        XCTAssertFalse(delegate.logs.contains { $0.contains("no write characteristic") },
                       "the write must be abandoned before it ever looks for the characteristic")
    }
}
