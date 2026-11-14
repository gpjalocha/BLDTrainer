import CoreBluetooth
import Foundation

/// Several drivers (GAN, GoCube, Qiyi, old Moyu MHC) report moves as an axis in "URFDLB" order
/// (0=U,1=R,2=F,3=D,4=L,5=B) + a CW/CCW bit. This converts that to the canonical wcaIndex (0-11,
/// FBUDLR pair order) used throughout this app — centralized here since it's transcribed from
/// each protocol's own reference source and easy to get subtly wrong per-file.
enum WCAAxis {
    static let toFBUDLRPair: [Int] = [2, 5, 0, 3, 4, 1]

    static func wcaIndex(axis: Int, pow: Int) -> Int {
        toFBUDLRPair[axis] * 2 + pow
    }
}

/// Lowercase hex rendering for packet dumps in the Debug Log.
///
/// Deliberately hand-rolled: the obvious `bytes.map { String(format: "%02x", $0) }.joined()` goes
/// through NSString formatting per byte and measures ~11 µs for a 20-byte packet, against ~0.19 µs
/// here (benchmarked `-O`, M-series). Even behind `verboseLogging` this runs per packet while a
/// capture is in progress.
enum HexDump {
    private static let digits: [UInt8] = Array("0123456789abcdef".utf8)

    static func string(_ bytes: [UInt8]) -> String {
        var out = [UInt8]()
        out.reserveCapacity(bytes.count * 2)
        for b in bytes {
            out.append(digits[Int(b >> 4)])
            out.append(digits[Int(b & 0x0F)])
        }
        return String(decoding: out, as: UTF8.self)
    }
}

/// Callbacks a `CubeDriver` uses to report decoded events back to `BluetoothManager`,
/// which owns the actual `CubeState`/UI-facing published properties.
protocol CubeDriverDelegate: AnyObject {
    /// `wcaIndices` are in the canonical 0-11 WCA pair order used throughout this app
    /// (F F' B B' U U' D D' L L' R R' — see `CubeOrientation.userMoves`), oldest move first.
    func driver(_ driver: CubeDriver, didDecodeMoves wcaIndices: [Int])
    func driver(_ driver: CubeDriver, didUpdateBattery level: Int)
    func driver(_ driver: CubeDriver, didUpdateGyroEnabled enabled: Bool)
    /// The driver observed the gyroscope is on and wants the UI to offer turning it off
    /// (only fired once per connection).
    func driverRequestsGyroDisablePrompt(_ driver: CubeDriver)
    /// The driver could not derive its encryption key automatically (e.g. GAN cubes need
    /// their real BLE MAC address, which iOS does not expose) and needs the user to type it in.
    /// `suggested` is a best-effort guess (e.g. from BLE manufacturer-data advertisements) to
    /// pre-fill the entry field with — it is NOT trusted automatically, since on iOS it can be
    /// wrong (CoreBluetooth bundles manufacturer-data without guaranteeing it's MAC-shaped).
    func driverNeedsManualMAC(_ driver: CubeDriver, suggested: String?)

    /// The driver has *proven* a MAC — inbound packets decrypted under it into payloads noise could
    /// not fake — and it should be remembered for this peripheral. Distinct from
    /// `driverNeedsManualMAC`: nothing is being asked of the user, and unlike a typed MAC this one
    /// is established fact. Defaulted to a no-op; only Moyu can establish it today.
    func driver(_ driver: CubeDriver, didConfirmMAC mac: String)

    func driver(_ driver: CubeDriver, log message: String)

    /// The driver has discovered that the moves it reported so far were decoded wrongly and the
    /// tracked `CubeState` can no longer be trusted (Moyu: the guessed MAC prefix turned out to be
    /// someone else's, so pre-discovery packets decrypted to noise). Re-anchor to solved, exactly
    /// as ConnectView's "Reset Cube" would. Defaulted to a no-op — only Moyu can raise it.
    func driverRequestsStateReset(_ driver: CubeDriver)

    /// Whether per-packet tracing is switched on (Debug Log sheet's "Verbose packet logging").
    /// Drivers MUST check this *before* building any per-packet log string: a raw-hex dump costs
    /// ~30 µs (`DateFormatter` + `String(format:)`) and lands in an array on the main thread, which
    /// at gyroscope packet rates is a measurable battery drain. Off by default; the user turns it
    /// on only to capture packets for driver tests.
    var verboseLogging: Bool { get }
}

extension CubeDriverDelegate {
    func driverRequestsStateReset(_ driver: CubeDriver) {}
    func driver(_ driver: CubeDriver, didConfirmMAC mac: String) {}
}

extension CubeDriver {
    func didUpdateNotificationState(for characteristic: CBCharacteristic, peripheral: CBPeripheral) {}
}

/// Abstraction over a single Bluetooth smart-cube protocol (one per brand/hardware generation),
/// so `BluetoothManager` can support multiple cube vendors without hardcoding any one of them.
protocol CubeDriver: AnyObject {
    /// Device-name prefixes (case-insensitive) this driver claims, used to pick a driver for a
    /// discovered peripheral before connecting.
    static var namePrefixes: [String] { get }

    /// Every BLE service UUID this driver can talk to (a driver spanning several hardware
    /// generations lists one per generation).
    ///
    /// Declared metadata: the foreground scan is currently **unfiltered** (see
    /// `BluetoothManager.startScanning` — some cubes omit their primary service from the advertising
    /// packet, so a service filter delayed their discovery). Kept for a future filtered or
    /// background scan, where a service filter is required: iOS reports no discoveries for a
    /// `nil`-service scan while backgrounded (`UIBackgroundModes: bluetooth-central`).
    static var serviceUUIDs: [CBUUID] { get }

    /// Whether this cube exposes a gyroscope on/off toggle in the UI.
    var supportsGyro: Bool { get }

    /// Whether this cube needs a manually-entered MAC address (see `driverNeedsManualMAC`),
    /// so the UI can offer a "re-enter MAC" action while connected.
    var usesManualMAC: Bool { get }

    var delegate: CubeDriverDelegate? { get set }

    init()

    func setDeviceName(_ name: String)

    /// Raw manufacturer-data bytes from the BLE advertisement (including the 2-byte company
    /// identifier prefix, as CoreBluetooth provides it), if any was captured while scanning.
    /// Drivers that don't need it (e.g. Moyu, which encodes its key seed in the device name) can ignore this.
    func setAdvertisementManufacturerData(_ data: Data?)

    /// A MAC address the user previously entered for this peripheral (persisted), if any.
    func setStoredMAC(_ mac: String?)

    /// Called after a `driverNeedsManualMAC` prompt once the user has typed in the cube's MAC,
    /// formatted like "aa:bb:cc:dd:ee:ff".
    func provideManualMAC(_ mac: String)

    /// Called once after CoreBluetooth reports the peripheral's services. The driver should pick
    /// its own service(s) and call `peripheral.discoverCharacteristics`.
    func didDiscoverServices(_ services: [CBService], peripheral: CBPeripheral)

    /// Called after CoreBluetooth reports characteristics for a service the driver discovered.
    func didDiscoverCharacteristics(_ characteristics: [CBCharacteristic], for service: CBService, peripheral: CBPeripheral)

    /// Called for every characteristic value update on the peripheral; the driver checks the UUID itself.
    func didUpdateValue(_ data: Data, for characteristic: CBCharacteristic, peripheral: CBPeripheral)

    /// Called when a `setNotifyValue` the driver requested has actually taken effect on the
    /// peripheral. A driver that talks to the cube on connect should wait for this rather than
    /// writing straight after `setNotifyValue`: the subscription is a round trip of its own, and
    /// anything the cube answers before it completes is delivered to nobody. Defaulted to a no-op.
    func didUpdateNotificationState(for characteristic: CBCharacteristic, peripheral: CBPeripheral)

    func requestBattery()

    /// No-op for drivers where `supportsGyro == false`.
    func setGyroscopeEnabled(_ enabled: Bool)

    /// Resets per-connection parsing state. Mirrors `BluetoothManager.resetCubeState()`'s intent —
    /// does NOT reset the move-counter baseline (so moves made right at the start of a new
    /// algorithm aren't dropped); only called on disconnect in practice.
    func clear()
}
