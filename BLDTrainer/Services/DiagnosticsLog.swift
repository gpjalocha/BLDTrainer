import Foundation
#if canImport(UIKit)
import UIKit
#endif

/// The beta-diagnostics log: a bounded in-memory ring of recent events that, unlike `DebugLog`'s
/// console output, is present in **release** builds and can be exported from Settings.
///
/// It exists because a shipped build logs nothing at all. That is right for the App Store and
/// useless for a TestFlight tester: the most likely failure in this app is a cube that connects
/// and silently reports no moves (five of the six drivers are ports never run against real
/// hardware), which produces no crash, no report, and nothing the tester can send back.
///
/// Two levels, mirroring `DebugLog`'s:
/// - **Lifecycle events** (`DebugLog.event`) are always recorded: scanning, driver selection,
///   service discovery, key derivation, disconnects, decode failures. Low frequency, high
///   diagnostic value, and the whole story of how a connection went wrong.
/// - **Per-packet tracing** (`DebugLog.log` / `DebugLog.packet`) only while `isVerbose` is on —
///   the user-facing Settings toggle. That is the "flip it, reproduce it, export it" flow for a
///   cube whose protocol misbehaves, and it is off by default because it costs battery.
///
/// Identical consecutive lines collapse into `(×N)` instead of filling the ring: an unknown
/// packet type arriving 500 times running is one fact, and without this it would push out every
/// line explaining how the connection got there.
///
/// Nothing is published per line. The ring is written from the BLE path, and a `@Published`
/// line array would re-render every observer once per packet — `DiagnosticsLogView` polls
/// instead. Only `isVerbose` publishes, and it changes when a human taps a switch.
final class DiagnosticsLog: ObservableObject {
    static let shared = DiagnosticsLog()

    private static let verboseKey = "diagnosticsVerbose"

    /// Per-packet capture. Off by default; persisted so a tester can turn it on, quit, and
    /// reproduce. Read from background threads without the lock: a reader that sees the previous
    /// value for one packet after the toggle flips loses one line and nothing else.
    @Published var isVerbose: Bool {
        didSet {
            guard isVerbose != oldValue else { return }
            UserDefaults.standard.set(isVerbose, forKey: Self.verboseKey)
            record(isVerbose ? "— verbose diagnostics ON —" : "— verbose diagnostics OFF —")
        }
    }

    /// Lines retained. ~4000 × ~70 B ≈ 280 kB worst case; a verbose BLE session fills it in a
    /// couple of minutes, which is the intended usage.
    let capacity: Int
    /// Trimming is a memmove, so it runs once per `trimSlack` lines rather than once per line.
    private let trimSlack: Int

    private let lock = NSLock()
    private var entries: [Entry] = []
    private var droppedCount = 0

    private struct Entry {
        let time: String
        let text: String
        var repeats: Int
    }

    /// `capacity`/`trimSlack` are injectable so the tests can fill a ring without writing 4000
    /// lines. The app only ever makes `shared`.
    init(capacity: Int = 4000, trimSlack: Int = 512) {
        self.capacity = capacity
        self.trimSlack = trimSlack
        // Property initialisation, so the didSet above does not fire (and does not re-persist).
        self.isVerbose = UserDefaults.standard.bool(forKey: Self.verboseKey)
    }

    // MARK: - Writing

    /// Append one line, collapsing an immediate repeat of the previous one.
    func record(_ text: String) {
        let stamp = Self.timestamp()
        lock.lock()
        defer { lock.unlock() }

        if let last = entries.last, last.text == text {
            entries[entries.count - 1].repeats += 1
            return
        }
        entries.append(Entry(time: stamp, text: text, repeats: 1))

        if entries.count > capacity + trimSlack {
            let excess = entries.count - capacity
            entries.removeFirst(excess)
            droppedCount += excess
        }
    }

    // MARK: - Reading

    var lineCount: Int {
        lock.withLock { entries.count }
    }

    /// The newest `limit` lines, rendered — for the preview in `DiagnosticsLogView`.
    func recentLines(_ limit: Int) -> [String] {
        lock.withLock { entries.suffix(limit).map(Self.render) }
    }

    func clear() {
        lock.withLock {
            entries.removeAll()
            droppedCount = 0
        }
        record("— log cleared —")   // after unlocking: NSLock is not recursive
    }

    // MARK: - Export

    /// The full log plus the header that makes a tester's file actionable — without the app
    /// version, iOS version and device model, a report is a line of text with no provenance.
    func exportText() -> String {
        let (lines, dropped) = lock.withLock { (entries.map(Self.render), droppedCount) }

        var out = header()
        if dropped > 0 {
            out += "(\(dropped) older line\(dropped == 1 ? "" : "s") dropped — "
                 + "the log keeps the most recent \(capacity))\n"
        }
        out += "\n" + lines.joined(separator: "\n") + "\n"
        return out
    }

    /// Writes `exportText()` to a temp file for the share sheet. Written only when the user asks,
    /// so it never runs during a body evaluation.
    func writeTemporaryFile() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("bldtrainer-diagnostics-\(Self.fileStamp()).txt")
        try exportText().write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    private func header() -> String {
        let info = Bundle.main.infoDictionary
        var lines = [
            "BLDTrainer diagnostics log",
            "exported: \(ISO8601DateFormatter().string(from: Date()))",
            "app:      \(info?["CFBundleShortVersionString"] as? String ?? "?")"
                    + " (\(info?["CFBundleVersion"] as? String ?? "?"))",
        ]
        #if canImport(UIKit)
        lines.append("device:   \(Self.deviceModel()) — iOS \(UIDevice.current.systemVersion)")
        #endif
        #if DEBUG
        lines.append("config:   DEBUG")
        #else
        lines.append("config:   RELEASE")
        #endif
        lines.append("verbose:  \(isVerbose ? "on" : "off")")
        return lines.joined(separator: "\n") + "\n"
    }

    // MARK: - Formatting

    private static func render(_ entry: Entry) -> String {
        entry.repeats > 1
            ? "[\(entry.time)] \(entry.text)  (×\(entry.repeats))"
            : "[\(entry.time)] \(entry.text)"
    }

    /// Cached once: `TimeZone.current.secondsFromGMT()` is a lookup, and this runs per recorded
    /// line — per packet while verbose. A session that crosses a DST boundary reads an hour off,
    /// which does not matter for a log whose only job is relative ordering.
    private static let gmtOffset = TimeZone.current.secondsFromGMT()

    /// Local wall clock "HH:mm:ss.SSS" by integer arithmetic — milliseconds because BLE timing is
    /// exactly what a dropped-move report needs to show.
    private static func timestamp() -> String {
        let now = Date().timeIntervalSince1970 + Double(gmtOffset)
        let whole = Int(now)
        let ms = min(999, max(0, Int((now - Double(whole)) * 1000)))
        func pad2(_ v: Int) -> String { v < 10 ? "0\(v)" : "\(v)" }
        func pad3(_ v: Int) -> String { v < 10 ? "00\(v)" : (v < 100 ? "0\(v)" : "\(v)") }
        return "\(pad2((whole / 3600) % 24)):\(pad2((whole / 60) % 60)):\(pad2(whole % 60)).\(pad3(ms))"
    }

    private static func fileStamp() -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return formatter.string(from: Date())
    }

    /// Hardware identifier ("iPhone16,2") rather than the marketing name — it is what actually
    /// pins down a BLE stack difference, and needs no lookup table.
    private static func deviceModel() -> String {
        var sys = utsname()
        uname(&sys)
        // The size must be read BEFORE `withUnsafePointer(to: &sys.machine)` takes exclusive
        // access — reading it inside the closure is an exclusivity violation, not just a style
        // point, and the compiler rejects it.
        let size = MemoryLayout.size(ofValue: sys.machine)
        let model = withUnsafePointer(to: &sys.machine) { pointer in
            pointer.withMemoryRebound(to: CChar.self, capacity: size) {
                String(cString: $0)
            }
        }
        return model.isEmpty ? "unknown" : model
    }
}
