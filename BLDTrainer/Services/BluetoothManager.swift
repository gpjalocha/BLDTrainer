import CoreBluetooth
import Combine
import Foundation

// MARK: - Move event
struct CubeMoveEvent {
    let wcaIndex: Int      // 0-11, WCA orientation (F F' B B' U U' D D' L L' R R')
    let moveString: String // in user's solving orientation
    let timestamp: Date
}

// MARK: - Driver registry

/// All supported cube protocols. Add a new brand by appending its `CubeDriver` type here —
/// `BluetoothManager` picks among them purely from the BLE device name prefix.
private let registeredDriverTypes: [CubeDriver.Type] = [
    MoyuCubeDriver.self,
    GanCubeDriver.self,
    GiikerCubeDriver.self,
    GoCubeDriver.self,
    MoyuMHCCubeDriver.self,
    QiyiCubeDriver.self,
]

// MARK: - Bluetooth Manager

final class BluetoothManager: NSObject, ObservableObject {

    // MARK: Published state
    @Published var connectionState: ConnectionState = .disconnected
    @Published var batteryLevel: Int = 100
    /// The phone's Bluetooth radio as CoreBluetooth reports it — drives ConnectView's
    /// "Bluetooth is off" / "access denied" card. Starts `.unknown` until the first
    /// `centralManagerDidUpdateState`, which iOS delivers right after the manager is created.
    @Published private(set) var radioState: CBManagerState = .unknown

    /// The tracked cube state and the running move count. Both are plain stored properties rather
    /// than `@Published`, and every mutation goes through `notifyCubeStateChange()` so that one
    /// BLE packet costs exactly **one** `objectWillChange`.
    ///
    /// As `@Published` they cost one notification *each, per move* — and `didDecodeMoves` applies a
    /// whole packet's worth of moves in a loop (Moyu sends up to 5 redundant slots, GAN v2 up to
    /// 7), so a single burst packet fired up to 21 notifications, each walking this manager's
    /// subscriber list and marking every observing view dirty. They always change together, so
    /// there is nothing to gain from separate notifications.
    ///
    /// Mutate these ONLY from `resetCubeState()`, `restoreCubeState(_:)` and `didDecodeMoves` —
    /// each of which notifies exactly once. A write that skips `notifyCubeStateChange()` will not
    /// refresh the UI.
    private(set) var currentCubeState = CubeState()
    private(set) var moveCount: Int = 0

    /// Most recent decoded move. Diagnostic only — nothing reads it today, so it is deliberately
    /// not `@Published` (it used to be, costing a notification per move for no subscriber).
    private(set) var lastMove: CubeMoveEvent?

    /// Single notification point for `currentCubeState`/`moveCount`. `objectWillChange` fires
    /// *before* the values change, matching `@Published`'s `willSet` timing — SwiftUI reads the
    /// settled values on the next render pass.
    private func notifyCubeStateChange() {
        objectWillChange.send()
    }
    @Published var discoveredDevices: [CBPeripheral] = []
    @Published var gyroEnabled: Bool = false
    /// Set to true once the connected driver observes its gyroscope is on, so the UI can prompt
    /// the user whether to disable it. Only fires for drivers that support gyro control.
    @Published var pendingGyroPrompt: Bool = false
    /// Set when the connected driver can't derive its encryption key automatically and needs the
    /// user to type in the cube's real BLE MAC address (currently only GAN cubes hit this).
    @Published var pendingMACEntry: Bool = false
    /// A best-effort auto-detected MAC guess to pre-fill the entry field with, if any — not trusted automatically.
    @Published var suggestedMAC: String?

    /// Whether the pending MAC prompt is one the connection cannot proceed without (a driver asked
    /// for it — GAN has no other way to derive its key) rather than a user-opened override. Drives
    /// whether cancelling the alert disconnects.
    @Published private(set) var macEntryIsRequired = false

    /// Per-packet tracing (`CubeDriverDelegate` requirement) — one indirection onto the app's
    /// single logging switch, so drivers don't reach for a global themselves.
    var verboseLogging: Bool { DebugLog.verbosePackets }

    enum ConnectionState: Equatable {
        case disconnected
        case scanning
        case connecting
        case connected(deviceName: String)
        case error(String)
    }

    let movePublisher = PassthroughSubject<CubeMoveEvent, Never>()

    /// True only in the fully-connected state — the Train/Solve tabs use this to block starting
    /// a session/timer (with a "No cube connected" alert) when no cube is live.
    var isCubeConnected: Bool {
        if case .connected = connectionState { return true }
        return false
    }

    /// Whether the currently connected/connecting cube supports a gyroscope toggle in the UI.
    var supportsGyro: Bool { driver?.supportsGyro ?? false }
    /// Whether the currently connected cube needs a manually-entered MAC (so the UI can offer re-entry).
    var usesManualMAC: Bool { driver?.usesManualMAC ?? false }

    // MARK: Private
    private var centralManager: CBCentralManager!
    private var peripheral: CBPeripheral?
    private var driver: CubeDriver?
    private var advertisementManufacturerData: [UUID: Data] = [:]
    /// Peripherals already mentioned in the per-advertisement log line this scan. The scan reports
    /// duplicates (see `startScanning`), so without this one line per device becomes one line per
    /// advertising packet from every device in range — which under verbose logging pushes the lines
    /// that explain a connection straight out of the `DiagnosticsLog` ring.
    private var loggedAdvertisers: Set<UUID> = []

    // Hardware reports faces in WCA standard orientation: green-front, white-top. The user's
    // solving orientation is configurable (Settings tab top/front colors); the WCA-face ->
    // user-face mapping derives from it via AppSettings.orientation. Default (red-front,
    // white-top) gives [4, 1, 0, 3, 5, 2]:
    //   WCA F (green) = user L  →  CubeState face 4     WCA D (yellow)= user D  →  face 3
    //   WCA B (blue)  = user R  →  CubeState face 1     WCA L (orange)= user B  →  face 5
    //   WCA U (white) = user U  →  CubeState face 0     WCA R (red)   = user F  →  face 2
    // wcaIndex (0-11) pair order is F,B,U,D,L,R: pair = wcaIndex >> 1, CW if even, CCW if odd.
    private var wcaPairToFace: [Int] { AppSettings.shared.orientation.wcaPairToFace }

    /// Scan timeout timer — see `startScanning()`. Cancelled by `stopScanning()`/`connect(to:)`.
    private var scanTimeoutItem: DispatchWorkItem?

    /// Total scan budget. Before this existed a scan that never found a cube ran forever — across
    /// tabs, and (this app declares `UIBackgroundModes: bluetooth-central`) after the user left the
    /// app entirely. That is the app's single largest avoidable battery cost. Bounding the scan is
    /// the whole energy fix; the scan itself is left unfiltered so every supported cube shows up
    /// instantly (a service filter delayed discovery for cubes that omit their service UUID from
    /// the advertising packet).
    private static let scanTimeout: TimeInterval = 30

    override init() {
        super.init()
        // The system power alert is suppressed: its "Settings" button opens THIS APP's settings
        // page, whose Bluetooth switch is the access permission — on, for anyone who granted
        // it — so a user with the radio off was sent to a screen saying Bluetooth was on.
        // ConnectView explains each state itself instead (`radioState`).
        centralManager = CBCentralManager(delegate: self, queue: .main,
                                          options: [CBCentralManagerOptionShowPowerAlertKey: false])
    }

    // MARK: - Debug helper

    /// Everything this class and its drivers log is a **lifecycle** fact — scanning, driver
    /// selection, discovery, key derivation, disconnects, decode failures — so it goes in at
    /// `DebugLog.event` level: Xcode console in DEBUG, and the exportable `DiagnosticsLog` ring
    /// in every build. That is what a beta tester whose cube connects but reports no moves sends
    /// back; without it the report is "it doesn't work" and nothing else.
    ///
    /// Keep it that way — the per-packet paths (raw hex, per-move lines) must stay on
    /// `DebugLog.packet`, which records only while the user has verbose diagnostics on.
    private func log(_ msg: @autoclosure () -> String) {
        DebugLog.event(msg())
    }

    // MARK: - Public API

    /// Starts an **unfiltered** scan with a bounded lifetime, reporting duplicates.
    ///
    /// The scan is unfiltered so every supported cube appears immediately: some cubes don't put
    /// their primary service UUID in the advertising packet, so a service filter wouldn't see them
    /// until a fallback widened it — a discovery delay not worth the battery it would save over the
    /// few seconds a user spends connecting. The energy fix that *does* matter is bounding the scan
    /// (`scanTimeout` + `ConnectView.onDisappear`), so the radio never runs indefinitely across
    /// tabs or after the user leaves the app.
    ///
    /// Duplicates are reported because manufacturer data — the cube's real MAC, and so its
    /// encryption key — does not necessarily ride in the first advertising packet iOS surfaces.
    /// Coalesced into one report per peripheral, a cube that carries its MAC in the scan response
    /// can be discovered with no manufacturer data at all and never mentioned again, which is a
    /// silently wrong key rather than a visible failure. The extra callbacks cost only what the
    /// radio is already spending during the seconds the scan runs, and `didDiscover` does nothing
    /// per repeat beyond a dictionary compare.
    func startScanning() {
        guard centralManager.state == .poweredOn else {
            log("BT not ready, state=\(centralManager.state.rawValue)")
            // ConnectView's radio card already says what is wrong and how to fix it; the
            // status card just needs to stay out of its way rather than show a raw state code.
            connectionState = .disconnected
            return
        }
        cancelScanTimers()
        connectionState = .scanning
        discoveredDevices = []
        loggedAdvertisers = []
        log("Scanning started")
        centralManager.scanForPeripherals(withServices: nil,
                                          options: [CBCentralManagerScanOptionAllowDuplicatesKey: true])

        let timeout = DispatchWorkItem { [weak self] in self?.scanTimedOut() }
        scanTimeoutItem = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.scanTimeout, execute: timeout)
    }

    private func scanTimedOut() {
        scanTimeoutItem = nil
        guard case .scanning = connectionState else { return }
        centralManager.stopScan()
        cancelScanTimers()
        log("Scan timed out after \(Int(Self.scanTimeout))s — radio stopped")
        connectionState = .error("No cube found — tap Scan to retry")
    }

    func stopScanning() {
        cancelScanTimers()
        centralManager.stopScan()
        log("Scanning stopped")
        if case .scanning = connectionState { connectionState = .disconnected }
    }

    private func cancelScanTimers() {
        scanTimeoutItem?.cancel()
        scanTimeoutItem = nil
    }

    func connect(to peripheral: CBPeripheral) {
        self.peripheral = peripheral
        connectionState = .connecting
        cancelScanTimers()
        centralManager.stopScan()
        log("Connecting to \(peripheral.name ?? "unknown")…")

        guard let name = peripheral.name,
              let driverType = Self.driverType(forName: name) else {
            log("⚠️ No driver matches device name '\(peripheral.name ?? "?")'")
            connectionState = .error("Unsupported cube")
            return
        }
        let driver = driverType.init()
        driver.delegate = self
        driver.setDeviceName(name)
        driver.setAdvertisementManufacturerData(advertisementManufacturerData[peripheral.identifier])
        driver.setStoredMAC(Self.storedMAC(for: peripheral.identifier))
        self.driver = driver

        centralManager.connect(peripheral, options: nil)
    }

    func disconnect() {
        if let p = peripheral {
            centralManager.cancelPeripheralConnection(p)
            log("Disconnecting…")
        }
    }

    func resetCubeState() {
        notifyCubeStateChange()
        currentCubeState = .solved
        moveCount = 0
        log("Cube state reset")
    }

    /// Restores the tracked state to a caller-maintained snapshot. The Solve tab keeps its own
    /// move ledger anchored at scramble time and uses this on tab re-entry to heal the
    /// `resetCubeState()` calls other tabs make (training re-anchors per pair), which would
    /// otherwise silently corrupt its scrambled-correctly and end-of-solve solved checks.
    func restoreCubeState(_ state: CubeState) {
        notifyCubeStateChange()
        currentCubeState = state
        log("Cube state restored from Solve-tab ledger")
    }

    /// Fired by `assertCubeSolved()` — the user explicitly declared the physical cube solved,
    /// which is stronger than a `resetCubeState()` re-anchoring (training resets per pair with
    /// the cube NOT solved). The Solve tab re-anchors its own physical-cube ledger on this.
    let cubeSolvedAssertionPublisher = PassthroughSubject<Void, Never>()

    /// User assertion that the physical cube is solved (ConnectView's "Reset Cube" button):
    /// resets the tracked state and notifies ledger-keeping listeners.
    func assertCubeSolved() {
        resetCubeState()
        cubeSolvedAssertionPublisher.send()
    }

    /// Sends a request to enable or disable the cube's built-in gyroscope (no-op if unsupported).
    func setGyroscopeEnabled(_ enabled: Bool) {
        driver?.setGyroscopeEnabled(enabled)
    }

    func submitManualMAC(_ mac: String) {
        pendingMACEntry = false
        guard let peripheral else { return }
        // Normalised before storing so what's persisted stays comparable with the MACs a driver
        // derives itself, whatever spelling the user pasted in.
        guard let normalized = AESHelper.normalizedMAC(mac) else {
            log("⚠️ Ignoring unparseable MAC entry '\(mac)' — expected aa:bb:cc:dd:ee:ff")
            return
        }
        Self.setStoredMAC(normalized, for: peripheral.identifier)
        driver?.provideManualMAC(normalized)
    }

    /// Lets the user re-enter the cube's MAC (e.g. if a previous entry was wrong and decoding
    /// looks garbled) — clears the persisted MAC and re-shows the entry prompt.
    func forceManualMACEntry() {
        guard let peripheral else { return }
        Self.clearStoredMAC(for: peripheral.identifier)
        suggestedMAC = nil
        // User-initiated, so cancelling is a change of mind, not a refusal to supply something the
        // connection cannot proceed without — unlike `driverNeedsManualMAC`, which sets this true.
        macEntryIsRequired = false
        pendingMACEntry = true
    }

    // MARK: - Driver selection

    private static func driverType(forName name: String) -> CubeDriver.Type? {
        let upper = name.uppercased()
        return registeredDriverTypes.first { driverType in
            driverType.namePrefixes.contains { upper.hasPrefix($0.uppercased()) }
        }
    }

    // MARK: - MAC persistence (for cubes that need manual one-time entry, e.g. GAN)

    private static func macDefaultsKey(for identifier: UUID) -> String {
        "cubeMAC_\(identifier.uuidString)"
    }

    private static func storedMAC(for identifier: UUID) -> String? {
        UserDefaults.standard.string(forKey: macDefaultsKey(for: identifier))
    }

    private static func setStoredMAC(_ mac: String, for identifier: UUID) {
        UserDefaults.standard.set(mac, forKey: macDefaultsKey(for: identifier))
    }

    private static func clearStoredMAC(for identifier: UUID) {
        UserDefaults.standard.removeObject(forKey: macDefaultsKey(for: identifier))
    }
}

// MARK: - CubeDriverDelegate

extension BluetoothManager: CubeDriverDelegate {
    func driver(_ driver: CubeDriver, didDecodeMoves wcaIndices: [Int]) {
        guard !wcaIndices.isEmpty else { return }
        // One notification for the whole packet, before any mutation — see `notifyCubeStateChange`.
        // `movePublisher` still fires per move: the Solve tab's ordering invariants depend on
        // one event per move, and on the state being mutated before its event is sent.
        notifyCubeStateChange()

        for rawIdx in wcaIndices {
            let pair  = rawIdx >> 1
            let isCCW = (rawIdx & 1) == 1
            let face  = wcaPairToFace[pair]
            let power = isCCW ? 2 : 0
            currentCubeState.applyMove(face: face, power: power)

            let userMove = MoveOrientation.moveString(forWCAIndex: rawIdx) ?? "?"
            let event = CubeMoveEvent(wcaIndex: rawIdx, moveString: userMove, timestamp: Date())
            lastMove = event
            moveCount += 1
            movePublisher.send(event)
            // Per-move line — `DebugLog.packet` gates it and skips building the string when off.
            DebugLog.packet("▶ \(userMove) → applied to CubeState")
        }
    }

    func driver(_ driver: CubeDriver, didUpdateBattery level: Int) {
        batteryLevel = level
        log("← Battery \(level)%")
    }

    func driver(_ driver: CubeDriver, didUpdateGyroEnabled enabled: Bool) {
        gyroEnabled = enabled
    }

    func driverRequestsGyroDisablePrompt(_ driver: CubeDriver) {
        pendingGyroPrompt = true
    }

    func driverNeedsManualMAC(_ driver: CubeDriver, suggested: String?) {
        suggestedMAC = suggested
        macEntryIsRequired = true
        pendingMACEntry = true
        log("⚠️ Cube needs manual MAC entry to derive its encryption key" + (suggested.map { " (auto-detected guess: \($0))" } ?? ""))
    }

    func driverRequestsStateReset(_ driver: CubeDriver) {
        resetCubeState()
    }

    /// Stored in the same slot a manually entered MAC uses, since it is the same thing to the next
    /// connection — a MAC to start from rather than search for. A proven one is strictly better
    /// evidence than a typed one, so overwriting is correct: the only way to reach here is packets
    /// that actually decrypted.
    func driver(_ driver: CubeDriver, didConfirmMAC mac: String) {
        guard let peripheral, Self.storedMAC(for: peripheral.identifier) != mac else { return }
        Self.setStoredMAC(mac, for: peripheral.identifier)
        log("Remembered confirmed MAC \(mac) for this cube")
    }

    func driver(_ driver: CubeDriver, log message: String) {
        log(message)
    }
}

// MARK: - CBCentralManagerDelegate

extension BluetoothManager: CBCentralManagerDelegate {
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        log("CBCentralManager state changed: \(central.state.rawValue)")
        radioState = central.state
        if central.state != .poweredOn {
            cancelScanTimers()
            connectionState = .disconnected
        }
    }

    func centralManager(_ central: CBCentralManager,
                        didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any],
                        rssi RSSI: NSNumber) {
        // Kept whenever it appears and never cleared, because manufacturer data rides in only SOME
        // of a device's advertising packets — classically the scan response rather than the
        // advertisement — so the first report of a peripheral frequently has none even though later
        // ones do. cstimer's `waitForAdvs` ignores empty ones and keeps listening for the same
        // reason; here the equivalent is accumulating across reports, which is what
        // `CBCentralManagerScanOptionAllowDuplicatesKey` is turned on for.
        if let mfData = advertisementData[CBAdvertisementDataManufacturerDataKey] as? Data,
           advertisementManufacturerData[peripheral.identifier] != mfData {
            let isNew = advertisementManufacturerData[peripheral.identifier] == nil
            advertisementManufacturerData[peripheral.identifier] = mfData
            // Event level for supported cubes only: this is the byte string a MAC-derived key comes
            // out of, so a tester's exported log has to contain it.
            if isNew, let n = peripheral.name, Self.driverType(forName: n) != nil {
                log("  adv manufacturerData for \(n): \(HexDump.string([UInt8](mfData)))")
            }
        }

        // Verbose-gated AND once per device: the scan is unfiltered and reports duplicates, so this
        // would otherwise fire for every advertising packet from every BLE device in range.
        if loggedAdvertisers.insert(peripheral.identifier).inserted {
            DebugLog.packet("Discovered: '\(peripheral.name ?? "(no name)")' RSSI=\(RSSI)")
        }

        guard let n = peripheral.name, Self.driverType(forName: n) != nil else { return }

        if !discoveredDevices.contains(where: { $0.identifier == peripheral.identifier }) {
            log("✓ Added supported device: \(n)")
            logAdvertisement(advertisementData)
            discoveredDevices.append(peripheral)
        }
    }

    /// Dumps the parts of a supported cube's advertisement that could carry its Bluetooth MAC.
    /// iOS never exposes a peripheral's real address (`identifier` is a host-generated UUID), so a
    /// MAC-derived encryption key can only be recovered without guessing if the cube volunteers it
    /// — GAN cubes put it in manufacturer data, and whether Moyu/Qiyi do is unknown. Logged once
    /// per cube at event level, so a tester's exported diagnostics log answers this for hardware
    /// nobody here owns. Read-only: nothing is written to the cube.
    private func logAdvertisement(_ advertisementData: [String: Any]) {
        if let mfData = advertisementData[CBAdvertisementDataManufacturerDataKey] as? Data {
            log("  adv manufacturerData: \(HexDump.string([UInt8](mfData)))")
        } else {
            log("  adv manufacturerData: (none)")
        }
        if let serviceData = advertisementData[CBAdvertisementDataServiceDataKey] as? [CBUUID: Data] {
            for (uuid, value) in serviceData {
                log("  adv serviceData \(uuid.uuidString): \(HexDump.string([UInt8](value)))")
            }
        }
        if let uuids = advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID] {
            log("  adv services: \(uuids.map { $0.uuidString }.joined(separator: ", "))")
        }
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        log("Connected to \(peripheral.name ?? "?")")
        peripheral.delegate = self
        peripheral.discoverServices(nil)
        connectionState = .connected(deviceName: peripheral.name ?? "Unknown")
    }

    func centralManager(_ central: CBCentralManager,
                        didFailToConnect peripheral: CBPeripheral, error: Error?) {
        let msg = error?.localizedDescription ?? "unknown error"
        log("Failed to connect: \(msg)")
        connectionState = .error(msg)
    }

    func centralManager(_ central: CBCentralManager,
                        didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        log("Disconnected: \(error?.localizedDescription ?? "clean")")
        connectionState = .disconnected
        driver?.clear()
        driver                  = nil
        self.peripheral          = nil
        gyroEnabled              = false
        pendingGyroPrompt        = false
        pendingMACEntry          = false
        macEntryIsRequired       = false
    }
}

// MARK: - CBPeripheralDelegate

extension BluetoothManager: CBPeripheralDelegate {
    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        if let e = error { log("discoverServices error: \(e)"); return }
        guard let services = peripheral.services else { log("No services found"); return }
        log("Services found: \(services.map { $0.uuid.uuidString })")
        driver?.didDiscoverServices(services, peripheral: peripheral)

        // Drivers only ever discover their own service, so nothing else the cube publishes is
        // seen. Device Information (0x180A) in particular sometimes carries the MAC as a serial
        // number — which would end the guessing for Moyu and the manual prompt for GAN/Qiyi.
        // Discovering and reading these is read-only; the driver is never told about them.
        for service in services where isAuxiliaryService(service) {
            peripheral.discoverCharacteristics(nil, for: service)
        }
    }

    /// A service the connected driver did not declare — enumerated for diagnostics only.
    private func isAuxiliaryService(_ service: CBService) -> Bool {
        guard let driver else { return false }
        return !type(of: driver).serviceUUIDs.contains(service.uuid)
    }

    func peripheral(_ peripheral: CBPeripheral,
                    didDiscoverCharacteristicsFor service: CBService,
                    error: Error?) {
        if let e = error { log("discoverCharacteristics error: \(e)"); return }
        guard let chars = service.characteristics else { return }
        let described = chars.map { "\($0.uuid.uuidString)[\(Self.propertyDescription($0.properties))]" }
        log("Characteristics of \(service.uuid.uuidString): \(described.joined(separator: ", "))")

        guard !isAuxiliaryService(service) else {
            for char in chars where char.properties.contains(.read) {
                peripheral.readValue(for: char)
            }
            return
        }
        driver?.didDiscoverCharacteristics(chars, for: service, peripheral: peripheral)
    }

    private static func propertyDescription(_ p: CBCharacteristicProperties) -> String {
        var parts: [String] = []
        if p.contains(.read)                 { parts.append("read") }
        if p.contains(.write)                { parts.append("write") }
        if p.contains(.writeWithoutResponse) { parts.append("writeNR") }
        if p.contains(.notify)               { parts.append("notify") }
        if p.contains(.indicate)             { parts.append("indicate") }
        return parts.joined(separator: "|")
    }

    func peripheral(_ peripheral: CBPeripheral,
                    didUpdateValueFor characteristic: CBCharacteristic,
                    error: Error?) {
        if let e = error { log("didUpdateValue error: \(e)"); return }
        guard let data = characteristic.value else { return }
        if let service = characteristic.service, isAuxiliaryService(service) {
            logAuxiliaryValue(characteristic, data: data)
            return
        }
        driver?.didUpdateValue(data, for: characteristic, peripheral: peripheral)
    }

    /// One read of a characteristic outside the driver's own service — hex, plus the text if it is
    /// printable (Device Information values are strings, and a MAC would show up as one).
    private func logAuxiliaryValue(_ characteristic: CBCharacteristic, data: Data) {
        var line = "  aux \(characteristic.uuid.uuidString) = \(HexDump.string([UInt8](data)))"
        if let text = String(data: data, encoding: .utf8), !text.isEmpty,
           text.unicodeScalars.allSatisfy({ $0.value >= 32 && $0.value < 127 }) {
            line += " \"\(text)\""
        }
        log(line)
    }

    func peripheral(_ peripheral: CBPeripheral,
                    didUpdateNotificationStateFor characteristic: CBCharacteristic,
                    error: Error?) {
        if let e = error { log("notification state error: \(e)"); return }
        log("Notification state for \(characteristic.uuid): \(characteristic.isNotifying)")
        guard let service = characteristic.service, !isAuxiliaryService(service) else { return }
        driver?.didUpdateNotificationState(for: characteristic, peripheral: peripheral)
    }

    /// Only `.withResponse` writes reach this. Success is logged as well as failure: a completion
    /// here is the ATT-level acknowledgement, i.e. proof the bytes actually reached the cube — which
    /// is the difference between "the cube ignored our request" and "the request never landed", and
    /// nothing else in the log distinguishes those two.
    func peripheral(_ peripheral: CBPeripheral,
                    didWriteValueFor characteristic: CBCharacteristic,
                    error: Error?) {
        if let e = error {
            log("⚠️ writeValue error on \(characteristic.uuid): \(e.localizedDescription)")
        } else {
            log("✓ write acknowledged by \(characteristic.uuid)")
        }
    }
}
