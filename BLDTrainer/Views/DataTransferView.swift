import SwiftUI
import UniformTypeIdentifiers

/// Settings → Data: writes everything the app records to one JSON file (share sheet, so AirDrop
/// to another device, Files, or iCloud Drive all work), and reads one back with a merge or a
/// replace. The merge is exact — solves union by their stored UUID, training attempts by their
/// timestamp — so importing the same file twice adds nothing the second time.
struct DataTransferView: View {
    @ObservedObject private var times = TimesStorage.shared
    @ObservedObject private var solves = SolveTimesStorage.shared

    @State private var exportSections: Set<BackupSection> = Set(BackupSection.allCases)
    @State private var shareItem: ShareItem?

    @State private var showImporter = false
    @State private var pendingFile: BackupFile?
    @State private var importSections: Set<BackupSection> = []
    @State private var importMode: BackupImportMode = .merge
    @State private var report: BackupImportReport?
    @State private var errorMessage: String?

    /// `sheet(item:)` needs an Identifiable payload; the URL itself isn't one.
    private struct ShareItem: Identifiable {
        let url: URL
        var id: String { url.path }
    }

    var body: some View {
        Form {
            Section {
                ForEach(BackupSection.allCases) { section in
                    Toggle(isOn: binding(for: section)) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(section.title)
                            Text(exportSummary(section))
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                    }
                }
                Button("Export…") { export() }
                    .disabled(exportSections.isEmpty)
            } header: {
                Text("Export")
            } footer: {
                Text("Writes one JSON file. Send it to another device with AirDrop, or keep it in Files as a backup.")
            }

            Section {
                Button("Import from file…") { showImporter = true }
            } header: {
                Text("Import")
            } footer: {
                Text("Training times are stored by physical case, not by your letters, so times from a device with a different lettering scheme still land on the right cases.")
            }
        }
        .navigationTitle("Export & Import")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(item: $shareItem) { item in
            ShareSheet(url: item.url)
        }
        .fileImporter(isPresented: $showImporter,
                      allowedContentTypes: [.json],
                      allowsMultipleSelection: false) { result in
            handlePickedFile(result)
        }
        .sheet(isPresented: Binding(get: { pendingFile != nil },
                                    set: { if !$0 { pendingFile = nil } })) {
            if let file = pendingFile {
                ImportConfirmView(file: file,
                                  sections: $importSections,
                                  mode: $importMode,
                                  onImport: { runImport(file) },
                                  onCancel: { pendingFile = nil })
            }
        }
        .alert("Import complete", isPresented: Binding(get: { report != nil },
                                                       set: { if !$0 { report = nil } }),
               presenting: report) { _ in
            Button("OK", role: .cancel) {}
        } message: { report in
            Text(report.lines.joined(separator: "\n")
                 + "\n\nRestart the app to recompute stats for imported solves.")
        }
        .alert("Import failed", isPresented: Binding(get: { errorMessage != nil },
                                                     set: { if !$0 { errorMessage = nil } }),
               presenting: errorMessage) { _ in
            Button("OK", role: .cancel) {}
        } message: { message in
            Text(message)
        }
    }

    // MARK: - Export

    private func binding(for section: BackupSection) -> Binding<Bool> {
        Binding(get: { exportSections.contains(section) },
                set: { on in
                    if on { exportSections.insert(section) } else { exportSections.remove(section) }
                })
    }

    private func exportSummary(_ section: BackupSection) -> String {
        switch section {
        case .solves:
            let n = solves.data.values.reduce(0) { $0 + $1.count }
            return "\(n) solve\(n == 1 ? "" : "s")"
        case .training:
            var attempts = 0
            var cases = 0
            for buffers in times.data.values {
                for pairs in buffers.values {
                    cases += pairs.count
                    for entry in pairs.values { attempts += entry.count }
                }
            }
            return "\(attempts) attempt\(attempts == 1 ? "" : "s") over \(cases) case\(cases == 1 ? "" : "s")"
        case .algsAndSettings:
            let main = UserAlgStore.shared.allMainAlgs().count
            let alts = UserAlgStore.shared.allAlternatives().values.reduce(0) { $0 + $1.count }
            let custom = UserCustomAlgStore.shared.all().count
            return "\(main) main alg\(main == 1 ? "" : "s"), \(alts) alternative\(alts == 1 ? "" : "s"), "
                 + "\(custom) custom, plus scheme & settings"
        }
    }

    private func export() {
        let backup = BackupTransfer.makeBackup(sections: exportSections)
        do {
            shareItem = ShareItem(url: try BackupTransfer.writeTemporaryFile(backup))
        } catch {
            errorMessage = "Couldn't write the export file: \(error.localizedDescription)"
        }
    }

    // MARK: - Import

    private func handlePickedFile(_ result: Result<[URL], Error>) {
        switch result {
        case .failure(let error):
            errorMessage = error.localizedDescription
        case .success(let urls):
            guard let url = urls.first else { return }
            // A file picked outside the app's container is security-scoped.
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            do {
                let file = try BackupTransfer.decode(try Data(contentsOf: url))
                guard !file.sections.isEmpty else {
                    errorMessage = "That backup is empty."
                    return
                }
                importSections = file.sections
                importMode = .merge
                pendingFile = file
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    private func runImport(_ file: BackupFile) {
        let result = BackupTransfer.apply(file, sections: importSections, mode: importMode)
        pendingFile = nil
        report = result
    }
}

/// The confirmation step: what the file holds, which parts to take, and merge vs replace.
private struct ImportConfirmView: View {
    let file: BackupFile
    @Binding var sections: Set<BackupSection>
    @Binding var mode: BackupImportMode
    let onImport: () -> Void
    let onCancel: () -> Void

    var body: some View {
        NavigationStack {
            Form {
                Section("In this file") {
                    LabeledContent("Exported", value: file.exportedAt.formatted(date: .abbreviated, time: .shortened))
                    if let version = file.appVersion {
                        LabeledContent("App version", value: version)
                    }
                }

                Section {
                    ForEach(BackupSection.allCases.filter { file.sections.contains($0) }) { section in
                        Toggle(isOn: Binding(get: { sections.contains(section) },
                                             set: { on in
                                                 if on { sections.insert(section) } else { sections.remove(section) }
                                             })) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(section.title)
                                Text(contents(of: section))
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                        }
                    }
                } header: {
                    Text("Import")
                }

                Section {
                    Picker("Mode", selection: $mode) {
                        ForEach(BackupImportMode.allCases) { m in
                            Text(m.label).tag(m)
                        }
                    }
                    .pickerStyle(.segmented)
                } footer: {
                    Text(mode == .merge
                         ? "Keeps everything already on this device and adds what's missing. Solves and attempts already here are recognised and not duplicated. Settings and the lettering scheme are single values — importing them replaces yours either way; memo words merge word by word, yours winning."
                         : "Deletes this device's copy of the selected sections and takes the file's version instead. Anything recorded here since the export is lost.")
                }

                Section {
                    Button(mode == .merge ? "Merge into this device" : "Replace on this device") {
                        onImport()
                    }
                    .disabled(sections.isEmpty)
                    .foregroundColor(mode == .replace ? .red : .accentColor)
                }
            }
            .navigationTitle("Import backup")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { onCancel() }
                }
            }
        }
    }

    private func contents(of section: BackupSection) -> String {
        switch section {
        case .solves:
            let n = file.solveCount
            return "\(n) solve\(n == 1 ? "" : "s")"
        case .training:
            return "\(file.trainingAttemptCount) attempts over \(file.trainingCaseCount) cases"
        case .algsAndSettings:
            let main = file.algs?.mainAlgs.count ?? 0
            let alts = (file.algs?.altAlgs ?? [:]).values.reduce(0) { $0 + $1.count }
            let custom = file.algs?.customAlgs.count ?? 0
            return "\(main) main algs, \(alts) alternatives, \(custom) custom, plus scheme & settings"
        }
    }
}

/// Plain `UIActivityViewController` wrapper — `ShareLink` would need the file written during
/// body evaluation, and the export is only built when the button is pressed.
struct ShareSheet: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [url], applicationActivities: nil)
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
