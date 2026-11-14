import SwiftUI

/// Settings → Data → Diagnostics log: the verbose-capture switch, the export button, and a
/// preview of the newest lines so a tester can see something is actually being recorded before
/// they send a file.
///
/// The preview **polls** rather than observing. `DiagnosticsLog` deliberately publishes nothing
/// per line — it is written from the BLE path, and a `@Published` array of lines would re-render
/// every observer once per packet, which is the exact bug the old in-app Debug Log had.
struct DiagnosticsLogView: View {
    @ObservedObject private var diagnostics = DiagnosticsLog.shared

    @State private var lines: [String] = []
    @State private var totalCount = 0
    @State private var shareItem: ShareItem?
    @State private var errorMessage: String?
    @State private var showClearConfirmation = false

    /// `sheet(item:)` needs an Identifiable payload; the URL itself isn't one.
    private struct ShareItem: Identifiable {
        let url: URL
        var id: String { url.path }
    }

    /// How many of the newest lines the preview shows. The export always carries all of them.
    private static let previewLimit = 150

    var body: some View {
        Form {
            Section {
                Toggle("Verbose logging", isOn: $diagnostics.isVerbose)
            } header: {
                Text("Capture")
            } footer: {
                Text("Connection events are always recorded. Verbose adds every packet the cube sends and every move as it is tracked — turn it on to reproduce a problem, then turn it off again: it costs battery and fills the log within a few minutes of solving.")
            }

            Section {
                LabeledContent("Recorded", value: "\(totalCount) line\(totalCount == 1 ? "" : "s")")
                Button("Export log…") { export() }
                    .disabled(totalCount == 0)
                Button("Clear log", role: .destructive) { showClearConfirmation = true }
                    .disabled(totalCount == 0)
            } header: {
                Text("Log")
            } footer: {
                Text("Writes a text file you can send to the developer. It holds cube connection events, your app version and device model — no solve times and no personal data. Nothing leaves this device unless you share the file yourself.")
            }

            if !lines.isEmpty {
                Section("Most recent") {
                    ScrollView {
                        Text(lines.joined(separator: "\n"))
                            .font(.system(size: 10, design: .monospaced))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled)
                    }
                    .frame(height: 260)
                    .defaultScrollAnchor(.bottom)
                }
            }
        }
        .navigationTitle("Diagnostics log")
        .navigationBarTitleDisplayMode(.inline)
        .task { await pollWhileVisible() }
        .sheet(item: $shareItem) { item in
            ShareSheet(url: item.url)
        }
        .confirmationDialog("Clear the diagnostics log?",
                            isPresented: $showClearConfirmation,
                            titleVisibility: .visible) {
            Button("Clear", role: .destructive) {
                diagnostics.clear()
                refresh()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Useful right before reproducing a problem, so the file holds only that attempt.")
        }
        .alert("Export failed", isPresented: Binding(get: { errorMessage != nil },
                                                     set: { if !$0 { errorMessage = nil } }),
               presenting: errorMessage) { _ in
            Button("OK", role: .cancel) {}
        } message: { message in
            Text(message)
        }
    }

    /// Pulls a fresh snapshot once a second while this screen is on top. Cancelled with the view.
    private func pollWhileVisible() async {
        while !Task.isCancelled {
            refresh()
            try? await Task.sleep(for: .seconds(1))
        }
    }

    private func refresh() {
        totalCount = diagnostics.lineCount
        lines = diagnostics.recentLines(Self.previewLimit)
    }

    private func export() {
        do {
            shareItem = ShareItem(url: try diagnostics.writeTemporaryFile())
        } catch {
            errorMessage = "Couldn't write the log file: \(error.localizedDescription)"
        }
    }
}

#Preview {
    NavigationStack {
        DiagnosticsLogView()
    }
}
