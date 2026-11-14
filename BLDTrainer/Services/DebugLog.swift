import Foundation

/// The app's logging entry point. Two destinations, and which one a line reaches depends on the
/// level it was logged at:
///
/// - the **Xcode console**, DEBUG builds only — the whole body compiles away in release;
/// - the **`DiagnosticsLog` ring buffer**, present in every build and exportable by the user from
///   Settings ▸ Data ▸ Diagnostics log. That is the only channel a TestFlight tester has.
///
/// There used to be a third — an in-app Debug Log sheet fed by a 100-line ring buffer on
/// `BluetoothManager` — which every BLE packet wrote into whether or not anyone was looking, and
/// which published on the main queue while doing it. `DiagnosticsLog` is not a revival of that:
/// it publishes nothing per line, has no UI of its own beyond an export button, and the level
/// split below keeps the per-packet path out of it unless the user asks.
///
/// Three levels:
/// - `event` — a lifecycle fact (connected, driver chosen, decode failed). **Always recorded**,
///   in release too. Low frequency by construction; never use it on a per-packet path.
/// - `log` — normal tracing. Console in DEBUG; recorded only while the user has verbose
///   diagnostics on.
/// - `packet` — per-packet tracing. Same as `log`, plus the in-code `codeVerbosePackets` switch
///   for the console side.
///
/// Messages are `@autoclosure` on purpose: `DebugLog.packet("… \(HexDump.string(bytes))")` must
/// not build that string when nothing will read it, and this is a per-packet path.
enum DebugLog {

    #if DEBUG
    /// Master switch for the console — set to false to silence Xcode without touching call sites.
    static var isEnabled = true
    #else
    /// Release builds never print. `let` so the compiler drops every guarded body.
    static let isEnabled = false
    #endif

    /// The in-code per-packet switch — flip it here when capturing raw hex for the driver tests
    /// in `BLDTrainerTests` (see CLAUDE.md). Console-side only; it does nothing in release.
    static var codeVerbosePackets = false

    /// Whether drivers should build per-packet trace strings at all (`CubeDriverDelegate.
    /// verboseLogging` reads this through `BluetoothManager`). True when either switch is on: the
    /// in-code one above, or the user's Settings toggle — the latter being what makes a protocol
    /// capture possible in a TestFlight build, where nothing is printed anywhere.
    static var verbosePackets: Bool {
        codeVerbosePackets || DiagnosticsLog.shared.isVerbose
    }

    /// A lifecycle event: recorded in **every** build so a beta tester can export it, and printed
    /// to the console in DEBUG. Reserve this for low-frequency facts — connection, driver
    /// selection, service discovery, key derivation, decode failures.
    @inline(__always)
    static func event(_ message: @autoclosure () -> String) {
        let text = message()
        DiagnosticsLog.shared.record(text)
        #if DEBUG
        if isEnabled { print("[\(timestamp())] \(text)") }
        #endif
    }

    /// One line, timestamped. Console in DEBUG; additionally recorded while verbose diagnostics
    /// are on, which is how a tester captures a reconstruction or scramble-progress trace.
    @inline(__always)
    static func log(_ message: @autoclosure () -> String) {
        let verbose = DiagnosticsLog.shared.isVerbose
        guard isEnabled || verbose else { return }   // release: isEnabled is `let false`
        let text = message()
        if verbose { DiagnosticsLog.shared.record(text) }
        #if DEBUG
        if isEnabled { print("[\(timestamp())] \(text)") }
        #endif
    }

    /// A per-packet line — the console side additionally gated on `codeVerbosePackets`.
    @inline(__always)
    static func packet(_ message: @autoclosure () -> String) {
        let verbose = DiagnosticsLog.shared.isVerbose
        guard (isEnabled && codeVerbosePackets) || verbose else { return }
        let text = message()
        if verbose { DiagnosticsLog.shared.record(text) }
        #if DEBUG
        if isEnabled && codeVerbosePackets { print("[\(timestamp())] \(text)") }
        #endif
    }

    /// Local wall-clock "HH:mm:ss" by integer arithmetic. `DateFormatter.localizedString` measured
    /// 18.6 µs per call (`-O`, M-series) and this used to run for every packet.
    private static func timestamp() -> String {
        let t = Int(Date().timeIntervalSince1970) + TimeZone.current.secondsFromGMT()
        func pad(_ v: Int) -> String { v < 10 ? "0\(v)" : "\(v)" }
        return "\(pad((t / 3600) % 24)):\(pad((t / 60) % 60)):\(pad(t % 60))"
    }
}
