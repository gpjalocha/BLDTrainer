import XCTest
@testable import BLDTrainer

/// Feed raw decoded (already-decrypted/plaintext) packets straight into the driver and assert on
/// what it reports — no CoreBluetooth/hardware/encryption key needed to run these.
///
/// To capture real packets: connect the app to the cube, open the Debug Log, and copy the hex from
/// a "GAN[v2/v3/v4] raw: <hex>" line — that's exactly the plaintext `dispatchDecryptedPacket`
/// expects. Do one isolated move (or note the cube's battery %) so you know what to assert.
final class GanCubeDriverTests: XCTestCase {
    private var delegate: MockCubeDriverDelegate!
    private var driver: GanCubeDriver!

    override func setUp() {
        super.setUp()
        delegate = MockCubeDriverDelegate()
        driver = GanCubeDriver()
        driver.delegate = delegate
    }

    /// Replace the generation/hex/expected move below with a real captured line from the i3.
    func testDecodesSingleMove() throws {
        throw XCTSkip("Fill in a real decrypted packet (Debug Log 'GAN[...] raw:' line) + expected move, then remove this skip.")

        driver.configureForTesting(generation: .v2)
        driver.dispatchDecryptedPacket(bytes(fromHex: "PASTE_DECRYPTED_HEX_HERE"))

        XCTAssertEqual(delegate.allMoves, [wcaIndex(forMoveString: "R")])
    }

    func testDecodesDoubleMove() throws {
        throw XCTSkip("Fill in a real decrypted packet + expected moves, then remove this skip.")

        driver.configureForTesting(generation: .v2)
        driver.dispatchDecryptedPacket(bytes(fromHex: "PASTE_DECRYPTED_HEX_HERE"))

        XCTAssertEqual(delegate.allMoves, [wcaIndex(forMoveString: "U"), wcaIndex(forMoveString: "U")])
    }

    func testDecodesBattery() throws {
        throw XCTSkip("Fill in a real decrypted battery packet + expected level, then remove this skip.")

        driver.configureForTesting(generation: .v2)
        driver.dispatchDecryptedPacket(bytes(fromHex: "PASTE_DECRYPTED_HEX_HERE"))

        XCTAssertEqual(delegate.batteryLevels.last, 0) // replace 0 with the real expected percentage
    }

    /// Sanity check the harness itself: an unconfigured driver (no generation set) should not crash
    /// or report anything for an arbitrary packet.
    func testIgnoresPacketWithoutGeneration() {
        driver.dispatchDecryptedPacket(bytes(fromHex: "00112233445566778899aabbccddeeff"))
        XCTAssertTrue(delegate.allMoves.isEmpty)
        XCTAssertTrue(delegate.batteryLevels.isEmpty)
    }

    /// End-to-end variant (real key + still-encrypted bytes) for when you have a genuine BLE-sniffer
    /// capture rather than a Debug Log line — exercises decryption too, not just the bit-layout logic.
    func testFullPipelineWithRealEncryptedPacket() throws {
        throw XCTSkip("Optional: fill in a real on-the-wire (encrypted) packet + the i3's MAC to test decryption too.")

        driver.configureForTesting(generation: .v2, mac: "aa:bb:cc:dd:ee:ff")
        driver.parsePacket(bytes(fromHex: "PASTE_RAW_ENCRYPTED_HEX_HERE"))

        XCTAssertEqual(delegate.allMoves, [wcaIndex(forMoveString: "R")])
    }
}
