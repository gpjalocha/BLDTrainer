import SwiftUI
import UniformTypeIdentifiers

/// First-run setup guide: the handful of questions the app cannot answer for a new user, asked
/// once in the order they depend on each other. Everything here also lives in the Settings tab —
/// this is the same state, reached through the same controls (`BufferListEditor`,
/// `OrientationColorRows`, `LetterSchemeEditorView`, `MemoDictionaryEditorView`), so there is no
/// second source of truth and no "apply" step: each answer is written to `AppSettings`
/// immediately. Leaving early therefore keeps whatever was answered; only reaching the end (or
/// pressing Skip) sets `hasCompletedOnboarding`, so an interrupted setup is offered again.
///
/// The defaults behind these questions are one particular solver's, and a wrong buffer or
/// orientation doesn't fail loudly — it quietly mislabels every reconstruction — which is why
/// this is worth interrupting a first launch for.
struct OnboardingView: View {
    @ObservedObject private var settings = AppSettings.shared
    @Environment(\.dismiss) private var dismiss

    @State private var step: Step = .welcome

    @State private var importing = false
    @State private var importError: ImportError?
    @State private var importReport: String?

    private struct ImportError: Identifiable {
        let title: String
        let message: String
        var id: String { title + message }
    }

    enum Step: Int, CaseIterable, Comparable {
        case welcome, source, method, edgeBuffers, cornerBuffers, orientation, lettering, memoWords, ready

        static func < (a: Step, b: Step) -> Bool { a.rawValue < b.rawValue }

        var title: String {
            switch self {
            case .welcome:       return "Welcome"
            case .source:        return "Set Up"
            case .method:        return "Solving Order"
            case .edgeBuffers:   return "Edge Buffers"
            case .cornerBuffers: return "Corner Buffers"
            case .orientation:   return "Solving Orientation"
            case .lettering:     return "Lettering Scheme"
            case .memoWords:     return "Letter Pair Words"
            case .ready:         return "All Set"
            }
        }
    }

    var body: some View {
        NavigationStack {
            Group {
                switch step {
                case .welcome:       welcomeStep
                case .source:        sourceStep
                case .method:        methodStep
                case .edgeBuffers:   bufferStep(.edge)
                case .cornerBuffers: bufferStep(.corner)
                case .orientation:   orientationStep
                case .lettering:     letteringStep
                case .memoWords:     memoWordsStep
                case .ready:         readyStep
                }
            }
            .navigationTitle(step.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if step != .ready {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("Skip") { finish() }
                    }
                }
            }
            .safeAreaInset(edge: .bottom) { navigationBar }
        }
        .interactiveDismissDisabled()
    }

    // MARK: - Steps

    private var welcomeStep: some View {
        stepScroll {
            Text("BLDTrainer times and reconstructs blindfolded solves on a Bluetooth smart cube.")
                .font(.body)

            calloutCard(icon: "square.stack.3d.up",
                        tint: .accentColor,
                        title: "Built around 3-style") {
                Text("Training, stats and the automatic solve reconstruction all assume you solve with commutators — corner and edge 3-cycles from a buffer, plus parity, twists and LTCT.")
            }

            calloutCard(icon: "exclamationmark.triangle",
                        tint: .orange,
                        title: "Using another method?") {
                Text("Old Pochmann, M2, 3OP and friends work fine for the timer and your solve history — but the reconstruction reads a solve as a sequence of 3-style algs, so what it shows you may not match what you actually did on the cube.")
            }

            Text("The next few screens set up the things the app can't guess: your solving order, buffers, orientation and lettering. You can change any of them later in the Settings tab.")
                .font(.footnote)
                .foregroundColor(.secondary)
        }
    }

    /// Fork: answer the next six screens, or take everything from a backup exported by another
    /// device. Importing lands straight on the summary — those screens have nothing left to ask.
    private var sourceStep: some View {
        stepScroll {
            Text("Have you used BLDTrainer on another device?")
                .font(.body)

            Button {
                importing = true
            } label: {
                choiceCard(icon: "square.and.arrow.down",
                           title: "Import my configuration",
                           detail: "Pick a backup file exported from your other device (Settings → Data → Export & import data). Everything it carries comes across — solving order, buffers, orientation, lettering, memo words, algs, and any solves and training times in the file.")
            }
            .buttonStyle(.plain)

            Button {
                advance(to: 1)
            } label: {
                choiceCard(icon: "slider.horizontal.3",
                           title: "Set up on this device",
                           detail: "Answer six short questions. Takes about a minute, and everything can be changed later in Settings.")
            }
            .buttonStyle(.plain)

            if let importReport {
                Text(importReport)
                    .font(.footnote)
                    .foregroundColor(.secondary)
            }
        }
        .fileImporter(isPresented: $importing,
                      allowedContentTypes: [.json],
                      allowsMultipleSelection: false) { handleConfigImport($0) }
        .alert(importError?.title ?? "",
               isPresented: Binding(get: { importError != nil },
                                    set: { if !$0 { importError = nil } }),
               presenting: importError) { _ in
            Button("OK", role: .cancel) {}
        } message: { Text($0.message) }
    }

    private func choiceCard(icon: String, title: String, detail: String) -> some View {
        HStack(alignment: .top, spacing: 14) {
            Image(systemName: icon)
                .font(.title2)
                .foregroundColor(.accentColor)
                .frame(width: 30)
            VStack(alignment: .leading, spacing: 5) {
                Text(title)
                    .font(.headline)
                    .foregroundColor(.primary)
                Text(detail)
                    .font(.subheadline)
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.leading)
            }
            Spacer(minLength: 0)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color.secondary.opacity(0.12)))
    }

    /// Reads a backup file and applies **everything it carries**, wholesale. Replace rather than
    /// merge is right here and only here: this device is being set up for the first time, so there
    /// is nothing of its own to preserve, and a merge would leave the shipped default buffers and
    /// lettering fighting the imported ones.
    private func handleConfigImport(_ result: Result<[URL], Error>) {
        switch result {
        case .failure(let error):
            importError = ImportError(title: "Import failed", message: error.localizedDescription)
        case .success(let urls):
            guard let url = urls.first else { return }
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            do {
                let file = try BackupTransfer.decode(try Data(contentsOf: url))
                guard !file.sections.isEmpty else {
                    importError = ImportError(title: "Nothing to import",
                                              message: "\(url.lastPathComponent) is a BLDTrainer backup but carries no data.")
                    return
                }
                BackupTransfer.apply(file, sections: file.sections, mode: .replace)
                importReport = "Imported " + file.sections
                    .sorted { $0.rawValue < $1.rawValue }
                    .map(\.title).joined(separator: ", ").lowercased() + "."
                withAnimation(.easeInOut(duration: 0.2)) { step = .ready }
            } catch {
                importError = ImportError(title: "Couldn't read the file",
                                          message: "\(url.lastPathComponent) isn't a BLDTrainer backup, or was exported by a newer version.\n\n\(error.localizedDescription)")
            }
        }
    }

    private var methodStep: some View {
        Form {
            Section {
                Picker("Solving order", selection: $settings.solveOrder) {
                    ForEach(SolveOrder.allCases) { order in
                        Text(order.label).tag(order)
                    }
                }
                .pickerStyle(.inline)
                .labelsHidden()
            } header: {
                Text("Which order do you solve in?")
            } footer: {
                Text("CEEC — corners, edges, edges, corners: you finish on a corner last target plus an edge swap.\n\nECCE — edges, corners, corners, edges: you finish on an edge last target plus a corner swap.\n\nThis decides where parity lands, which parity cases you train, and when the Solve tab flags a scramble as having parity.")
            }
        }
    }

    private func bufferStep(_ type: PieceType) -> some View {
        Form {
            Section {
                BufferListEditor(title: type == .edge ? "Edges" : "Corners", type: type)
            } header: {
                Text(type == .edge ? "Which edge buffers do you use?"
                                   : "Which corner buffers do you use?")
            } footer: {
                Text("List them in the order you float to them — the first chip is your main buffer, the rest are the ones you break into, in order.\n\nTap + to add a buffer, the arrows on a chip to rotate which sticker faces you (UF → FU), drag a chip to reorder, and tap a chip's name to remove it.")
            }

            Section {
                // The shipped lists are a full float order, so a user who floats less than that
                // starts with buffers they never use — and every later buffer's training cases
                // are cut down by the pieces of the ones before it. Trimming matters more than
                // adding here, which the chips' own affordances don't hint at.
                Text(type == .edge
                     ? "What's there now is a full float order (\(BLDBuffers.defaultEdges.count) buffers). If you only ever shoot from \(BLDBuffers.defaultEdges[0]), tap the other chips to remove them — a buffer left in the list takes its pieces out of the earlier buffers' training cases."
                     : "What's there now is \(BLDBuffers.defaultCorners.joined(separator: " → ")). If you only ever shoot from \(BLDBuffers.defaultCorners[0]), tap the other chip to remove it — a buffer left in the list takes its pieces out of the earlier buffers' training cases.")
                    .font(.footnote)
                    .foregroundColor(.secondary)
            }
        }
    }

    private var orientationStep: some View {
        Form {
            Section {
                OrientationColorRows()
            } header: {
                Text("How do you hold the cube?")
            } footer: {
                Text("Pick the colors on top and in front while you solve. The cube reports its moves in its own fixed frame, so this is what turns them into the moves you actually made — get it wrong and every recorded move is on the wrong face.\n\nFront can't be the top color or its opposite.")
            }

            Section("Preview") {
                CubeNetView(facelets: CubeState.solved.asString())
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 4)
            }
        }
    }

    private var letteringStep: some View {
        Form {
            Section {
                NavigationLink {
                    LetterSchemeEditorView()
                } label: {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Lettering scheme")
                        LetterSchemeNetView(cellSize: 13)
                            .padding(.bottom, 4)
                    }
                }
            } header: {
                Text("Which letters do you use?")
            } footer: {
                Text("Every corner and edge sticker carries a letter — this is what training pairs, stats rows and reconstructions are labelled with. Tap above to check the scheme against yours and change any sticker that doesn't match.\n\nEditing letters never touches recorded times: your history stays attached to the physical cases, not to the letters.")
            }

            Section {
                LetterSchemePresetPicker()
            } header: {
                Text("Start from a published scheme")
            }
        }
    }

    private var memoWordsStep: some View {
        Form {
            Section {
                NavigationLink("Edit words") { MemoDictionaryEditorView() }
                MemoWordsCSVImportButton()
            } header: {
                Text("Your memo words")
            } footer: {
                Text(MemoWordsCSVImportButton.formatDescription)
            }

            Section {
                Text(settings.memoWords.isEmpty
                     ? "No words yet — memo words are personal, so the app ships without any. A case with no word just shows its letters, so you can skip this and add or import your own any time from Settings → Modify letter pairs dictionary."
                     : "\(settings.memoWords.count) pairs currently have a word. You can add or import more any time from Settings → Modify letter pairs dictionary.")
                    .font(.footnote)
                    .foregroundColor(.secondary)
            }
        }
    }

    private var readyStep: some View {
        stepScroll {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 52))
                .foregroundColor(.green)
                .frame(maxWidth: .infinity)

            Text("You're set up.")
                .font(.title3.bold())
                .frame(maxWidth: .infinity)

            if let importReport {
                Text(importReport)
                    .font(.subheadline)
                    .foregroundColor(.secondary)
                    .frame(maxWidth: .infinity)
                    .multilineTextAlignment(.center)
            }

            summaryCard

            Text("Next: open the Connect tab and pair your smart cube. Everything here can be changed later in the Settings tab, and you can walk through this guide again from Settings → Run setup guide.")
                .font(.footnote)
                .foregroundColor(.secondary)
        }
    }

    private var summaryCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            summaryRow("Solving order", settings.solveOrder.label)
            summaryRow("Edge buffers", settings.edgeBuffers.joined(separator: " → "))
            summaryRow("Corner buffers", settings.cornerBuffers.joined(separator: " → "))
            summaryRow("Orientation", "\(settings.topColor.label) top, \(settings.frontColor.label) front")
            summaryRow("Memo words", "\(settings.memoWords.count) pairs")
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color.secondary.opacity(0.12)))
    }

    private func summaryRow(_ label: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(label)
                .font(.subheadline)
                .foregroundColor(.secondary)
            Spacer(minLength: 12)
            Text(value)
                .font(.subheadline.bold())
                .multilineTextAlignment(.trailing)
        }
    }

    // MARK: - Chrome

    /// Scrolling container for the prose steps; the Form-based steps bring their own.
    private func stepScroll<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                content()
            }
            .padding(.horizontal, 22)
            .padding(.top, 12)
            .padding(.bottom, 24)
        }
    }

    private func calloutCard<Content: View>(icon: String, tint: Color, title: String,
                                            @ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(title, systemImage: icon)
                .font(.subheadline.bold())
                .foregroundColor(tint)
            content()
                .font(.subheadline)
                .foregroundColor(.secondary)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 12).fill(tint.opacity(0.12)))
    }

    private var navigationBar: some View {
        VStack(spacing: 12) {
            progressDots
            HStack(spacing: 12) {
                if step != .welcome {
                    Button("Back") { advance(to: -1) }
                        .buttonStyle(.bordered)
                        .frame(maxWidth: step == .source ? .infinity : nil)
                }
                // The fork step is answered by its own two cards, so it has no Continue —
                // a third "just go on" button there would be a silent third answer.
                if step != .source {
                    Button(step == .ready ? "Start training" : "Continue") {
                        if step == .ready { finish() } else { advance(to: 1) }
                    }
                    .buttonStyle(.borderedProminent)
                    .frame(maxWidth: .infinity)
                }
            }
            .controlSize(.large)
        }
        .padding(.horizontal, 22)
        .padding(.top, 10)
        .padding(.bottom, 8)
        .background(.bar)
    }

    private var progressDots: some View {
        HStack(spacing: 6) {
            ForEach(Step.allCases, id: \.rawValue) { s in
                Circle()
                    .fill(s == step ? Color.accentColor
                          : (s < step ? Color.accentColor.opacity(0.4) : Color.secondary.opacity(0.25)))
                    .frame(width: 6, height: 6)
            }
        }
    }

    private func advance(to delta: Int) {
        let next = step.rawValue + delta
        guard let target = Step(rawValue: next) else { return }
        withAnimation(.easeInOut(duration: 0.2)) { step = target }
    }

    private func finish() {
        settings.hasCompletedOnboarding = true
        dismiss()
    }
}

// MARK: - CSV import

/// "Import from CSV…" — reads a letter-pair word list off disk into `AppSettings.memoWords`.
///
/// Parsing is `MemoWordsCSV` (pure, tested); this view is the file picker, the merge/replace
/// choice, and the report of what came in. Merge is offered first because a partial list — the
/// pairs someone actually reworded — is the common case, and replacing would silently blank
/// every pair the file omits.
struct MemoWordsCSVImportButton: View {
    @ObservedObject private var settings = AppSettings.shared

    @State private var picking = false
    @State private var pending: Pending?
    /// Separate from `pending != nil` so the dialog can be re-presented after an encoding change
    /// without the pick being thrown away — every confirmationDialog button dismisses it.
    @State private var showPendingDialog = false
    @State private var report: Report?
    @State private var exportURL: URL?

    /// A picked file, kept as BYTES so its encoding can be changed without picking it again.
    private struct Pending {
        let fileName: String
        let data: Data
        var decode: MemoWordsCSV.DecodeResult
        var parsed: MemoWordsCSV.ParseResult
        /// Encodings these bytes can actually be read as, computed once at pick time.
        ///
        /// Not simply every encoding: UTF-8 is the one candidate that can FAIL, and offering a
        /// button that quietly does nothing is worse than not offering it. Byte validity does not
        /// change, so this is settled once rather than per dialog render.
        let candidates: [String.Encoding]

        var alternatives: [String.Encoding] { candidates.filter { $0 != decode.encoding } }
    }

    static let formatDescription = "Import a CSV with one letter pair per line: the first column is the pair, the second is the word.\n\nAB,abelard\nAC,acorn\n\nSemicolon- and tab-separated files work too, and a header row (or any line that isn't a 2-character pair plus a word) is skipped. Export writes the same format back out, so you can edit the list in a spreadsheet and import it again."

    private struct Report: Identifiable {
        let title: String
        let message: String
        var id: String { title + message }
    }

    var body: some View {
        Group {
            Button {
                picking = true
            } label: {
                Label("Import from CSV…", systemImage: "square.and.arrow.down")
            }

            Button {
                do { exportURL = try Self.exportURL() }
                catch { report = Report(title: "Export failed", message: error.localizedDescription) }
            } label: {
                Label("Export to CSV…", systemImage: "square.and.arrow.up")
            }
            .disabled(settings.memoWords.isEmpty)
        }
        .sheet(isPresented: Binding(get: { exportURL != nil },
                                    set: { if !$0 { exportURL = nil } })) {
            if let exportURL { ShareSheet(url: exportURL) }
        }
        .fileImporter(isPresented: $picking,
                      allowedContentTypes: [.commaSeparatedText, .tabSeparatedText, .plainText, .text],
                      allowsMultipleSelection: false) { result in
            handlePick(result)
        }
        .confirmationDialog(pending.map { "\($0.parsed.words.count) letter pairs read" } ?? "",
                            isPresented: $showPendingDialog,
                            titleVisibility: .visible) {
            Button("Merge into my words") { apply(replacingAll: false) }
            Button("Replace all words", role: .destructive) { apply(replacingAll: true) }
            // Offered for as long as the FILE is ambiguous, not merely while the encoding was a
            // guess: a chooser that disappears once used would let a first wrong answer stick.
            if let pending, pending.decode.ambiguous {
                ForEach(pending.alternatives, id: \.rawValue) { encoding in
                    Button("Read as \(MemoWordsCSV.encodingLabel(encoding))") { redecode(as: encoding) }
                }
            }
            Button("Cancel", role: .cancel) { pending = nil }
        } message: {
            Text(pendingMessage)
        }
        .alert(report?.title ?? "", isPresented: Binding(get: { report != nil },
                                                        set: { if !$0 { report = nil } }),
               presenting: report) { _ in
            Button("OK", role: .cancel) {}
        } message: { report in
            Text(report.message)
        }
    }

    private func handlePick(_ result: Result<[URL], Error>) {
        switch result {
        case .failure(let error):
            report = Report(title: "Import failed", message: error.localizedDescription)
        case .success(let urls):
            guard let url = urls.first else { return }
            // A file picked outside the app's container is security-scoped: without this the
            // read fails with a permission error even though the user just chose it.
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            // The BYTES, not a String: the encoding is decided below and may be changed after,
            // and re-reading would mean asking the user to pick the file again.
            guard let data = try? Data(contentsOf: url),
                  let decoded = MemoWordsCSV.decode(data) else {
                report = Report(title: "Couldn't read the file",
                                message: "\(url.lastPathComponent) isn't readable as text. Export it from your spreadsheet as CSV and try again.")
                return
            }
            let parsedFile = MemoWordsCSV.parse(decoded.text)
            guard !parsedFile.isEmpty else {
                report = Report(title: "No letter pairs found",
                                message: "Nothing in \(url.lastPathComponent) looked like a letter pair and a word.\n\n\(Self.formatDescription)")
                return
            }
            pending = Pending(
                fileName: url.lastPathComponent, data: data,
                decode: decoded, parsed: parsedFile,
                candidates: MemoWordsCSV.encodings.filter { MemoWordsCSV.decode(data, forcing: $0) != nil })
            showPendingDialog = true
        }
    }

    /// Re-reads the SAME bytes under a different encoding and re-presents the dialog.
    ///
    /// The re-present is deferred by one main-queue hop because the button that got here has
    /// already dismissed the dialog; setting `showPendingDialog` back to true synchronously
    /// lands inside that dismissal and the sheet never comes back.
    private func redecode(as encoding: String.Encoding) {
        guard var next = pending else { return }
        guard let decoded = MemoWordsCSV.decode(next.data, forcing: encoding) else { return }
        next.decode = decoded
        next.parsed = MemoWordsCSV.parse(decoded.text)
        pending = next
        DispatchQueue.main.async { self.showPendingDialog = true }
    }

    /// What the dialog says under its title: how the bytes were read, and — the only thing that
    /// actually settles it for a reader — an accented word from the file itself.
    private var pendingMessage: String {
        var lines: [String] = []
        if let pending {
            var line = "\(pending.fileName), read as \(MemoWordsCSV.encodingLabel(pending.decode.encoding))"
            if let sample = pending.decode.accentedSample { line += " — e.g. \u{201C}\(sample)\u{201D}" }
            if pending.decode.ambiguous { line += ". Accented letters wrong? Pick another below." }
            lines.append(line)
        }
        lines.append("Merge keeps the pairs the file doesn't mention; replace drops them.")
        return lines.joined(separator: "\n\n")
    }

    /// The mirror of the import: writes the current dictionary to a CSV and hands it to the share
    /// sheet. Exists so the import can actually be exercised — export, edit in a spreadsheet,
    /// import back — and as the way to move a word list to another device.
    static func exportURL() throws -> URL {
        let text = MemoWordsCSV.encode(AppSettings.shared.memoWords)
        let stamp = DateFormatter()
        stamp.dateFormat = "yyyy-MM-dd-HHmm"
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("memo-export-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("BLDTrainer-letter-pairs-\(stamp.string(from: Date())).csv")
        // Written with a UTF-8 BOM. Excel on Windows opens a BOM-less CSV in the system ANSI
        // codepage, so an exported `cegła` comes back as `cegÅ‚a` — and re-importing that file
        // is how a good dictionary turns into a broken one. `parse` strips a BOM already.
        try (Data("\u{FEFF}".utf8) + Data(text.utf8)).write(to: url, options: .atomic)
        return url
    }

    private func apply(replacingAll: Bool) {
        guard let parsed = pending?.parsed else { return }
        if replacingAll {
            settings.memoWords = parsed.words
        } else {
            settings.memoWords.merge(parsed.words) { _, imported in imported }
        }
        var lines = ["\(parsed.words.count) letter pairs imported."]
        if !parsed.duplicatePairs.isEmpty {
            lines.append("\(parsed.duplicatePairs.count) pair(s) appeared more than once — the last word in the file won.")
        }
        if !parsed.skippedLines.isEmpty {
            let shown = parsed.skippedLines.prefix(6).map(String.init).joined(separator: ", ")
            let more = parsed.skippedLines.count > 6 ? " and \(parsed.skippedLines.count - 6) more" : ""
            lines.append("Skipped line(s) \(shown)\(more) — not a 2-character pair plus a word.")
        }
        report = Report(title: replacingAll ? "Dictionary replaced" : "Words merged",
                        message: lines.joined(separator: "\n\n"))
        pending = nil
    }
}
