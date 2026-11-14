import CoreBluetooth
import Foundation

/// Driver for the Moyu Weilong AI v10 ("WCU_MY32_..." BLE name), the cube this app originally
/// shipped with. Ported 1:1 from the previous `BluetoothManager` implementation.
final class MoyuCubeDriver: CubeDriver {
    static let namePrefixes = ["WCU"]
    static var serviceUUIDs: [CBUUID] { [serviceUUID] }
    let supportsGyro = true
    /// The cube's real MAC normally comes from its advertisement (`setAdvertisementManufacturerData`),
    /// and only the last two bytes of the fallback are actually known — the device name carries
    /// those, the other four are guessed. A beta tester's cube matched no guess, so manual entry is
    /// a genuine escape hatch here, not just a convenience.
    let usesManualMAC = true
    weak var delegate: CubeDriverDelegate?

    private static let serviceUUID   = CBUUID(string: "0783b03e-7735-b5a0-1760-a305d2795cb0")
    private static let readCharUUID  = CBUUID(string: "0783b03e-7735-b5a0-1760-a305d2795cb1")
    private static let writeCharUUID = CBUUID(string: "0783b03e-7735-b5a0-1760-a305d2795cb2")

    private var deviceName: String?
    /// A MAC the user entered by hand (this connection or a previous one), which outranks every
    /// prefix guessed from the device name.
    private var manualMAC: String?
    /// The MAC read out of the cube's own BLE advertisement, if it carried manufacturer data.
    /// This is the route cstimer uses and the only one that is *measured* rather than guessed.
    private var advertisedMAC: String?
    private weak var peripheral: CBPeripheral?
    private var readCharacteristic: CBCharacteristic?
    private var writeCharacteristic: CBCharacteristic?

    private var aesKey: [UInt8] = []
    private var aesIV:  [UInt8] = []
    private var aesMAC: String = ""
    private var keyInitialized = false

    #if DEBUG
    /// Test hook: encrypt and LOG every outbound request but never put it on the wire.
    ///
    /// This is what makes the wrong-prefix experiment safe. Connecting with a deliberately bad
    /// prefix otherwise means the connect handshake encrypts three opcodes into bytes the cube
    /// decrypts with its real key into an arbitrary opcode with arbitrary arguments — the exact
    /// channel this hardware is reported to be brickable through. With this on, the same run still
    /// produces the full plaintext/ciphertext dump for every write, and the cube receives nothing.
    static var debugSuppressAllWrites = false
    #endif

    // MARK: Key confirmation & MAC discovery
    //
    // The cube's AES key comes from its Bluetooth MAC, which iOS never exposes as such. Three
    // sources, in the order `initKeys` tries them: a MAC the user typed, the MAC the cube itself
    // advertises in its manufacturer data (`setAdvertisementManufacturerData` — cstimer's route and
    // the only measured one), and, last, the device name plus a guessed 4-byte prefix.
    //
    // A wrong key makes INBOUND packets decode to noise, which is harmless — but it also makes every
    // OUTBOUND write encrypt to noise, and the cube decrypts that with its real key into an
    // arbitrary opcode carrying arbitrary arguments. This hardware is reported to be brickable
    // through exactly that channel, so writes stay suppressed until packets prove the key.
    //
    // Proof comes from `runKeyDiscovery`, which decrypts every packet under every surviving
    // candidate and adopts whichever produces a payload noise could not fake — a handshake reply
    // carrying the cube's own name or a valid 48-facelet state, or failing those a pair of move
    // packets obeying the protocol's buffer-shift rule.
    //
    // The gate fails OPEN for reading and CLOSED for writing, and that split is the whole point.
    // Parsing a packet cannot hurt the cube, so moves are reported from the first packet; what waits
    // for proof is `sendRequest` (the battery and gyro writes the UI can trigger) and the gyro
    // prompt, whose answer writes. Gating the READ side too is what made a connected cube report
    // nothing at all — see `sendInitialRequests`.
    //
    // What a purely passive oracle CANNOT do is find a key on a cube that reports nothing until it
    // is spoken to intelligibly, which is this one: no packets, no evidence, nothing to adopt. That
    // is why `attemptHandshake` rotates the candidate key across its retries, and why an exhausted
    // rotation asks the user for the MAC instead of leaving them with a cube that connects and
    // does nothing (`handshakeExhausted`).
    private var keyConfirmed = false
    private var unconfirmedPacketCount = 0
    private var didWarnUnconfirmed = false
    /// One MAC prompt per connection, whichever failure raised it.
    private var didRequestManualMAC = false

    /// One candidate MAC prefix's derived key, plus the oracle state it has accumulated.
    ///
    /// The prefix is guessed from the device name and only the last two bytes of the MAC are
    /// actually known, so instead of betting on one 4th byte the driver derives a key per
    /// `AESHelper.moyuMACPrefixCandidates` entry and runs the same shift-rule oracle over all of
    /// them in parallel. Whichever one two consistent move packets prove becomes the real key.
    /// This is pure decryption of packets the cube sent anyway — nothing is written per candidate.
    private struct KeyCandidate {
        let mac: String
        let key: [UInt8]
        let iv: [UInt8]
        /// The last structurally-valid move packet this candidate saw, for the pair check.
        var lastMovePacket: (moveCnt: Int, slots: [Int])?
    }

    /// Candidates still in the running; emptied once one is adopted. Index 0 is the active key
    /// until then — it is the one `sendInitialRequests` encrypts the handshake with.
    private var candidates: [KeyCandidate] = []

    /// Noise packets to tolerate before saying so in the log.
    private static let unconfirmedWarningThreshold = 20

    /// Inbound packets seen since this connection was set up, for the silence watchdog below.
    private var packetsReceived = 0

    /// Guards the handshake against going out twice — it is driven by whichever of
    /// `didUpdateNotificationState` and the timeout fallback happens first.
    private var didSendInitialRequests = false

    /// How long to wait for the subscription to be confirmed before sending the handshake anyway.
    private static let notifyConfirmationTimeout: TimeInterval = 2

    // MARK: Handshake retries
    //
    // The cube does NOT stream unprompted. This was established the hard way: with the three
    // requests sent immediately after `setNotifyValue`, the cube answered nothing AND reported no
    // moves however much it was turned; delaying them a few seconds made both work. So the
    // handshake is what starts move reporting, and a handshake the cube ignores means a cube that
    // is connected, subscribed and permanently mute. (Earlier comments here claimed move packets
    // were unsolicited. That was wrong — corrected against real hardware, August 2026.)
    //
    // A fixed delay was the experiment that proved it, and it is the wrong shape for shipping: it
    // costs every user those seconds whether or not their cube needs them. Retrying does the same
    // job without the tax — send immediately, and if the cube is still silent, send again. Any
    // inbound packet stops the retries, since that is the cube talking.

    /// Gap between the three requests within one attempt. Small, but not zero: the original
    /// back-to-back burst is one of the two things a cube that ignores the handshake might be
    /// objecting to (the other being how soon after the CCCD write it arrives).
    private static let handshakeGap: TimeInterval = 0.2

    /// How long to wait for a packet before re-sending the whole handshake.
    private static let handshakeRetryInterval: TimeInterval = 1.0

    /// Attempts before giving up. The empirical fixed delay that worked was ~3-5 s in, so this
    /// covers that window with room to spare.
    private static let handshakeMaxAttempts = 6

    private var handshakeAttempts = 0

    /// The real limit, raised by `initKeys` when there are more candidate keys than attempts —
    /// each attempt encrypts with the next candidate, so every candidate must get a turn.
    private var handshakeAttemptLimit = MoyuCubeDriver.handshakeMaxAttempts

    /// How long after subscribing to say so if the cube has sent nothing at all.
    ///
    /// "Connects, then reports no moves" is this app's likeliest field failure, and it has two
    /// completely different causes that otherwise look identical in a log: the cube is streaming
    /// packets nobody can decrypt (wrong key — every packet still logs a decode line), or the cube
    /// is streaming nothing at all (it never started notifying, or a bad write silenced it). Only
    /// the second produces a *silent* log, which reads exactly like a log that was simply cut short.
    private static let silenceWatchdogDelay: TimeInterval = 2

    /// When the watchdog actually fires, measured from subscribing: after every handshake attempt
    /// has had its chance, or it would report silence while requests were still going out. Reads the
    /// per-connection limit rather than the constant, since one attempt per candidate key can push
    /// the budget past `handshakeMaxAttempts`.
    private var silenceWatchdogDeadline: TimeInterval {
        Self.notifyConfirmationTimeout
            + Double(handshakeAttemptLimit) * Self.handshakeRetryInterval
            + Self.silenceWatchdogDelay
    }

    private var prevMoveCnt: Int = -1

    // Local mirror of the hardware's 5-slot rolling buffer.
    // localHwBuffer[0] = rawIdx of the most recent move we processed, [4] = oldest.
    private var localHwBuffer: [Int] = Array(repeating: -1, count: 5)

    // Hardware (Moyu BLE) reports faces in WCA standard orientation: green-front, white-top.
    // pair = rawIdx >> 1 : 0=F,1=B,2=U,3=D,4=L,5=R (see CubeDriver doc / BluetoothManager for the
    // full user-orientation mapping — that mapping is applied centrally by BluetoothManager from
    // the canonical wcaIndex this driver emits, so this driver only needs to emit raw wcaIndex).

    private var gyroDisableRequestedAt: Date?
    private let gyroDisableGracePeriod: TimeInterval = 2.0
    private var hasPromptedGyro = false
    private var gyroUserControlled = false
    private(set) var gyroEnabled = false

    init() {}

    func setDeviceName(_ name: String) {
        deviceName = name
        initKeys()
    }

    /// The cube's real MAC, straight out of its advertisement — the same source cstimer's
    /// `moyu32cube.js` reads, and the reason this driver no longer has to guess.
    ///
    /// The whole complication on cstimer's side is a Web Bluetooth artifact: a page only receives
    /// manufacturer data for company ids (CICs) it declared up front, the CIC here is derived from
    /// the cube's bound account id (0x0000 when unbound), and declaring 0x0000 used to crash
    /// Chromium — which is what cstimer commit 13babe21 finally re-enabled. CoreBluetooth has none
    /// of that: it hands over the whole blob, company id included, whatever that id is. So this is
    /// simply the same six bytes, read directly.
    func setAdvertisementManufacturerData(_ data: Data?) {
        guard let data else { return }
        guard let mac = AESHelper.macFromManufacturerData(data) else {
            delegate?.driver(self, log: """
                Advertisement manufacturer data is \(data.count) bytes — too short to carry a MAC; \
                falling back to the device name
                """)
            return
        }
        advertisedMAC = mac
        delegate?.driver(self, log: "Advertised MAC \(mac) (from manufacturer data \(HexDump.string([UInt8](data))))")
        initKeys()
    }

    /// A MAC established on a previous connection — typed by the user, or proven by the oracle and
    /// remembered through `didConfirmMAC`. It leads the candidate list, so it is what the first
    /// handshake attempt is encrypted with.
    func setStoredMAC(_ mac: String?) {
        guard let mac, let normalized = AESHelper.normalizedMAC(mac) else { return }
        manualMAC = normalized
        delegate?.driver(self, log: "Using manually entered MAC \(normalized)")
        initKeys()
    }

    /// The user typed a MAC while connected. Re-key from it immediately and start the connection
    /// over: the handshake is re-sent with the new key, and the move baseline is dropped because
    /// anything decoded under the old one may have been noise.
    ///
    /// It does NOT bypass the confirmation gate. A typed MAC is a claim, and the same two-move-packet
    /// oracle still has to prove it before UI writes are allowed — the brick risk a wrong key
    /// carries is identical whether the wrong key was guessed or typed. If the oracle then proves a
    /// *different* candidate, that one wins: it is evidence, and the typed value is not.
    func provideManualMAC(_ mac: String) {
        guard let normalized = AESHelper.normalizedMAC(mac) else {
            delegate?.driver(self, log: "⚠️ Could not parse MAC '\(mac)' — expected aa:bb:cc:dd:ee:ff")
            return
        }
        manualMAC = normalized
        keyConfirmed = false
        unconfirmedPacketCount = 0
        didWarnUnconfirmed = false
        // A typed MAC that turns out to be wrong should be able to raise the prompt again — the
        // user has just demonstrated they can act on it.
        didRequestManualMAC = false
        prevMoveCnt = -1
        localHwBuffer = Array(repeating: -1, count: 5)
        initKeys()
        delegate?.driver(self, log: "→ Re-keyed from manually entered MAC \(normalized)")
        didSendInitialRequests = false
        sendInitialRequests()
    }

    /// Builds the candidate list, best evidence first:
    ///
    /// 1. a MAC the **user** typed (this connection or a previous one) — an explicit override beats
    ///    anything the app worked out for itself, and is the only route to a MAC no other source
    ///    produces (a cube whose name doesn't parse, or whose prefix is nothing like the guesses);
    /// 2. the MAC the cube **advertised** — measured, not guessed, but still best-effort on iOS
    ///    (CoreBluetooth concatenates every manufacturer-data structure into one blob);
    /// 3. the **name-derived** guesses, which are the last resort they always were.
    ///
    /// cstimer orders 2 above 1, because it has no way to tell a wrong MAC from a right one and so
    /// must prefer the measurement. This driver can: a stale stored MAC that fails simply loses the
    /// handshake rotation to the advertised one and then loses the oracle to it too, so honouring
    /// the user's override costs one handshake attempt and never a working setup.
    private func initKeys() {
        var macs: [String] = []
        for mac in [manualMAC, advertisedMAC].compactMap({ $0 }) where !macs.contains(mac) {
            macs.append(mac)
        }
        for mac in deviceName.map({ AESHelper.moyuMACCandidates(forDeviceName: $0) }) ?? [] where !macs.contains(mac) {
            macs.append(mac)
        }
        guard !macs.isEmpty else {
            delegate?.driver(self, log: """
                ⚠️ Cannot derive MAC from name '\(deviceName ?? "?")' (expected WCU_MY32_XXYY), the \
                advertisement carried none, and none was entered manually — enter one with \
                "Enter Cube MAC Manually"
                """)
            return
        }
        candidates = macs.compactMap { mac in
            guard let macBytes = AESHelper.parseMAC(mac) else {
                delegate?.driver(self, log: "⚠️ MAC parse failed for '\(mac)'")
                return nil
            }
            let keyiv = AESHelper.deriveKeyAndIV(macBytes: macBytes)
            return KeyCandidate(mac: mac, key: keyiv.key, iv: keyiv.iv)
        }
        guard !candidates.isEmpty else { return }
        // Every candidate gets its turn at encrypting the handshake, so the retry budget must be at
        // least long enough to reach the last one.
        handshakeAttemptLimit = max(Self.handshakeMaxAttempts, candidates.count)
        useCandidate(at: 0)
        keyInitialized = true
        delegate?.driver(self, log: """
            AES key initialised from MAC \(aesMAC) \
            (key \(HexDump.string(aesKey)), iv \(HexDump.string(aesIV))); \
            also trying \(candidates.dropFirst().map(\.mac).joined(separator: ", "))
            """)
    }

    /// Makes a candidate the *active* key — the one packets are dispatched with and, more to the
    /// point, the one `sendRequest` encrypts with. Does not confirm anything; see `adoptCandidate`.
    private func useCandidate(at index: Int) {
        guard candidates.indices.contains(index) else { return }
        aesKey = candidates[index].key
        aesIV  = candidates[index].iv
        aesMAC = candidates[index].mac
    }

    // MARK: - Connection setup

    func didDiscoverServices(_ services: [CBService], peripheral: CBPeripheral) {
        self.peripheral = peripheral
        for service in services where service.uuid == Self.serviceUUID {
            delegate?.driver(self, log: "✓ Found Moyu service, discovering characteristics…")
            peripheral.discoverCharacteristics([Self.readCharUUID, Self.writeCharUUID], for: service)
        }
    }

    func didDiscoverCharacteristics(_ characteristics: [CBCharacteristic], for service: CBService, peripheral: CBPeripheral) {
        for char in characteristics {
            if char.uuid == Self.readCharUUID {
                readCharacteristic = char
                delegate?.driver(self, log: """
                    ✓ readChar found — notify \(char.properties.contains(.notify)), \
                    indicate \(char.properties.contains(.indicate))
                    """)
            }
            if char.uuid == Self.writeCharUUID {
                writeCharacteristic = char
                delegate?.driver(self, log: """
                    ✓ writeChar found — write \(char.properties.contains(.write)), \
                    writeNR \(char.properties.contains(.writeWithoutResponse))
                    """)
            }
        }
        guard let rc = readCharacteristic else {
            delegate?.driver(self, log: "⚠️ readCharacteristic not found!")
            sendInitialRequests()
            return
        }
        peripheral.setNotifyValue(true, for: rc)
        delegate?.driver(self, log: "→ Subscribing to notifications…")
        startSilenceWatchdog()
        // The handshake waits for `didUpdateNotificationState` — see `sendInitialRequests`. If that
        // callback never comes (or comes with isNotifying false), send anyway rather than sitting
        // there mute: an unanswered handshake is a worse failure than an early one.
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.notifyConfirmationTimeout) { [weak self] in
            guard let self, !self.didSendInitialRequests, self.readCharacteristic != nil else { return }
            self.delegate?.driver(self, log: """
                ⚠️ Notifications not confirmed after \(Self.notifyConfirmationTimeout)s — \
                sending the handshake anyway
                """)
            self.sendInitialRequests()
        }
    }

    func didUpdateNotificationState(for characteristic: CBCharacteristic, peripheral: CBPeripheral) {
        guard characteristic.uuid == Self.readCharUUID, characteristic.isNotifying else { return }
        sendInitialRequests()
    }

    /// Says so in the log if the cube has sent nothing at all a few seconds after subscribing —
    /// see `silenceWatchdogDelay` for why an empty log is worth one explicit line.
    private func startSilenceWatchdog() {
        let deadline = silenceWatchdogDeadline
        DispatchQueue.main.asyncAfter(deadline: .now() + deadline) { [weak self] in
            guard let self, self.readCharacteristic != nil else { return }
            guard self.packetsReceived == 0 else {
                self.delegate?.driver(self, log: """
                    \(self.packetsReceived) packets received in the first \
                    \(Int(deadline))s\
                    \(self.keyConfirmed ? "" : " — key still unconfirmed")
                    """)
                return
            }
            self.delegate?.driver(self, log: """
                ⚠️ No packets at all \(Int(deadline))s after subscribing\
                \(self.didSendInitialRequests ? ", and the cube answered no handshake attempt under any candidate MAC" : " (handshake was never sent)"). \
                Nothing has been decrypted, so nothing here points at a wrong key directly — but on \
                this hardware it is still the likeliest cause, because the cube reports nothing \
                until it receives a handshake it can decrypt. Check the cube's real MAC first, then \
                whether the writes were acknowledged and readChar really advertises notify.
                """)
        }
    }

    /// The connect handshake, sent BEFORE the key is confirmed — three fixed opcodes, the same ones
    /// this app has sent every WCU cube on connect since it shipped.
    ///
    /// Withholding them until inbound packets proved the key looked free and was not:
    ///
    /// * The status reply (type 163) is what anchors `prevMoveCnt`. Without it the baseline can
    ///   only come from the first move packet, which `handleMovePacket` then consumes — so that
    ///   move is lost, and in the Solve tab a lost move leaves the tracked state permanently one
    ///   move off the physical cube.
    /// * Worse, it is circular: the only remaining oracle is packets the cube sends unprompted, so
    ///   a cube that waits to be spoken to is never spoken to. Connected, silent, forever.
    ///
    /// Sending them unconditionally bounds what a wrong key can put on the wire to constant
    /// requests — three per candidate key, see `attemptHandshake` — instead of the unbounded stream
    /// of UI-triggered writes, and `sendRequest` still enforces that second part.
    ///
    /// They are sent from `didUpdateNotificationState`, NOT from `didDiscoverCharacteristics`.
    /// `setNotifyValue(true)` is a CCCD write with its own round trip, and these three requests
    /// used to go out inside that window — so each reply (161/163/164) raced a subscription that
    /// was not yet in effect, and a reply that lands first is delivered to nobody. That costs the
    /// type-163 status reply, which anchors `prevMoveCnt` without consuming a real move and is also
    /// the packet that proves the key (`isPlausibleFaceletState`). It costs move packets too: this
    /// cube does not stream unprompted, so a handshake nobody heard means a cube that reports
    /// nothing at all.
    private func sendInitialRequests() {
        guard !didSendInitialRequests else { return }
        didSendInitialRequests = true
        handshakeAttempts = 0
        attemptHandshake()
    }

    /// Sends the three requests, then schedules itself again if the cube is still silent — each
    /// attempt encrypted with the next candidate key, until one of them makes the cube talk.
    ///
    /// The rotation is what a passive oracle cannot do. Prefix discovery only ever *watched* packets
    /// the cube volunteered, which is useless on hardware that volunteers nothing: a handshake the
    /// cube can't decrypt leaves it connected, subscribed and permanently mute, so no packet ever
    /// arrives for any candidate to be proven by. That is a beta tester's cube exactly — connected,
    /// no moves, working the moment its real MAC was typed in — and no amount of read-side cleverness
    /// could have saved it.
    ///
    /// The cost is real and bounded: a wrong key turns each of the three fixed opcodes into an
    /// arbitrary opcode with arbitrary arguments, on hardware reported to be brickable through that
    /// channel. Before this it was 3 such writes (candidate 0 only); now it is at worst 3 per
    /// candidate, all still constant plaintexts, and it stops the instant the cube answers anything.
    /// That ceiling is the reason `moyuMACPrefixCandidates` must stay a short list.
    private func attemptHandshake() {
        // `clear()` nils this on disconnect, which is what cancels a pending retry.
        guard writeCharacteristic != nil else { return }
        // Any packet at all means the cube is talking, so the retries stop — but only the RETRIES.
        // The first attempt of a round always goes out, because `adoptCandidate` and
        // `provideManualMAC` start a fresh round precisely when packets are already flowing: the
        // earlier handshake was encrypted with a key the cube couldn't read.
        if handshakeAttempts > 0, packetsReceived > 0 { return }
        guard handshakeAttempts < handshakeAttemptLimit else {
            handshakeExhausted()
            return
        }
        // Next candidate's turn. Skipped once the key is proven — re-sends after `adoptCandidate`
        // and `provideManualMAC` must use the key that was just established, not walk past it.
        if !keyConfirmed, !candidates.isEmpty {
            useCandidate(at: handshakeAttempts % candidates.count)
        }
        handshakeAttempts += 1
        if handshakeAttempts > 1 {
            delegate?.driver(self, log: "→ Handshake attempt \(handshakeAttempts) with MAC \(aesMAC) — no packets yet")
        }
        for (i, opcode) in [161, 163, 164].enumerated() {
            guard i > 0 else {
                sendSimpleRequest(opcode: UInt8(opcode), requiresConfirmedKey: false)
                continue
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + Double(i) * Self.handshakeGap) { [weak self] in
                guard let self, self.writeCharacteristic != nil else { return }
                self.sendSimpleRequest(opcode: UInt8(opcode), requiresConfirmedKey: false)
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.handshakeRetryInterval) { [weak self] in
            self?.attemptHandshake()
        }
    }

    /// Every candidate has now been spoken to and the cube has said nothing back. On this hardware
    /// that is a key problem until proven otherwise — the cube only starts reporting once it can
    /// decrypt the handshake — so ask for the MAC rather than leaving the user with a cube that
    /// connects and does nothing. (The tester who hit this had to work that out unaided.)
    private func handshakeExhausted() {
        delegate?.driver(self, log: """
            ⚠️ Cube answered none of \(handshakeAttemptLimit) handshake attempts, across every \
            candidate MAC (\(candidates.map(\.mac).joined(separator: ", "))), and has sent nothing. \
            This cube's MAC is none of them: it will not report moves until it receives a handshake \
            it can decrypt.
            """)
        requestManualMAC()
    }

    /// Asks the UI for the cube's real MAC, once per connection. `advertisedMAC` prefills the field
    /// when there is one — it is the closest thing to a measurement available, and a user comparing
    /// it against a BLE scanner only has to confirm rather than transcribe.
    private func requestManualMAC() {
        guard !didRequestManualMAC else { return }
        didRequestManualMAC = true
        delegate?.driverNeedsManualMAC(self, suggested: advertisedMAC ?? candidates.first?.mac)
    }

    // MARK: - Sending requests

    /// Returns whether the request actually went out — callers that mirror cube state optimistically
    /// (the gyro toggle) must not do so when the write was suppressed.
    @discardableResult
    private func sendRequest(_ req: [UInt8], requiresConfirmedKey: Bool = true) -> Bool {
        // Single choke point for every write, including the ones the UI can trigger
        // (`requestBattery`, `setGyroscopeEnabled`). An unconfirmed key means the cube would
        // receive a random opcode, so nothing goes out. The connect handshake is the one
        // exception and passes `requiresConfirmedKey: false` — see `sendInitialRequests`.
        guard keyConfirmed || !requiresConfirmedKey else {
            delegate?.driver(self, log: """
                ⚠️ Write suppressed — AES key not confirmed for this cube; \
                would have sent opcode \(req.first.map { "0x" + HexDump.string([$0]) } ?? "?") \
                plain \(HexDump.string(req))
                """)
            return false
        }
        guard let encrypted = AESHelper.encrypt(req, key: aesKey, iv: aesIV) else {
            delegate?.driver(self, log: "⚠️ sendRequest: encryption failed")
            return false
        }
        // Event level, so this reaches an exported diagnostics log from a TestFlight build. Writes
        // are rare (three on connect, then only battery/gyro), so this is not a per-packet path.
        // Both forms are logged because only the pair identifies the key that was actually used:
        // the plaintext is a constant, the ciphertext is entirely a function of the derived key/iv.
        delegate?.driver(self, log: """
            → write opcode \(req.first.map { "0x" + HexDump.string([$0]) } ?? "?") \
            plain \(HexDump.string(req)) enc \(HexDump.string(encrypted)) \
            [mac \(aesMAC), key \(HexDump.string(aesKey)), iv \(HexDump.string(aesIV)), \
            confirmed \(keyConfirmed)]
            """)
        #if DEBUG
        if Self.debugSuppressAllWrites {
            delegate?.driver(self, log: "⚠️ Not sent — debugSuppressAllWrites is on")
            return false
        }
        #endif
        guard let char = writeCharacteristic, let p = peripheral else {
            delegate?.driver(self, log: "⚠️ sendRequest: no write characteristic")
            return false
        }
        // Prefer `.withResponse` — its completion callback is the only acknowledgement that the
        // bytes actually reached the cube. But CoreBluetooth silently discards a `.withResponse`
        // write to a characteristic that only declares `writeWithoutResponse`, so honour whatever
        // the cube advertises rather than assuming.
        let type: CBCharacteristicWriteType = char.properties.contains(.write) ? .withResponse : .withoutResponse
        if type == .withoutResponse {
            delegate?.driver(self, log: "writeChar has no .write property — sending without response (unacknowledged)")
        }
        p.writeValue(Data(encrypted), for: char, type: type)
        return true
    }

    private func sendSimpleRequest(opcode: UInt8, requiresConfirmedKey: Bool = true) {
        var req = [UInt8](repeating: 0, count: 20)
        req[0] = opcode
        sendRequest(req, requiresConfirmedKey: requiresConfirmedKey)
    }

    /// The handshake's three opcodes are scheduled directly in `sendInitialRequests`; this is the
    /// battery request the UI can trigger, which is opcode 164 again but gated on a confirmed key.
    func requestBattery() { sendSimpleRequest(opcode: 164) }

    func setGyroscopeEnabled(_ enabled: Bool) {
        var req = [UInt8](repeating: 0, count: 20)
        req[0] = 0xAC
        req[2] = enabled ? 1 : 0
        // The cube has no "gyro disabled" acknowledgement, so this state is optimistic — but only
        // if the request actually left. A suppressed write must not leave the UI claiming the
        // gyroscope was turned off.
        guard sendRequest(req) else { return }
        gyroEnabled = enabled
        gyroUserControlled = true
        gyroDisableRequestedAt = enabled ? nil : Date()
        delegate?.driver(self, didUpdateGyroEnabled: enabled)
        delegate?.driver(self, log: "→ setGyroscopeEnabled(\(enabled))")
    }

    // MARK: - Packet parsing

    func didUpdateValue(_ data: Data, for characteristic: CBCharacteristic, peripheral: CBPeripheral) {
        guard characteristic.uuid == Self.readCharUUID else { return }
        parsePacket([UInt8](data))
    }

    /// Decrypts and dispatches one raw (still-encrypted) on-the-wire packet — the single entry
    /// point that ties packet bytes to delegate callbacks, with no CoreBluetooth dependency.
    /// This is what integration tests should call directly with captured/synthesized raw bytes.
    func parsePacket(_ rawBytes: [UInt8]) {
        packetsReceived += 1
        guard keyInitialized else {
            delegate?.driver(self, log: "⚠️ Packet received but key not initialised")
            return
        }
        // Discovery runs BEFORE the dispatch decrypt, so the packet that proves a candidate is
        // itself decoded with the key it proved rather than with the guess it just replaced.
        if !keyConfirmed { runKeyDiscovery(rawBytes) }
        guard let bytes = AESHelper.decrypt(rawBytes, key: aesKey, iv: aesIV) else {
            delegate?.driver(self, log: "⚠️ Decryption failed for \(rawBytes.count)-byte packet")
            return
        }
        // Only build the hex dump when the user has switched verbose logging on — this runs for
        // every packet the cube sends (continuously, at sensor rate, while its gyroscope is on).
        if delegate?.verboseLogging == true {
            delegate?.driver(self, log: "Moyu raw (encrypted): \(HexDump.string(rawBytes))")
        }

        let msgType = bytes.extractBits(start: 0, count: 8)

        switch msgType {
        case 161:
            // Ported from cstimer's parseData: 8 ASCII name chars, then hardware and software
            // version as byte pairs. Logged at event level — it costs one line per connection and
            // firmware version is the first thing worth knowing about a cube that misbehaves.
            let info = Self.parseCubeInfo(bytes)
            delegate?.driver(self, log: """
                ← CubeInfo: name '\(info.name)' hardware \(info.hardwareVersion) software \(info.softwareVersion)
                """)
        case 163:
            if prevMoveCnt == -1 {
                prevMoveCnt = bytes.extractBits(start: 152, count: 8)
                delegate?.driver(self, log: "← CubeStatus received, baseline moveCnt=\(prevMoveCnt)")
            } else {
                delegate?.driver(self, log: "← CubeStatus received")
            }
            // The facelet state the packet carries is not used — this app anchors to a solved cube
            // via `resetCubeState()` rather than syncing the physical state — but it is worth
            // dumping under verbose, since it is the one packet that proves the key beyond doubt.
            if delegate?.verboseLogging == true {
                delegate?.driver(self, log: "  facelets: \(Self.faceletValues(bytes).map(String.init).joined())")
            }
        case 164:
            let batteryLevel = bytes.extractBits(start: 8, count: 8)
            delegate?.driver(self, didUpdateBattery: batteryLevel)
            delegate?.driver(self, log: "← Battery \(batteryLevel)%")
        case 165:
            handleMovePacket(bytes)
        case 171: // 0xAB — sent by the cube while the gyroscope is enabled
            if let requestedAt = gyroDisableRequestedAt,
               Date().timeIntervalSince(requestedAt) < gyroDisableGracePeriod {
                delegate?.driver(self, log: "← Gyroscope active (0xAB) — ignored, disable in grace period")
            } else {
                if !gyroEnabled {
                    gyroEnabled = true
                    delegate?.driver(self, didUpdateGyroEnabled: true)
                }
                // Verbose-gated: the cube emits 0xAB continuously while its gyroscope is on.
                if delegate?.verboseLogging == true {
                    delegate?.driver(self, log: "← Gyroscope active (0xAB)")
                }
                // Answering the prompt writes to the cube, so it waits for the key like every
                // other write. `hasPromptedGyro` stays false until it is actually shown, so the
                // prompt still appears on the next 0xAB once the key is confirmed.
                if !hasPromptedGyro && !gyroUserControlled && keyConfirmed {
                    hasPromptedGyro = true
                    delegate?.driverRequestsGyroDisablePrompt(self)
                }
            }
        default:
            delegate?.driver(self, log: "← Unknown packet type \(msgType)")
        }
    }

    /// Runs the key oracle over every surviving candidate and adopts the first one that passes.
    ///
    /// Read-only: it decrypts packets the cube sent anyway and never puts a candidate's key on the
    /// wire. What DOES go out per candidate is the handshake, one candidate per attempt — see
    /// `attemptHandshake`, which is the active half of the same search and the half that matters on
    /// a cube that reports nothing until it is spoken to intelligibly.
    private func runKeyDiscovery(_ rawBytes: [UInt8]) {
        var sawPlausiblePacket = false
        for index in candidates.indices {
            guard let bytes = AESHelper.decrypt(rawBytes, key: candidates[index].key, iv: candidates[index].iv) else { continue }
            let msgType = bytes.extractBits(start: 0, count: 8)
            switch evaluateCandidate(&candidates[index], msgType: msgType, bytes: bytes) {
            case .confirmed(let reason):
                adoptCandidate(at: index, reason: reason)
                return
            case .plausible:
                sawPlausiblePacket = true
            case .noise:
                break
            }
        }
        if !sawPlausiblePacket { noteUnconfirmedPacket() }
    }

    private enum CandidateVerdict {
        case confirmed(String)
        case plausible
        case noise
    }

    /// The key oracle: does inbound traffic prove this candidate's AES key, i.e. may it be written with?
    ///
    /// Three tests, any one of which settles it. The two payload tests below (a type-161 reply whose
    /// name matches the advertised one, a type-163 reply whose 48 facelets count out as a cube) fire
    /// on the handshake's own answer, so a working cube's key is proven within a second of connecting.
    /// The third is the fallback for a cube that streams moves without answering: the shift rule the
    /// move protocol guarantees, applied to a PAIR of move packets — the newer packet's 5-slot buffer
    /// must hold the older one's slots shifted by the difference in `moveCnt`.
    ///
    /// What none of them may be is a bare *type* check. A reply type is one byte, so noise claims to
    /// be a reply once every ~85 packets and a cube streaming gyro telemetry produces thousands; an
    /// earlier version accepted exactly that and accumulated it across a session, which made a false
    /// confirmation a matter of time rather than luck. Every test here is on payload structure, and
    /// the weakest of them is ~10⁻⁵ per candidate.
    private func evaluateCandidate(_ candidate: inout KeyCandidate, msgType: Int, bytes: [UInt8]) -> CandidateVerdict {
        // The handshake replies are far better evidence than a move packet, and the old oracle
        // discarded them as noise. Both carry a payload with structure noise cannot fake, and both
        // arrive within a second of connecting — long before the user has turned anything.
        switch msgType {
        case 161 where Self.parseCubeInfo(bytes).name == expectedInfoName:
            // The cube states its own name, and this app already knows it from the BLE
            // advertisement. Eight matching ASCII bytes is ~2⁻⁶⁴ under noise.
            return .confirmed("the cube reported its own name in the handshake reply")
        case 163 where Self.isPlausibleFaceletState(bytes):
            // 48 three-bit facelets: every value a real face (6 of 8 codes) AND exactly eight of
            // each. Noise clears both bars about once in 10¹⁰ packets.
            return .confirmed("the handshake reply decoded to a valid cube state")
        case 161, 163, 164:
            // Right shape, unproven contents. A reply type is one byte, so noise claims to be one
            // every ~85 packets — this is why a bare type check was never enough.
            return .plausible
        default:
            break
        }

        guard msgType == 165 else {
            // 171 is gyro telemetry: plausible, proves nothing, and far too common while the
            // gyroscope streams to count against the noise budget.
            return msgType == 171 ? .plausible : .noise
        }

        let moveCnt = bytes.extractBits(start: 88, count: 8)
        let slots = (0..<5).map { bytes.extractBits(start: 96 + $0 * 5, count: 5) }
        guard slots[0] < 12 else { return .noise }

        let previous = candidate.lastMovePacket
        candidate.lastMovePacket = (moveCnt, slots)
        guard let previous else { return .plausible }

        // At least two slots have to line up, so `diff` is capped well below the buffer width —
        // with nothing left to compare the check would pass on any two packets at all. A wider
        // gap (three-plus notifications lost back to back) simply waits for the next pair.
        let diff = (moveCnt - previous.moveCnt) & 0xFF
        guard (1...3).contains(diff) else { return .plausible }
        for i in 0..<(5 - diff) where slots[i + diff] != previous.slots[i] { return .plausible }
        return .confirmed("two consistent move packets")
    }

    // MARK: Reply payload parsing (ported from cstimer's parseData / parseFacelet)

    /// The name the type-161 reply should carry: the cube reports 8 characters, and the BLE
    /// advertisement's name begins with the same ones ("WCU_MY32_1FB0" → "WCU_MY32").
    private var expectedInfoName: String? {
        guard let deviceName, deviceName.count >= 8 else { return nil }
        return String(deviceName.prefix(8))
    }

    /// Type 161: 8 ASCII name bytes at bits 8-71, then hardware major/minor and software
    /// major/minor as single bytes. Non-printable bytes render as "." so a noise decode is legible
    /// in a log rather than injecting control characters into it.
    private static func parseCubeInfo(_ bytes: [UInt8]) -> (name: String, hardwareVersion: String, softwareVersion: String) {
        let name = (0..<8).map { i -> Character in
            let c = bytes.extractBits(start: 8 + i * 8, count: 8)
            return (0x20...0x7E).contains(c) ? Character(UnicodeScalar(UInt8(c))) : "."
        }
        let field = { (start: Int) in bytes.extractBits(start: start, count: 8) }
        return (String(name),
                "\(field(72)).\(field(80))",
                "\(field(88)).\(field(96))")
    }

    /// Type 163: the 48 facelets at bits 8-151, three bits each, in cstimer's own FBUDLR face order
    /// (`parseFacelet`). Returned raw — this app never uses the physical state, so the values are
    /// only ever logged or structure-checked.
    private static func faceletValues(_ bytes: [UInt8]) -> [Int] {
        (0..<48).map { bytes.extractBits(start: 8 + $0 * 3, count: 3) }
    }

    /// Whether a type-163 payload really is a cube state — the strongest key test in this protocol.
    ///
    /// Two independent constraints: every three-bit code must name a real face (6 of the 8 codes are
    /// valid), and a cube has exactly eight facelets per face. Random bytes clear the first about
    /// once in 10⁶ and both together about once in 10¹⁰, against roughly 1 in 85 for "the type byte
    /// says 163" — which is the entire reason the old oracle refused to trust a single packet and
    /// waited for two move packets instead. Waiting is no longer necessary here, and the difference
    /// matters: this packet is the answer to the connect handshake, so the key is settled before the
    /// user has turned anything, whereas the move-pair rule needs them to turn the cube twice first.
    private static func isPlausibleFaceletState(_ bytes: [UInt8]) -> Bool {
        var counts = [Int](repeating: 0, count: 8)
        for value in faceletValues(bytes) {
            guard value < 6 else { return false }
            counts[value] += 1
        }
        return counts[0..<6].allSatisfy { $0 == 8 }
    }

    private func adoptCandidate(at index: Int, reason: String) {
        let candidate = candidates[index]
        let changedKey = index != 0
        aesKey = candidate.key
        aesIV  = candidate.iv
        aesMAC = candidate.mac
        keyConfirmed = true
        candidates = []
        delegate?.driver(self, log: """
            ✓ AES key confirmed — MAC \(candidate.mac) (\(reason)); writes enabled
            """)
        // Persisted per peripheral, so the next connection starts from a MAC that is *known* rather
        // than repeating the search — and, if this one came from an advertisement, still works on a
        // reconnect where no advertisement was captured.
        delegate?.driver(self, didConfirmMAC: candidate.mac)

        guard changedKey else { return }
        // Everything decoded before this point came out of the wrong key: any moves reported were
        // noise that happened to pass `handleMovePacket`'s validity check, and `prevMoveCnt` is
        // anchored to a counter read out of that noise. Drop both and re-run the handshake, whose
        // type-163 reply re-anchors the baseline without consuming a real move.
        delegate?.driver(self, log: """
            ⚠️ MAC prefix differs from the initial guess — the moves turned during discovery were \
            decoded with the wrong key, so move tracking and the cube state re-anchor here. \
            Solve the cube (or press Reset Cube) if the two disagree.
            """)
        prevMoveCnt = -1
        localHwBuffer = Array(repeating: -1, count: 5)
        delegate?.driverRequestsStateReset(self)
        didSendInitialRequests = false // the first handshake was encrypted with the wrong key
        handshakeAttempts = 0
        sendInitialRequests()
    }

    private func noteUnconfirmedPacket() {
        unconfirmedPacketCount += 1
        guard !didWarnUnconfirmed, unconfirmedPacketCount >= Self.unconfirmedWarningThreshold else { return }
        didWarnUnconfirmed = true
        delegate?.driver(self, log: """
            ⚠️ \(unconfirmedPacketCount) packets decoded to noise for '\(deviceName ?? "?")' under \
            every candidate MAC (\(candidates.map(\.mac).joined(separator: ", "))) — this cube's \
            MAC is none of them. Moves it reports will be nonsense, and nothing further will be \
            sent to it.
            """)
        // The other way this cube ends up unusable: it streams, but nothing decodes. The handshake
        // rotation can't help — its retries stop as soon as any packet arrives — so this is the
        // path's own dead end, and it gets the same prompt.
        requestManualMAC()
    }

    private func handleMovePacket(_ bytes: [UInt8]) {
        let moveCnt = bytes.extractBits(start: 88, count: 8)

        var hwBuffer: [Int] = Array(repeating: 0, count: 5)
        var invalidMove = false
        for i in 0..<5 {
            let m = bytes.extractBits(start: 96 + i * 5, count: 5)
            if m >= 12 {
                invalidMove = true
                hwBuffer[i] = 0
            } else {
                hwBuffer[i] = m
            }
        }

        // A packet whose buffer isn't fully valid is dropped BEFORE the baseline is read, exactly as
        // cstimer does (`invalidMove` skips `updateMoveTimes`, which is the only thing that advances
        // `prevMoveCnt`). This driver used to advance the baseline anyway, which turned "ignore this
        // packet" into "forget the moves it described": the next good packet computed its `moveDiff`
        // from the skipped counter and reported only what happened since. Leaving the baseline where
        // it is means those moves come back in the next packet's diff, which is the entire purpose
        // of the 5-slot rolling buffer.
        if invalidMove {
            delegate?.driver(self, log: """
                ⚠️ Packet skipped — invalid slot(s) in hw buffer (moveCnt=\(moveCnt), \
                baseline stays \(prevMoveCnt))
                """)
            return
        }

        guard prevMoveCnt != -1 else {
            prevMoveCnt = moveCnt
            localHwBuffer = hwBuffer
            delegate?.driver(self, log: "Move: first packet, baseline moveCnt=\(moveCnt)")
            return
        }
        guard moveCnt != prevMoveCnt else { return }

        let moveDiff = (moveCnt - prevMoveCnt) & 0xFF

        if moveDiff <= 5 {
            var mismatchDesc: [String] = []
            for i in 0..<(5 - moveDiff) {
                let hwVal    = hwBuffer[i + moveDiff]
                let localVal = localHwBuffer[i]
                if localVal >= 0 && hwVal != localVal {
                    mismatchDesc.append("slot\(i+moveDiff): hw=\(hwVal) local=\(localVal)")
                }
            }
            if !mismatchDesc.isEmpty {
                delegate?.driver(self, log: "⚠️ Buffer mismatch — \(mismatchDesc.joined(separator: ", "))")
            }
        } else {
            delegate?.driver(self, log: "⚠️ moveDiff=\(moveDiff) > 5: cannot recover all missed moves")
        }

        let movesToApply = min(moveDiff, 5)
        var wcaIndices: [Int] = []
        for i in stride(from: movesToApply - 1, through: 0, by: -1) {
            wcaIndices.append(hwBuffer[i])
        }
        if !wcaIndices.isEmpty {
            delegate?.driver(self, didDecodeMoves: wcaIndices)
        }

        localHwBuffer = hwBuffer
        prevMoveCnt = moveCnt
    }

    func clear() {
        peripheral = nil
        readCharacteristic = nil
        writeCharacteristic = nil
        keyInitialized = false
        keyConfirmed = false
        candidates = []
        aesMAC = ""
        // Not persistence — `BluetoothManager` re-supplies both on the next connection, from
        // `storedMAC(for:)` and the captured advertisement respectively.
        manualMAC = nil
        advertisedMAC = nil
        packetsReceived = 0
        didSendInitialRequests = false
        didRequestManualMAC = false
        handshakeAttempts = 0
        handshakeAttemptLimit = Self.handshakeMaxAttempts
        unconfirmedPacketCount = 0
        didWarnUnconfirmed = false
        gyroEnabled = false
        hasPromptedGyro = false
        gyroUserControlled = false
        gyroDisableRequestedAt = nil
        prevMoveCnt = -1
        localHwBuffer = Array(repeating: -1, count: 5)
    }
}
