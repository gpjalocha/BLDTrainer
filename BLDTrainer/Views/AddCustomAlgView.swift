import SwiftUI
import Combine

/// Define a custom algorithm for a case by executing it on the Bluetooth cube.
///
/// Flow: pick a grip orientation (none, or one of the 24 regrips → `x <moves> x'`) →
/// execute the alg on the cube (auto-completes when the tracked state reaches the case's
/// target, the same `expectedState` mechanism training uses) → the raw stream is reduced into
/// parallel chords and each one is labeled in turn (EVERY chord, single moves included — a
/// recorded lone `U` is equally the wide `d`), each choice re-labeling the later chords for
/// its induced regrip; "Rest are outer" accepts the plain-outer default for what's left →
/// save as the case's main alg or as an alternative, which injects it into the lookup tables
/// (see `UserCustomAlgStore`).
///
/// With `capturedMoves` supplied the execute phase is skipped: the app already watched the user
/// perform this exact alg — in a training session or a solve, where an execution no published
/// alg explains is recorded by itself (`UserCustomAlgStore.recordUnspelled`) — so re-turning it
/// on the cube would only risk a different stream, and no cube is needed at all. Everything
/// after the grip step is identical; saving replaces the recorded guess, and the grip step
/// offers to throw that guess away instead.
struct AddCustomAlgView: View {
    /// The case state the alg must produce from solved (finish detection compares to this).
    let target: CubeState
    /// The blddb table this case belongs to — the custom alg merges into it.
    let preferred: AlgDBTable
    /// nil = capture the alg from the cube; non-nil = an already-recorded execution to spell
    /// out (reduced by the chord engine, so `R R' R` / `U' U'` arrive as `R` / `U2`).
    var capturedMoves: [String]? = nil
    /// Only needed to capture, i.e. without `capturedMoves`.
    let bluetooth: BluetoothManager?
    var onSaved: (() -> Void)? = nil

    @Environment(\.dismiss) private var dismiss

    private enum Phase { case regrip, execute, label }
    @State private var phase: Phase = .regrip
    /// Save as the case's main alg, or as an alternative alongside one they already perform.
    @State private var saveAsMain = true

    // Regrip choice
    @State private var regripIndex = 0    // into CustomAlgSpelling.rotations (0 = none)
    /// Also set the inverse alg as the main for the inverse case — only meaningful for
    /// 3-cycles (corner/edge), where the reverse cycle is solved by the inverse alg.
    @State private var alsoInverse = true

    /// Whether the inverse-case option applies: corner/edge cycle cases only.
    private var isThreeCycle: Bool { preferred == .corner || preferred == .edge }

    // Capture
    @State private var captured: [String] = []
    @State private var tracked = CubeState()
    @State private var moveSub: AnyCancellable?

    // Labeling
    @State private var chords: [[String]] = []
    @State private var chordIndex = 0
    /// Hand frame *before* each chord — `frames[i]` is the frame chord `i` is labeled in, so
    /// stepping back is just dropping the last entry (a frame can't be recomputed from a
    /// single chord: it is the accumulated drift of every choice made so far).
    @State private var frames: [CustomAlgSpelling.FrameMap] = []
    @State private var chosen: [[String]] = []

    private var frame: CustomAlgSpelling.FrameMap { frames.last ?? CustomAlgSpelling.identityFrame }

    private var rotations: [CustomAlgSpelling.Rotation] { CustomAlgSpelling.rotations }

    var body: some View {
        NavigationStack {
            Group {
                switch phase {
                case .regrip:  regripPhase
                case .execute: executePhase
                case .label:   labelPhase
                }
            }
            .padding()
            .navigationTitle("Add Your Own Alg")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { moveSub?.cancel(); dismiss() }
                }
            }
        }
        .presentationDetents([.large])
        // A case that already has a main alg is getting a second one far more often than a
        // replacement — start on "Alternative" there, on "Main alg" when there is none.
        .onAppear {
            let main = UserAlgStore.shared.mainAlg(forCase: AlgDatabase.stateKey(target))
            // A recorded guess that is already the main alg is being corrected, not joined.
            saveAsMain = main == nil || main == recordedGuess?.display
        }
        .onDisappear { moveSub?.cancel() }
    }

    /// The auto-recorded entry these captured moves belong to, if that is what is being spelled.
    private var recordedGuess: CustomAlgEntry? {
        guard let capturedMoves else { return nil }
        let key = RawMoveKey.canonical(capturedMoves).key
        return UserCustomAlgStore.shared.unspelled(forState: AlgDatabase.stateKey(target))
            .first { $0.rawKey == key }
    }

    // MARK: Phase A — grip orientation

    private var regripPhase: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Grip orientation")
                .font(.headline)
            Text("If you execute this alg with a whole-cube regrip, pick it — the alg will be "
                 + "shown as a conjugate (e.g. x … x'). Otherwise leave \"No regrip\".")
                .font(.caption)
                .foregroundColor(.secondary)

            ScrollView {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 4), spacing: 8) {
                    ForEach(rotations.indices, id: \.self) { i in
                        Button {
                            regripIndex = i
                        } label: {
                            Text(rotations[i].label)
                                .font(.footnote.monospaced())
                                .frame(maxWidth: .infinity, minHeight: 34)
                                .background(regripIndex == i ? Color.accentColor.opacity(0.25)
                                                             : Color(.secondarySystemBackground))
                                .overlay(RoundedRectangle(cornerRadius: 6)
                                    .stroke(regripIndex == i ? Color.accentColor : .clear, lineWidth: 1.5))
                                .cornerRadius(6)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            Spacer()

            if let moves = capturedMoves {
                VStack(alignment: .leading, spacing: 4) {
                    Text("What the cube recorded")
                        .font(.caption).foregroundColor(.secondary)
                    Text(CustomAlgSpelling.reduceChords(moves)
                        .map { $0.joined(separator: " ") }.joined(separator: "  "))
                        .font(.body.monospaced())
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(10)
                .background(Color(.secondarySystemBackground))
                .cornerRadius(8)

                Button {
                    useCapturedMoves(moves)
                } label: {
                    Text("Continue").frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                if let guess = recordedGuess {
                    Button("Don't keep this alg", role: .destructive) {
                        UserCustomAlgStore.shared.discard(guess)
                        onSaved?()
                        dismiss()
                    }
                    .frame(maxWidth: .infinity)
                }
            } else {
                if !isCubeConnected {
                    Text("Connect a cube first (Connect tab).")
                        .font(.footnote).foregroundColor(.orange)
                }
                Button {
                    startCapture()
                } label: {
                    Text("Start — execute on the cube")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .disabled(!isCubeConnected)
            }
        }
    }

    // MARK: Phase B — execute on the cube

    private var executePhase: some View {
        VStack(spacing: 18) {
            Spacer()
            Image(systemName: "cube")
                .font(.system(size: 44))
                .foregroundColor(.accentColor)
            Text("Execute the alg on the cube")
                .font(.title3.bold())
                .multilineTextAlignment(.center)
            Text("Start from a solved cube and turn the algorithm. It completes automatically "
                 + "when the case is reached.")
                .font(.caption)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
            if regripIndex != 0 {
                Text("Regrip: \(rotations[regripIndex].label) — hold the cube rotated and turn as your hands see it.")
                    .font(.caption2)
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
            }

            Text(captured.isEmpty ? "…" : capturedReducedText)
                .font(.title3.monospaced())
                .frame(maxWidth: .infinity, minHeight: 44)
                .padding(8)
                .background(Color(.secondarySystemBackground))
                .cornerRadius(8)

            Spacer()
            Button("Restart", role: .destructive) { resetCapture() }
                .buttonStyle(.bordered)
        }
    }

    private var capturedReducedText: String {
        CustomAlgSpelling.reduceChords(captured).map { $0.joined(separator: " ") }
            .joined(separator: "  ")
    }

    // MARK: Phase C — label the parallel chords

    private var labelPhase: some View {
        VStack(alignment: .leading, spacing: 16) {
            // Assembled so far, with the still-unlabeled remainder previewed in grey.
            VStack(alignment: .leading, spacing: 4) {
                Text("Your alg")
                    .font(.caption).foregroundColor(.secondary)
                (Text(labeledSoFar.isEmpty ? "…" : labeledSoFar)
                 + Text(pendingPreview.isEmpty ? "" : " " + pendingPreview)
                    .foregroundColor(.secondary)
                 + Text(regripSuffix.isEmpty ? "" : " " + regripSuffix))
                    .font(.body.monospaced())
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(10)
            .background(Color(.secondarySystemBackground))
            .cornerRadius(8)

            if chordIndex < chords.count {
                let opts = CustomAlgSpelling.options(forRawChord: chords[chordIndex], frame: frame)
                Text("How did you turn this? (\(chordIndex + 1) of \(chords.count))")
                    .font(.headline)
                Text("Every option below is the same turn on the cube — pick the notation your "
                     + "hands executed. A slice or wide choice re-labels the later moves to the "
                     + "regrip it implies.")
                    .font(.caption).foregroundColor(.secondary)
                ScrollView {
                    VStack(spacing: 8) {
                        ForEach(opts) { opt in
                            Button {
                                pick(opt)
                            } label: {
                                HStack {
                                    Text(opt.label).font(.body.monospaced())
                                    Spacer()
                                    if opt.isOuterOnly {
                                        Text("outer").font(.caption2).foregroundColor(.secondary)
                                    }
                                }
                                .padding(.vertical, 10).padding(.horizontal, 12)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(Color(.secondarySystemBackground))
                                .cornerRadius(8)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                HStack {
                    Button("Back") { stepBack() }
                        .buttonStyle(.bordered)
                        .disabled(chordIndex == 0)
                    Spacer()
                    Button("Rest are outer") { acceptOuterForRest() }
                        .buttonStyle(.bordered)
                }
            } else {
                Spacer()
                HStack {
                    Button("Back") { stepBack() }
                        .buttonStyle(.bordered)
                        .disabled(chordIndex == 0)
                    Spacer()
                }
                // Main vs alternative: one case can genuinely be executed two different ways
                // (a second alg the user also performs), and an alternative must not silently
                // replace the alg they mainly use.
                Picker("Save as", selection: $saveAsMain) {
                    Text("Main alg").tag(true)
                    Text("Alternative").tag(false)
                }
                .pickerStyle(.segmented)
                Text(saveAsMain
                     ? "Becomes the alg shown for this case (learning mode, reconstructions)."
                     : "Recorded as another alg you also perform for this case.")
                    .font(.caption).foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if isThreeCycle {
                    Toggle(isOn: $alsoInverse) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Also record the inverse on the inverse case")
                            Text("Files \(invertedDisplay) the same way for the reverse 3-cycle.")
                                .font(.caption2).foregroundColor(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                Button {
                    save()
                } label: {
                    Text("Save alg").frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
            }
            Spacer()
        }
    }

    /// The pretty alg for the chords chosen so far, wrapped in the regrip.
    private var currentDisplay: String {
        CustomAlgSpelling.display(chordTokens: chosen, regrip: rotations[regripIndex])
    }

    /// The regrip's opening rotation plus the chords labeled so far (the closing rotation is
    /// appended separately, after the greyed preview of what is still unlabeled).
    private var labeledSoFar: String {
        (rotations[regripIndex].tokens + chosen.flatMap { $0 }).joined(separator: " ")
    }

    /// The regrip's closing rotation — the opening tokens reversed and inverted.
    private var regripSuffix: String {
        let tokens = rotations[regripIndex].tokens
        return tokens.isEmpty ? "" : Self.invertAlg(tokens.joined(separator: " "))
    }

    /// The not-yet-labeled remainder, spelled with its pure-outer defaults — shown greyed
    /// after the chosen part so the whole alg is visible while stepping through it.
    private var pendingPreview: String {
        var f = frame
        var out: [String] = []
        for chord in chords[chordIndex...] {
            let opt = CustomAlgSpelling.options(forRawChord: chord, frame: f)[0]
            out += opt.tokens
            f = CustomAlgSpelling.advance(frame: f, picking: opt)
        }
        return out.joined(separator: " ")
    }

    /// The inverse alg (reverse the tokens, invert each) — solves the reverse 3-cycle.
    private var invertedDisplay: String { Self.invertAlg(currentDisplay) }

    /// Reverse and invert an alg string, notation-agnostic (outer/slice/wide/rotation).
    static func invertAlg(_ alg: String) -> String {
        alg.split(separator: " ").reversed().map { tok -> String in
            let s = String(tok)
            if s.hasSuffix("2") { return s }
            if s.hasSuffix("'") { return String(s.dropLast()) }
            return s + "'"
        }.joined(separator: " ")
    }

    // MARK: Flow

    private var isCubeConnected: Bool { bluetooth?.isCubeConnected == true }

    /// Skip the capture phase with an execution the app already recorded.
    private func useCapturedMoves(_ moves: [String]) {
        captured = moves
        tracked = target
        finishCapture()
    }

    private func startCapture() {
        resetCapture()
        phase = .execute
        moveSub = bluetooth?.movePublisher.sink { event in
            guard phase == .execute else { return }
            captured.append(event.moveString)
            tracked.applyMoveString(event.moveString)
            if tracked == target { finishCapture() }
        }
    }

    private func resetCapture() {
        captured = []
        tracked = CubeState()
    }

    private func finishCapture() {
        moveSub?.cancel()
        moveSub = nil
        chords = CustomAlgSpelling.reduceChords(captured)
        chordIndex = 0
        chosen = []
        frames = [rotations[regripIndex].map]
        phase = .label
    }

    private func pick(_ opt: CustomAlgSpelling.Spelling) {
        chosen.append(opt.tokens)
        frames.append(CustomAlgSpelling.advance(frame: frame, picking: opt))
        chordIndex += 1
    }

    /// Undo the previous chord's choice and ask about it again.
    private func stepBack() {
        guard chordIndex > 0 else { return }
        chosen.removeLast()
        frames.removeLast()
        chordIndex -= 1
    }

    /// Accept the pure-outer default for every remaining chord — the common case, so it
    /// shouldn't cost one tap per move.
    private func acceptOuterForRest() {
        while chordIndex < chords.count {
            pick(CustomAlgSpelling.options(forRawChord: chords[chordIndex], frame: frame)[0])
        }
    }

    private func save() {
        let rawKey = RawMoveKey.canonical(captured).key
        guard !rawKey.isEmpty else { dismiss(); return }
        UserCustomAlgStore.shared.add(CustomAlgEntry(
            table: preferred.rawValue, rawKey: rawKey,
            stateKey: AlgDatabase.stateKey(target), display: currentDisplay),
            asMain: saveAsMain)

        // Also register the inverse alg for the reverse 3-cycle (opt-in, cycles only).
        if alsoInverse, isThreeCycle {
            let invRawKey = RawMoveKey.canonical(captured.reversed().map(Self.invertMove)).key
            if !invRawKey.isEmpty {
                UserCustomAlgStore.shared.add(CustomAlgEntry(
                    table: preferred.rawValue, rawKey: invRawKey,
                    stateKey: AlgDatabase.stateKey(target.inverse),
                    display: invertedDisplay),
                    asMain: saveAsMain)
            }
        }
        onSaved?()
        dismiss()
    }

    private static func invertMove(_ m: String) -> String {
        if m.hasSuffix("2") { return m }
        if m.hasSuffix("'") { return String(m.dropLast()) }
        return m + "'"
    }
}
