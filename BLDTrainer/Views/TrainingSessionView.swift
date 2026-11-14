import SwiftUI
import Charts
import Combine

struct TrainingSessionView: View {
    let config: TrainingConfig
    @EnvironmentObject var bluetooth: BluetoothManager
    @EnvironmentObject var storage: TimesStorage
    @Environment(\.dismiss) private var dismiss

    @StateObject private var holder = ViewModelHolder()
    /// Non-nil = the finished screen's "which alg did you use?" sheet is up.
    @State private var algChoice: AlgDatabase.TrainingAlgChoice?
    /// Non-nil = the "add your own alg" sheet is up for a case the db has no alg for.
    @State private var unknownAlg: AlgDatabase.TrainingUnknownAlg?

    var body: some View {
        NavigationStack {
            ZStack {
                Color(.systemBackground).ignoresSafeArea()

                if let vm = holder.viewModel {
                    if vm.isPaused {
                        // Checked ahead of the phase: pausing keeps the phase pointing at the
                        // case it interrupted, and the whole point is that the case is not on
                        // screen while the session is paused.
                        pausedView(vm: vm)
                    } else {
                        switch vm.phase {
                        case .idle:
                            CubeLoadingView(label: "Preparing…")

                        case .showingPair, .executing:
                            activeTrainingView(vm: vm)

                        case .completed:
                            completedFlashView(vm: vm)

                        case .finished:
                            finishedView(vm: vm)
                        }
                    }
                } else {
                    CubeLoadingView(label: "Setting up…")
                }

                CompletionFlashOverlay(flash: holder.viewModel?.completionFlash)
            }
            .navigationTitle(config.learningMode ? "\(config.category) · learning"
                                                 : config.category)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("End") {
                        holder.viewModel?.stopSession()
                        dismiss()
                    }
                }
            }
        }
        .onAppear {
            guard holder.viewModel == nil else { return }
            let vm = TrainingSessionViewModel(config: config, bluetooth: bluetooth, storage: storage)
            holder.viewModel = vm
            vm.startSession()
        }
        .onDisappear {
            holder.viewModel?.stopSession()
        }
        // No keep-awake of its own: a session is turned through case after case, so
        // ContentView's app-wide wake-on-move covers it, and holding the screen for the whole
        // sheet kept it lit on the pause and finished screens with the cube on the desk.
        // Attached here, not inside the finished screen's list: answering the last question
        // removes that section, and a sheet whose presenter is going away mid-dismiss glitches.
        .sheet(item: $algChoice) { choice in
            AlgChoiceSheet(title: holder.viewModel?.displayLabel(choice.pair) ?? choice.pair,
                           caseKey: choice.caseKey,
                           candidates: choice.candidates) { alg in
                holder.viewModel?.answerAlgChoice(choice, alg: alg)
            }
        }
        // Same reason as above: it is attached at the top level, not inside the section whose
        // last row disappears the moment the alg is saved.
        .sheet(item: $unknownAlg) { unknown in
            AddCustomAlgView(target: unknown.state,
                             preferred: holder.viewModel?.preferredAlgTable
                                        ?? AlgDatabase.preferredTable(forTraining: config.pieceType),
                             capturedMoves: unknown.moves,
                             bluetooth: bluetooth) {
                holder.viewModel?.didAddAlg(for: unknown)
            }
        }
    }

    // MARK: - Active training view with current/next pair side-by-side

    private func activeTrainingView(vm: TrainingSessionViewModel) -> some View {
        VStack(spacing: 0) {
            // Progress bar
            ProgressView(value: vm.progress)
                .tint(.orange)
                .padding(.horizontal)
                .padding(.top, 8)

            Text("\(vm.currentPairIndex + 1) / \(vm.pairs.count)")
                .font(.caption)
                .foregroundColor(.secondary)
                .padding(.top, 4)

            Spacer()

            // Current and next pair side-by-side
            HStack(alignment: .center, spacing: 20) {
                // Current case (left, larger) — no "Current" caption: mid-session the big
                // orange letters are unambiguous, and the label only cost vertical space.
                VStack(spacing: 8) {
                    let active: Color = vm.phase == .executing ? .orange : .primary
                    if config.display.showsLetters {
                        Text(vm.currentPairDisplay)
                            .font(.system(size: 64, weight: .bold, design: .monospaced))
                            .foregroundColor(active)
                            .lineLimit(1)
                            .minimumScaleFactor(0.5)
                            .animation(.easeInOut(duration: 0.2), value: vm.phase)
                    }
                    if config.display.showsWord {
                        // Word-only drills the memo image, so it takes over the big slot.
                        let wordOnly = config.display == .word
                        Text(vm.currentMemo)
                            .font(wordOnly
                                  ? Font.system(size: 44, weight: .bold, design: .rounded)
                                  : Font.subheadline)
                            .foregroundColor(wordOnly ? active : Color.secondary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.5)
                            .animation(.easeInOut(duration: 0.2), value: vm.phase)
                    }
                }
                .frame(maxWidth: .infinity)

                // Next pair (right, smaller) — hidden for the case-table types
                if !config.pieceType.usesCaseTable {
                    Divider()
                        .frame(height: 120)

                    if !vm.nextMemo.isEmpty {
                        VStack(spacing: 8) {
                            Text("Next")
                                .font(.caption2)
                                .foregroundColor(.secondary)
                            if config.display.showsLetters,
                               vm.pairs.indices.contains(vm.currentPairIndex + 1) {
                                Text(vm.displayLabel(vm.pairs[vm.currentPairIndex + 1]))
                                    .font(.title2.bold().monospaced())
                                    .foregroundColor(.gray)
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.6)
                            }
                            if config.display.showsWord {
                                let wordOnly = config.display == .word
                                Text(vm.nextMemo)
                                    .font(wordOnly ? Font.title3.bold() : Font.caption)
                                    .foregroundColor(wordOnly ? Color.gray : Color.secondary)
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.6)
                            }
                        }
                        .frame(maxWidth: .infinity)
                    } else {
                        VStack(spacing: 8) {
                            Text("Done")
                                .font(.caption2)
                                .foregroundColor(.secondary)
                            Image(systemName: "flag.fill")
                                .font(.title2)
                                .foregroundColor(.green)
                        }
                        .frame(maxWidth: .infinity)
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 24)

            // Learning mode: the case's main alg, once the user has hesitated past the
            // reveal delay. Reserved space either way so the letters don't jump when it
            // appears mid-case.
            if config.learningMode {
                Text(vm.revealedAlg ?? " ")
                    .font(.title3.monospaced().weight(.semibold))
                    .foregroundColor(.orange)
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
                    .minimumScaleFactor(0.6)
                    .padding(.horizontal, 16)
                    .frame(minHeight: 44)
                    .animation(.easeInOut(duration: 0.2), value: vm.revealedAlg)
            }

            Spacer()

            // Status + Reset button row
            VStack(spacing: 12) {
                // Status
                HStack {
                    Circle()
                        .fill(phaseColor(vm.phase))
                        .frame(width: 10, height: 10)
                    Text(phaseLabel(vm.phase))
                        .font(.caption)
                        .foregroundColor(.secondary)
                    Spacer()
                    Text("Moves: \(bluetooth.moveCount)")
                        .font(.caption.monospacedDigit())
                        .foregroundColor(.secondary)
                }

                // Reset + pause. Both carry their cube gesture in the label: the whole
                // point of the gestures is not having to put the cube down, so they only
                // help if the user knows they exist.
                HStack(spacing: 12) {
                    Button(action: { vm.resetCurrentCase() }) {
                        sessionButtonLabel("arrow.counterclockwise.circle.fill",
                                           "Reset Cube", MoveShortcut.uQuadLabel, tint: .red)
                    }
                    Button(action: { vm.pauseSession() }) {
                        sessionButtonLabel("pause.circle.fill",
                                           "Pause", MoveShortcut.dQuadLabel, tint: .blue)
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 24)
        }
    }

    /// Shared look of the session's two action buttons: icon, name, and the cube gesture
    /// that does the same thing.
    private func sessionButtonLabel(_ systemImage: String, _ title: String,
                                    _ shortcut: String, tint: Color) -> some View {
        VStack(spacing: 1) {
            HStack(spacing: 6) {
                Image(systemName: systemImage)
                Text(title)
            }
            .font(.subheadline)
            Text(shortcut)
                .font(.caption2.monospaced())
                .opacity(0.8)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 8)
        .background(tint.opacity(0.15))
        .foregroundColor(tint)
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }

    // MARK: - Paused

    /// Deliberately shows nothing about the case in progress — a pause the user can read the
    /// letters through would just be a free look at the answer.
    private func pausedView(vm: TrainingSessionViewModel) -> some View {
        VStack(spacing: 0) {
            ProgressView(value: vm.progress)
                .tint(.orange)
                .padding(.horizontal)
                .padding(.top, 8)

            Text("\(min(vm.currentPairIndex + 1, vm.pairs.count)) / \(vm.pairs.count)")
                .font(.caption)
                .foregroundColor(.secondary)
                .padding(.top, 4)

            Spacer()

            VStack(spacing: 20) {
                Image(systemName: "pause.circle.fill")
                    .font(.system(size: 60))
                    .foregroundColor(.blue)

                Text("Session paused")
                    .font(.title.bold())

                Text("This case starts over when you resume.")
                    .font(.footnote)
                    .foregroundColor(.secondary)

                Button(action: { vm.resumeSession() }) {
                    VStack(spacing: 2) {
                        HStack(spacing: 8) {
                            Image(systemName: "play.fill")
                            Text("Resume")
                        }
                        .font(.headline)
                        Text(MoveShortcut.uInverseLabel)
                            .font(.caption.monospaced())
                            .opacity(0.9)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
                    .background(Color.green.opacity(0.18))
                    .foregroundColor(.green)
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                }
                .padding(.horizontal, 32)
            }

            Spacer()
        }
    }

    // MARK: - Completed flash

    private func completedFlashView(vm: TrainingSessionViewModel) -> some View {
        VStack(spacing: 16) {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 60))
                .foregroundColor(.green)
            Text(String(format: "%.2f s", vm.lastTotalTime))
                .font(.largeTitle.bold().monospacedDigit())
            Text(String(format: "Reaction: %.2f s", vm.lastReactionTime))
                .font(.subheadline)
                .foregroundColor(.secondary)
        }
        .transition(.opacity)
    }

    // MARK: - Finished

    private func finishedView(vm: TrainingSessionViewModel) -> some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(spacing: 24) {
                    Image(systemName: "trophy.fill")
                        .font(.system(size: 60))
                        .foregroundColor(.yellow)

                    Text("Session Complete!")
                        .font(.largeTitle.bold())

                    Text("\(vm.sessionLog.count) pairs solved")
                        .foregroundColor(.secondary)

                    if config.learningMode {
                        Label("Learning mode — no times recorded", systemImage: "graduationcap")
                            .font(.footnote)
                            .foregroundColor(.secondary)
                    }

                    if !vm.sessionLog.isEmpty {
                        let avg  = vm.sessionLog.map(\.totalTime).reduce(0, +) / Double(vm.sessionLog.count)
                        let best = vm.sessionLog.map(\.totalTime).min() ?? 0
                        HStack(spacing: 32) {
                            StatPill(label: "Avg",  value: String(format: "%.2fs", avg))
                            StatPill(label: "Best", value: String(format: "%.2fs", best))
                        }
                    }

                    if vm.sessionLog.count >= 3 {
                        TrainingTimesDensityChart(
                            times: vm.sessionLog.map(\.totalTime),
                            threshold: vm.config.threshold
                        )
                        .padding(.horizontal, 16)
                    }

                    algLearningSection(vm: vm)

                    if !vm.unfinishedPairs.isEmpty {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("Not finished (\(vm.unfinishedPairs.count))")
                                .font(.headline)
                                .foregroundColor(.red)
                            ForEach(vm.unfinishedPairs, id: \.self) { pair in
                                HStack {
                                    Text(vm.displayLabel(pair))
                                        .font(.headline.monospaced())
                                        .frame(width: 56, alignment: .leading)
                                        .lineLimit(1)
                                        .minimumScaleFactor(0.6)
                                    Text(vm.memoWord(for: pair))
                                        .font(.subheadline)
                                        .foregroundColor(.secondary)
                                        .lineLimit(1)
                                    Spacer()
                                }
                                .padding(.vertical, 6)
                                .padding(.horizontal, 10)
                                .background(Color.red.opacity(0.08))
                                .clipShape(RoundedRectangle(cornerRadius: 8))
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 16)
                    }
                }
                .padding(.vertical, 24)
            }

            Button("Done") { dismiss() }
                .buttonStyle(.borderedProminent)
                .tint(.orange)
                .padding(.vertical, 12)
        }
    }

    // MARK: - Post-session alg learning

    /// What the session taught the app about the user's algs, and what it still needs to be
    /// told. Every executed case was matched against the blddb: an execution with exactly one
    /// published alg is recorded silently (the cube saw that alg), while several published
    /// algs share identical outer moves — only the user knows which written form they did, so
    /// those cases are listed here to answer. Answering is optional: the questions persist and
    /// stay reachable from the training menu's alg table (orange book icon).
    @ViewBuilder
    private func algLearningSection(vm: TrainingSessionViewModel) -> some View {
        let learned = vm.learnedMainAlgs.count + vm.learnedAlternativeAlgs.count
        if learned > 0 || !vm.algChoices.isEmpty || !vm.unknownAlgs.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                if learned > 0 {
                    Label(learnedSummary(vm: vm), systemImage: "checkmark.seal.fill")
                        .font(.footnote)
                        .foregroundColor(.green)
                }

                if !vm.algChoices.isEmpty {
                    Text("Which alg did you use? (\(vm.algChoices.count))")
                        .font(.headline)
                        .foregroundColor(.orange)
                    Text("These cases have several published algs with exactly the same moves, "
                         + "so the cube can't tell them apart. You can answer later — the "
                         + "training menu marks them with an orange book icon.")
                        .font(.caption)
                        .foregroundColor(.secondary)

                    ForEach(vm.algChoices) { choice in
                        Button { algChoice = choice } label: {
                            caseActionRow(label: vm.displayLabel(choice.pair),
                                          detail: "\(choice.candidates.count) algs",
                                          tint: .orange)
                        }
                        .buttonStyle(.plain)
                    }
                }

                unknownAlgSection(vm: vm)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16)
        }
    }

    /// Cases whose execution matches nothing published — the db has no alg with those moves in
    /// any reading (as executed, regripped, or as a setup/cyclic conjugate). Nothing can be
    /// picked, so the offer is to keep what the cube saw: tapping opens the same spelling flow
    /// as "add your own alg", seeded with the executed moves instead of a fresh capture.
    @ViewBuilder
    private func unknownAlgSection(vm: TrainingSessionViewModel) -> some View {
        if !vm.unknownAlgs.isEmpty {
            Text("Not in the alg database (\(vm.unknownAlgs.count))")
                .font(.headline)
                .foregroundColor(.blue)
            Text("These executions don't match any published alg. Tap one to save what you "
                 + "turned as your own alg for the case — you pick the grip and spell out "
                 + "each move (slice, wide, outer), then keep it as your main alg or an "
                 + "alternative.")
                .font(.caption)
                .foregroundColor(.secondary)

            ForEach(vm.unknownAlgs) { unknown in
                Button { unknownAlg = unknown } label: {
                    caseActionRow(label: vm.displayLabel(unknown.pair),
                                  detail: CustomAlgSpelling.reduceChords(unknown.moves)
                                      .flatMap { $0 }.joined(separator: " "),
                                  tint: .blue, detailMonospaced: true)
                }
                .buttonStyle(.plain)
            }
        }
    }

    /// One tappable case row on the finished screen: display letters, a detail line, chevron.
    private func caseActionRow(label: String, detail: String, tint: Color,
                               detailMonospaced: Bool = false) -> some View {
        HStack(spacing: 8) {
            Text(label)
                .font(.headline.monospaced())
                .frame(width: 56, alignment: .leading)
                .lineLimit(1)
                .minimumScaleFactor(0.6)
            Text(detail)
                .font(detailMonospaced ? Font.caption.monospaced() : Font.caption)
                .foregroundColor(.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 4)
            Image(systemName: "chevron.right")
                .font(.caption2.bold())
                .foregroundColor(.secondary)
        }
        .padding(.vertical, 8)
        .padding(.horizontal, 10)
        .background(tint.opacity(0.12))
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }

    private func learnedSummary(vm: TrainingSessionViewModel) -> String {
        var parts: [String] = []
        if !vm.learnedMainAlgs.isEmpty {
            parts.append("\(vm.learnedMainAlgs.count) main alg"
                         + (vm.learnedMainAlgs.count == 1 ? "" : "s") + " learned")
        }
        if !vm.learnedAlternativeAlgs.isEmpty {
            parts.append("\(vm.learnedAlternativeAlgs.count) alternative"
                         + (vm.learnedAlternativeAlgs.count == 1 ? "" : "s") + " recorded")
        }
        return parts.joined(separator: ", ")
    }

    // MARK: - Helpers

    private func phaseColor(_ phase: TrainingPhase) -> Color {
        switch phase {
        case .showingPair: return .blue
        case .executing:   return .orange
        default:           return .gray
        }
    }

    private func phaseLabel(_ phase: TrainingPhase) -> String {
        switch phase {
        case .showingPair: return "Waiting for first move…"
        case .executing:   return "Executing…"
        default:           return ""
        }
    }
}

// MARK: - Holder

/// Owns the session view model (which needs the environment to build, so it can't be a plain
/// `@StateObject` initializer) and **forwards its change notifications**.
///
/// The forwarding is load-bearing: `TrainingSessionView` reads the view model through a `let`
/// passed into its subview builders, so nothing in the view observes it directly. Without this,
/// the only thing re-rendering the session screen is `bluetooth` (an `@EnvironmentObject`,
/// published per BLE packet) — which hides the problem for everything that changes *because of*
/// a move, and exposes it for anything that doesn't. Learning mode's reveal is exactly that:
/// the 3 s timer set `revealedAlg` on time, but the alg only became visible on the user's next
/// turn, which is the opposite of what the reveal is for.
/// A full-screen blink as each case completes: green when it was executed within the repeat
/// threshold, red when over. Glanceable with both hands on the cube — the next case is
/// already up, so the verdict on the last one has to arrive without reading anything.
private struct CompletionFlashOverlay: View {
    let flash: TrainingSessionViewModel.CompletionFlash?

    var body: some View {
        Rectangle()
            .fill(flash?.underThreshold == false ? Color.red : Color.green)
            .ignoresSafeArea()
            .allowsHitTesting(false)
            .keyframeAnimator(initialValue: 0.0, trigger: flash?.id) { content, opacity in
                content.opacity(opacity)
            } keyframes: { _ in
                LinearKeyframe(0.4, duration: 0.06)
                CubicKeyframe(0, duration: 0.45)
            }
    }
}

final class ViewModelHolder: ObservableObject {
    @Published var viewModel: TrainingSessionViewModel? {
        didSet { forward(from: viewModel) }
    }
    private var viewModelChanges: AnyCancellable?

    private func forward(from vm: TrainingSessionViewModel?) {
        viewModelChanges = vm?.objectWillChange.sink { [weak self] in
            self?.objectWillChange.send()
        }
    }
}

// MARK: - "Which alg did you do?" sheet

/// The published algs one recorded execution could equally well have been — identical outer
/// moves, different written forms. Picking one records it into the user's algs for the case
/// (`UserAlgStore`): the main alg when they have none, otherwise an alternative. The same
/// question is offered inside `CaseAlgSheet` for cases answered later instead of now.
struct AlgChoiceSheet: View {
    /// The case's display letters (sheet title).
    let title: String
    let caseKey: String
    let candidates: [String]
    let onPick: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var userAlgs = UserAlgStore.shared

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(candidates, id: \.self) { alg in
                        Button {
                            onPick(alg)
                            dismiss()
                        } label: {
                            AlgChoiceRow(alg: alg, caseKey: caseKey)
                        }
                    }
                } footer: {
                    Text("These algs produce exactly the same outer-layer moves, so the cube "
                         + "can't tell them apart. Pick the one you executed — it becomes your "
                         + "main alg for the case, or an alternative if you already have one.")
                }
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Not now") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }
}

/// One alg row with its current standing in the user's set for the case.
struct AlgChoiceRow: View {
    let alg: String
    let caseKey: String
    @ObservedObject private var userAlgs = UserAlgStore.shared

    init(alg: String, caseKey: String) {
        self.alg = alg
        self.caseKey = caseKey
    }

    var body: some View {
        HStack {
            Text(alg)
                .font(.subheadline.monospaced())
                .foregroundColor(.primary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer()
            if userAlgs.mainAlg(forCase: caseKey) == alg {
                Text("Main")
                    .font(.caption2.bold())
                    .foregroundColor(.orange)
            } else if userAlgs.isAlternative(alg, forCase: caseKey) {
                Text("Alt")
                    .font(.caption2.bold())
                    .foregroundColor(.blue)
            }
        }
    }
}

// MARK: - Session-times density chart

/// Density plot (Gaussian KDE, reusing the solve tab's estimator) of every time recorded in
/// the finished session. The area past the repeat threshold — the attempts that counted as
/// failures — is filled red; the area under the threshold green, with a dotted rule between.
struct TrainingTimesDensityChart: View {
    let times: [Double]
    let threshold: Double

    var body: some View {
        let curve = SolveStatDensityView.densityCurve(values: times, baseStride: 0.25)
        let segments = Self.thresholdSegments(curve: curve, threshold: threshold)
        VStack(alignment: .leading, spacing: 4) {
            Text(String(format: "Times — threshold %.2f s", threshold))
                .font(.caption2.bold())
                .foregroundColor(.secondary)
            Chart {
                // `series:` is load-bearing: without it Charts merges the AreaMarks into one
                // series with a single style (see SolveStatDensityView).
                ForEach(segments.indices, id: \.self) { s in
                    ForEach(segments[s].points.indices, id: \.self) { i in
                        AreaMark(x: .value("Time", segments[s].points[i].x),
                                 y: .value("Density", segments[s].points[i].y),
                                 series: .value("Side", "\(s)"),
                                 stacking: .unstacked)
                            .foregroundStyle(segments[s].color.opacity(0.25))
                    }
                }
                ForEach(curve.points.indices, id: \.self) { i in
                    LineMark(x: .value("Time", curve.points[i].x),
                             y: .value("Density", curve.points[i].y))
                        .foregroundStyle(Color.accentColor)
                        .lineStyle(StrokeStyle(lineWidth: 1.5))
                }
                if curve.domain.contains(threshold) {
                    RuleMark(x: .value("Time", threshold))
                        .foregroundStyle(Color.red)
                        .lineStyle(StrokeStyle(lineWidth: 1, dash: [3, 3]))
                }
            }
            .chartXScale(domain: curve.domain)
            .chartXAxis {
                AxisMarks(values: curve.gridValues) { value in
                    AxisGridLine()
                    AxisValueLabel {
                        if let v = value.as(Double.self) {
                            Text(String(format: curve.stride < 1 ? "%.2f" : "%.0f", v))
                                .font(.system(size: 8))
                        }
                    }
                }
            }
            .chartYAxis(.hidden)
            .frame(height: 140)
        }
    }

    private struct Segment {
        let color: Color
        let points: [(x: Double, y: Double)]
    }

    /// Splits the KDE curve at the threshold into a green (under) and red (over) run. The
    /// boundary point is linearly interpolated; the red run starts a hair to the right so the
    /// two AreaMarks never share an x value (Charts would stack same-x marks into a spike).
    private static func thresholdSegments(curve: SolveStatDensityView.DensityCurve,
                                          threshold: Double) -> [Segment] {
        let pts = curve.points
        let lo = curve.domain.lowerBound
        let hi = curve.domain.upperBound
        if threshold <= lo { return [Segment(color: .red, points: pts)] }
        if threshold >= hi { return [Segment(color: .green, points: pts)] }
        var yAtThreshold = 0.0
        for i in 1..<pts.count where pts[i].x >= threshold {
            let (a, b) = (pts[i - 1], pts[i])
            let frac = b.x > a.x ? (threshold - a.x) / (b.x - a.x) : 0
            yAtThreshold = a.y + (b.y - a.y) * frac
            break
        }
        let eps = (hi - lo) * 1e-6
        let under = pts.filter { $0.x < threshold } + [(x: threshold, y: yAtThreshold)]
        let over = [(x: threshold + eps, y: yAtThreshold)] + pts.filter { $0.x > threshold }
        return [Segment(color: .green, points: under),
                Segment(color: .red, points: over)]
    }
}

// MARK: - Stat Pill

struct StatPill: View {
    let label: String
    let value: String
    var body: some View {
        VStack(spacing: 4) {
            Text(value)
                .font(.title2.bold().monospacedDigit())
            Text(label)
                .font(.caption)
                .foregroundColor(.secondary)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 10)
        .background(Color(.secondarySystemBackground))
        .clipShape(RoundedRectangle(cornerRadius: 12))
    }
}
