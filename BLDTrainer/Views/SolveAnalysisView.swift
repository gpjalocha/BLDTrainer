import SwiftUI
import Charts
import UIKit

struct SolveAnalysisView: View {
    let analysis: [AnalyzedAlg]
    /// The scramble this solve was performed on (space-separated moves). Shown as a header row
    /// above the reconstruction; empty for legacy entries recorded before it was captured.
    var scramble: String = ""
    var memoTime: Double = 0
    /// Per-move timestamps (seconds from timer start) of the analyzed solve — drives the
    /// execution staircase graph. Empty for entries without raw move data (graph hidden).
    var moveTimes: [Double] = []
    /// When the timer was stopped (memo + exec), i.e. the x-axis right edge of the graph.
    var finishTime: Double = 0
    /// Set while the user is scrubbing the graph, so the enclosing pager suppresses its
    /// simultaneous page-swipe gesture (a scrub is a horizontal drag too).
    var isScrubbing: Binding<Bool> = .constant(false)
    /// Raw solve-stream indices of executed moves blamed for a DNF by `SolveMistakeLocalizer` —
    /// rendered in yellow (mapped onto rows via each alg's `rawIndices`). Empty when the solve
    /// wasn't a localizable DNF.
    var extraMoveIndices: Set<Int> = []
    /// Live cube, when available — enables the ambiguous rows' "Add your own alg", which is
    /// captured on the cube. (Unrecognized and newly recorded rows don't need one: their moves
    /// are already in the solve.)
    var bluetooth: BluetoothManager? = nil
    /// The stored solve this reconstruction belongs to, when there is one — picking "which alg
    /// did I do" on a row writes the choice back onto that entry so the solve reopens showing
    /// it (`SolveTimesStorage.setAlgPick`). Nil = the choice is only recorded into the user's
    /// alg set for the case.
    var solveID: UUID? = nil
    var solveType: SolveType? = nil
    /// The picks already stored on that entry (row index -> alg text), read once by the caller
    /// rather than looked up per body evaluation — playback re-renders this view ~60×/s.
    var storedAlgPicks: [Int: String] = [:]

    /// Transient "copied" confirmation after tapping the scramble row or the solution card.
    @State private var showCopiedToast = false
    @State private var copiedMessage = "Copied"
    /// Re-renders the solution card when a main alg is chosen (an ambiguous row's button
    /// resolves to the picked alg and loses its border).
    @ObservedObject private var userAlgs = UserAlgStore.shared
    /// Re-render when a custom alg is added (an unrecognized/ambiguous row re-resolves).
    @ObservedObject private var customAlgs = UserCustomAlgStore.shared
    /// The ambiguous row whose alg list is being shown, if any.
    @State private var algPicker: AmbiguousAlgPickerInfo?
    /// Picks made in this session, layered over `storedAlgPicks` (which stays the caller's
    /// snapshot — re-reading storage per body evaluation would cost a linear scan per frame).
    @State private var pickEdits: [Int: String] = [:]
    /// Row index -> the alg the user says they executed there.
    private var algPicks: [Int: String] {
        storedAlgPicks.merging(pickEdits) { _, new in new }
    }
    /// The case for which the user is defining a custom alg, if any (drives the add sheet).
    @State private var addAlgContext: AddAlgContext?
    /// Scrub position driven by dragging over the execution staircase — the 3D
    /// player follows it. Nil when not scrubbing.
    @State private var playerScrub: Double?
    /// One-shot seek target for the 3D player (tap a reconstruction row).
    @State private var playerSeek: Double?
    /// The instant the 3D player is currently showing — drives the synchronized
    /// cursor in the staircase and the highlighted solution row. Nil = at rest.
    @State private var playhead: Double?
    /// The timed schedule the 3D player replays, built once per solve (the native
    /// build does blddb lookups, so it must stay off the per-frame render path —
    /// playback re-renders this view ~60×/s to move the cursor).
    @State private var builtSchedule: ReconstructionSchedule?

    /// Native-notation schedule (slices/wides/rotations, per the solution rows),
    /// falling back to the raw outer stream if there's no usable analysis.
    private func buildSchedule() -> ReconstructionSchedule {
        let scrambleMoves = scramble.split(separator: " ").map(String.init)
        let scrambleState = CubeRenderModel.apply(CubeRenderModel.solved(), sequence: scrambleMoves)
        let schedule: ReconstructionSchedule
        let rows = nativeRows()
        if let native = ReconstructionSchedule.buildNative(
            rows: rows, scramble: scrambleState,
            memoTime: memoTime, finishTime: finishTime) {
            schedule = native
        } else {
            schedule = ReconstructionSchedule.build(
                analysis: analysis, moveTimes: moveTimes,
                scrambleMoves: scrambleMoves, finishTime: finishTime)
        }
        debugDumpStreams(schedule: schedule, rows: rows)
        return schedule
    }

    /// Prints the two move streams to the Xcode console when a reconstruction opens:
    /// (1) the raw Bluetooth outer-move stream with its timestamps, and (2) the
    /// processed schedule the 3D player replays (native slices/wides/rotations,
    /// chords sharing a completion time). Each line is `<move> <time>` — e.g.
    /// `R 7.87`. DEBUG-only; no effect on release builds.
    private func debugDumpStreams(schedule: ReconstructionSchedule,
                                  rows: [ReconstructionSchedule.NativeRow]) {
        #if DEBUG
        func tok(_ base: Character, _ amount: Int) -> String {
            String(base) + (amount == 2 ? "2" : amount == 3 ? "'" : "")
        }
        // Span each native token stands for in raw quarter-turns (mirror of
        // ReconstructionSchedule.rawSpan): face/wide = quarters, slice = 2×.
        func span(_ s: String) -> Int {
            guard let t = CubeRenderModel.parse(s) else { return 0 }
            if t.base == "x" || t.base == "y" || t.base == "z" { return 0 }
            let q = t.amount == 2 ? 2 : 1
            return (t.base == "M" || t.base == "E" || t.base == "S") ? 2 * q : q
        }

        // (0) Per-row alignment diagnostics — why a row renders raw at all (`reason`),
        // whether the player ACCEPTED its native tokens (they must reproduce the row's
        // raw transition, else `buildNative` silently replays the raw outer moves and a
        // slice shows as its wire components), and whether the token↔timestamp mapping
        // is exact (spanSum == rawCount) or falls back to proportional.
        let resolved = resolvedRows()
        var running = CubeRenderModel.apply(CubeRenderModel.solved(),
                                            sequence: scramble.split(separator: " ").map(String.init))
        var diag = "── Reconstruction: per-row alignment ──\n"
        for (i, row) in rows.enumerated() {
            let nr = row.rawTimes.count
            let truth = CubeRenderModel.apply(running, sequence: row.rawMoves)
            defer { running = truth }
            let why = i < resolved.count ? resolved[i].reason : "?"
            guard let nt = row.nativeTokens else {
                diag += "row \(i): RAW (no native: \(why))  raw=\(row.rawMoves.joined(separator: " ")) [\(nr)]\n"
                continue
            }
            let accepted = CubeRenderModel.apply(running, sequence: nt) == truth
            let sum = nt.reduce(0) { $0 + span($1) }
            let mode = (nr > 0 && sum == nr) ? "spans✓" : "PROPORTIONAL"
            diag += "row \(i): \(accepted ? "NATIVE" : "RAW (native rejected: does not reproduce the raw transition)")"
            diag += "  \(mode) sum=\(sum) nr=\(nr)  [\(why)]\n"
            diag += "   raw=\(zip(row.rawMoves, row.rawTimes).map { String(format: "%@@%.2f", $0.0, $0.1) }.joined(separator: " "))\n"
            diag += "   native=\(nt.joined(separator: " "))\n"
        }
        DebugLog.log(diag)

        // (1) Raw stream: every (rawIndex, move) pair across the analysis, in stream
        // order, timed by `moveTimes`.
        var rawPairs: [(idx: Int, move: String)] = []
        for alg in analysis {
            for (m, ri) in zip(alg.moves, alg.rawIndices) where ri != nil {
                rawPairs.append((ri!, m))
            }
        }
        rawPairs.sort { $0.idx < $1.idx }

        var lines = "── Reconstruction: raw Bluetooth stream (\(rawPairs.count) moves) ──\n"
        for p in rawPairs {
            let t = p.idx < moveTimes.count ? moveTimes[p.idx] : finishTime
            lines += String(format: "%@ %.2f\n", p.move, t)
        }

        // (2) Processed schedule the player replays (slices/wides/rotations, chords).
        lines += "── Reconstruction: processed schedule (\(schedule.moves.count) moves) ──\n"
        for m in schedule.moves {
            lines += String(format: "%@ %.2f\n", tok(m.base, m.amount), m.time)
        }
        DebugLog.log(lines)
        #endif
    }

    /// One `NativeRow` per analyzed alg: its raw outer moves + timestamps (source of
    /// truth) plus the native display tokens the solution card shows, when the row
    /// matched cleanly. `buildNative` uses the native tokens only where they
    /// reproduce the raw transition, so the replay always solves — which is why this
    /// takes `playerTokens` rather than the card's own tokens (the cross-seam residue
    /// combination is the one difference; see `ResolvedRow.playerTokens`).
    private func nativeRows() -> [ReconstructionSchedule.NativeRow] {
        var rows: [ReconstructionSchedule.NativeRow] = []
        let native = resolvedRows().map(\.playerTokens)
        for (ai, alg) in analysis.enumerated() {
            // Raw outer moves of this row, in stream order (drop synthetic seam moves).
            let pairs: [(idx: Int, move: String)] = zip(alg.moves, alg.rawIndices)
                .compactMap { m, ri in ri.map { (idx: $0, move: m) } }
                .sorted { $0.idx < $1.idx }
            let rawIndices = pairs.map(\.idx)
            let rawMoves = pairs.map(\.move)
            let rawTimes = rawIndices.map { $0 < moveTimes.count ? moveTimes[$0] : finishTime }
            rows.append(.init(rawMoves: rawMoves, rawTimes: rawTimes, rawIndices: rawIndices,
                              algIndex: ai, nativeTokens: ai < native.count ? native[ai] : nil))
        }
        return rows
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                if analysis.isEmpty {
                    Text("No analysis yet")
                        .foregroundColor(.secondary)
                        .frame(maxWidth: .infinity)
                        .padding(.top, 40)
                } else {
                    if !scramble.isEmpty {
                        scrambleRow
                    }
                    if !moveTimes.isEmpty, finishTime > memoTime {
                        if !scramble.isEmpty, let schedule = builtSchedule {
                            CubeReconstructionPlayer(schedule: schedule,
                                                     lowerBound: memoTime,
                                                     extraMoveIndices: extraMoveIndices,
                                                     externalScrub: playerScrub,
                                                     seekRequest: $playerSeek,
                                                     interacting: isScrubbing,
                                                     playhead: $playhead)
                                // Reset playback state when a different solve loads.
                                .id(scramble + "|" + String(finishTime))
                        }
                        SolveExecutionGraphView(analysis: analysis,
                                                moveTimes: moveTimes,
                                                memoTime: memoTime,
                                                finishTime: finishTime,
                                                isScrubbing: isScrubbing,
                                                scrubTimeOut: $playerScrub,
                                                playhead: playhead)
                    }
                    solutionCard
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
        }
        .overlay(alignment: .top) {
            if showCopiedToast {
                Label(copiedMessage, systemImage: "doc.on.doc.fill")
                    .font(.caption.bold())
                    .foregroundColor(.white)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(Capsule().fill(Color.black.opacity(0.75)))
                    .padding(.top, 12)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        // Build the (native) schedule once per solve, off the playback render path.
        .task(id: scramble + "|" + String(finishTime)) {
            playhead = nil
            // Row picks belong to ONE solve; the Solve tab reuses this view for the next one.
            if !pickEdits.isEmpty { pickEdits = [:] }
            builtSchedule = buildSchedule()
        }
        // Rebuild in place when the user picks a different equivalent alg (changes a
        // row's native tokens): the player takes the new schedule as a prop, so its
        // cursor/position persist — only the notation the cube turns updates.
        .onChange(of: userAlgs.revision) { _ in
            builtSchedule = buildSchedule()
        }
        // A pick that only confirms an alg the store already knows leaves `revision`
        // untouched, so the row-level choice needs its own rebuild trigger.
        .onChange(of: pickEdits) { _ in
            builtSchedule = buildSchedule()
        }
    }

    /// Tapping copies the scramble to the pasteboard (to paste into a timer, a reconstruction
    /// tool, or a message) and flashes a confirmation.
    private var scrambleRow: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text("Scramble").font(.subheadline.bold())
                Image(systemName: "doc.on.doc")
                    .font(.caption2)
                    .foregroundColor(.secondary)
                Spacer()
            }
            Text(scramble)
                .font(.system(size: 15, weight: .medium, design: .monospaced))
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(Color(.secondarySystemBackground))
        .cornerRadius(8)
        .contentShape(Rectangle())
        .onTapGesture { copyScramble() }
    }

    private func copyScramble() {
        UIPasteboard.general.string = scramble
        flashCopied("Scramble copied")
    }

    private func flashCopied(_ message: String) {
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        copiedMessage = message
        withAnimation(.easeOut(duration: 0.2)) { showCopiedToast = true }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) {
            withAnimation(.easeIn(duration: 0.25)) { showCopiedToast = false }
        }
    }

    // MARK: - Solution card

    /// One line of the solution: the alg's moves plus its trailing `// …` comment (case label,
    /// cancellation/mistake annotations, cumulative/segment times), and the same content as a
    /// plain string for the pasteboard. The moves and comment are kept as separate `Text`s so
    /// an ambiguous row (`picker != nil`) can render the moves part as a bordered button.
    private struct SolutionLine {
        let movesText: Text
        let commentText: Text
        let plain: String
        let picker: AmbiguousAlgPickerInfo?
        /// Set on a row whose alg isn't published — unrecognized, or auto-recorded as a new alg
        /// and still waiting to be spelled out. Tapping the moves opens the spelling flow.
        var addContext: AddAlgContext? = nil
        /// This alg's execution span — the row is highlighted while the playback
        /// cursor sits inside it.
        var algStart: Double = 0
        var algEnd: Double = 0
    }

    /// The whole reconstruction as one copyable block, one line per alg:
    /// `<alg> // <case> [annotations] <cumulative>/<segment>`. Tapping anywhere copies the
    /// plain-text solution (memo line included), like the scramble row.
    private var solutionCard: some View {
        let lines = solutionLines()
        return VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Text("Solution").font(.subheadline.bold())
                Image(systemName: "doc.on.doc")
                    .font(.caption2)
                    .foregroundColor(.secondary)
                Spacer()
            }
            Text(memoLine)
                .font(.system(size: 13, weight: .medium, design: .monospaced))
                .foregroundColor(.secondary)
                .padding(.bottom, 6)
            ForEach(lines.indices, id: \.self) { i in
                solutionLineView(lines[i])
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(Color(.secondarySystemBackground))
        .cornerRadius(8)
        .contentShape(Rectangle())
        .onTapGesture { copySolution() }
        .sheet(item: $algPicker) { info in
            AmbiguousAlgPickerSheet(info: info, canAddCustom: bluetooth != nil,
                                    onPick: { alg in recordPick(alg, for: info) },
                                    onAddCustom: {
                // Dismiss the picker, then open the capture flow for this case.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                    addAlgContext = AddAlgContext(target: info.target, preferred: info.table)
                }
            })
        }
        .sheet(item: $addAlgContext) { ctx in
            AddCustomAlgView(target: ctx.target, preferred: ctx.preferred,
                             capturedMoves: ctx.capturedMoves, bluetooth: bluetooth)
        }
    }

    /// The user answered "this is the alg I did on that row": remember it for this solve (so
    /// the reconstruction reopens showing it) and record it into their alg set for the case —
    /// main when the case has none yet, otherwise an alternative alongside the existing main.
    private func recordPick(_ alg: String, for info: AmbiguousAlgPickerInfo) {
        pickEdits[info.rowIndex] = alg
        UserAlgStore.shared.recordUsage(alg, forCase: info.caseKey)
        if let solveID, let solveType {
            SolveTimesStorage.shared.setAlgPick(type: solveType, id: solveID,
                                                row: info.rowIndex, alg: alg)
        }
    }

    /// A normal line is one wrapping Text (moves + comment). An ambiguous line renders its
    /// moves inside a bordered button (tap = pick which of the key's algs was executed);
    /// the button takes tap priority over the card's copy gesture.
    @ViewBuilder
    private func solutionLineView(_ line: SolutionLine) -> some View {
        Group {
            if let picker = line.picker {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Button { algPicker = picker } label: {
                        line.movesText
                            .multilineTextAlignment(.leading)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 2)
                            .overlay(RoundedRectangle(cornerRadius: 6)
                                .stroke(Color.accentColor
                                    .opacity(picker.needsChoice ? 0.6 : 0.18), lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                    line.commentText
                        .fixedSize(horizontal: false, vertical: true)
                }
            } else if let ctx = line.addContext {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Button { addAlgContext = ctx } label: {
                        HStack(spacing: 4) {
                            line.movesText
                            Image(systemName: "plus.circle").font(.caption2)
                        }
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                        .overlay(RoundedRectangle(cornerRadius: 6)
                            .stroke(style: StrokeStyle(lineWidth: 1, dash: [3]))
                            .foregroundColor(.accentColor.opacity(0.7)))
                    }
                    .buttonStyle(.plain)
                    line.commentText
                        .fixedSize(horizontal: false, vertical: true)
                }
            } else {
                (line.movesText + line.commentText)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .modifier(ActiveRowHighlight(active: isRowActive(line)))
    }

    /// True when the playback cursor is inside this row's alg span (the row the cube
    /// is currently executing). Read live so it tracks playback without rebuilding lines.
    private func isRowActive(_ line: SolutionLine) -> Bool {
        guard let t = playhead, line.algEnd > line.algStart else { return false }
        return t >= line.algStart && t <= line.algEnd
    }

    private var memoLine: String {
        String(format: "// memo %.2f", memoTime)
    }

    private func copySolution() {
        UIPasteboard.general.string =
            ([memoLine, ""] + solutionLines().map(\.plain)).joined(separator: "\n")
        flashCopied("Solution copied")
    }

    private func solutionLines() -> [SolutionLine] {
        var lines: [SolutionLine] = []
        var prevEnd = memoTime
        var prevCancel: [String] = []
        let resolved = resolvedRows()
        for (i, alg) in analysis.enumerated() {
            let trailing = alg.canceledMoves.map { $0.split(separator: " ").map(String.init) } ?? []
            lines.append(solutionLine(alg, rowIndex: i, prevEndTime: prevEnd,
                                      leadingCancel: prevCancel, trailingCancel: trailing,
                                      resolved: i < resolved.count ? resolved[i] : nil))
            if alg.endTime > 0 { prevEnd = alg.endTime }
            prevCancel = trailing
        }
        return lines
    }

    /// Builds one alg's line. The moves part is the joined blddb alg when the row matched
    /// cleanly; a row with in-alg corrections (red) or DNF-localizer highlights (yellow) shows
    /// the executed moves instead, colored inline — the mistake is part of the main line, not a
    /// separate expandable sub-row.
    ///
    /// Seam cancellations are displayed APPLIED: every line shows only what the user's hands
    /// actually turned. The analyzer's synthetic seam moves (the cancel appended to the first
    /// alg, its inverse prepended to the next) are merged into the matched db alg's edge token
    /// with real layer algebra (`MoveTokenAlgebra.applySeams` — a full cancel disappears, a
    /// partial one changes the token: a leading `U2` under a cancelled `U` displays as `U'`,
    /// an edge `M` under a cancelled `R` as `r'`), any residue is combined across the seam
    /// (`resolvedRows`), and raw-shown rows simply strip the synthetic slots (the
    /// executed stream already contains the net seam moves). The first alg carries the orange
    /// "<moves> cancels into" comment. `resolved` is this row's entry from `resolvedRows()` —
    /// the single source of BOTH native branches' display (and of what the player replays).
    private func solutionLine(_ alg: AnalyzedAlg, rowIndex: Int, prevEndTime: Double,
                              leadingCancel: [String], trailingCancel: [String],
                              resolved: ResolvedRow?) -> SolutionLine {
        // Mistake blocks are unparseable by definition — skip the lookup and keep their
        // raw-moves rendering (they carry their own red label).
        let isMistake: Bool = { if case .mistake = alg.type { return true }; return false }()
        // Row-local offsets of the DNF localizer's blamed moves (yellow): a move is highlighted
        // when its raw-stream index is blamed; synthetic seam moves (rawIndices nil) never are.
        let highlightOffsets: Set<Int> = extraMoveIndices.isEmpty ? [] :
            Set(alg.rawIndices.indices.filter { alg.rawIndices[$0].map(extraMoveIndices.contains) == true })
        let row = rowMatch(for: alg, rowIndex: rowIndex, isMistake: isMistake,
                           highlights: highlightOffsets)

        // Synthetic seam moves actually present at this row's edges (0 when the expected
        // slots aren't all synthetic — then the display keeps the full alg rather than
        // merging with wrong algebra).
        let leadK = seamCount(leadingCancel, in: alg, leading: true)
        let trailK = seamCount(trailingCancel, in: alg, leading: false)

        var movesText: Text
        let plainMoves: String
        var picker: AmbiguousAlgPickerInfo?
        if let match = row.match, match.correctionIndices.isEmpty, highlightOffsets.isEmpty {
            let tokens = resolved?.tokens ?? MoveTokenAlgebra.applySeams(
                displayAlg: match.displayAlg,
                leadingCancel: leadingCancel, applyLeading: leadK > 0,
                trailingCancel: trailingCancel, applyTrailing: trailK > 0)
            let display = tokens.joined(separator: " ")
            movesText = Text(display)
            plainMoves = display
            // Same executed moves, several published written forms — the cube can't tell them
            // apart, so the row stays pickable. It is only *highlighted* as unsettled when
            // nothing resolves it: no explicit pick on this row, and either no alg of the
            // user's matches the key or several of theirs do (main plus an equivalent
            // alternative — exactly the "sometimes I regrip, sometimes I don't" case).
            if match.alternatives.count > 1, !match.isConjugate, let caseKey = match.caseKey {
                let picked = algPicks[rowIndex].flatMap {
                    match.alternatives.contains($0) ? $0 : nil
                }
                let current = picked
                    ?? (match.usedMainAlg ? match.userAlgsInKey.first : nil)
                    ?? match.alternatives.first ?? ""
                // Capture target = the case the EXECUTED moves produce. On a rotation-orbit
                // hit `caseKey` belongs to the db entry's case in the rotated frame — a
                // different state — so a custom alg executed without the regrip would never
                // auto-complete against it. Replaying the row's moves (synthetic seam moves
                // included, the trainer's expectedState convention) is correct in every orbit.
                picker = AmbiguousAlgPickerInfo(rowIndex: rowIndex,
                                                caseKey: caseKey,
                                                alternatives: match.alternatives,
                                                current: current,
                                                needsChoice: picked == nil
                                                    && (!match.usedMainAlg
                                                        || match.userAlgsInKey.count > 1),
                                                target: replayState(alg.moves),
                                                table: match.table)
            }
        } else if let match = row.match, highlightOffsets.isEmpty,
                  let pieces = (resolved?.corrected == true ? resolved?.pieces : nil)
                      ?? correctedPieces(match: match, alg: alg,
                                         leadingCancel: leadingCancel,
                                         trailingCancel: trailingCancel,
                                         leadK: leadK, trailK: trailK) {
            // Row matched a blddb alg after a corrected mistake (e.g. `R R'`) reduced away.
            // Show the recognized alg with those cancelled moves put back at the point they
            // were executed, relabeled through the alg's slice drift (an `F` after an `E`
            // reads as `R`) — red so the taken-back moves still stand out.
            movesText = coloredPieces(pieces)
            plainMoves = pieces.map(\.token).joined(separator: " ")
        } else {
            let corrections = row.match?.correctionIndices ?? row.corrections
            let range = leadK ..< max(leadK, alg.moves.count - trailK)
            let moves = Array(alg.moves[range])
            let corr = Set(corrections.compactMap { range.contains($0) ? $0 - leadK : nil })
            let high = Set(highlightOffsets.compactMap { range.contains($0) ? $0 - leadK : nil })
            movesText = coloredMoves(moves, corrections: corr, highlights: high)
            plainMoves = moves.joined(separator: " ")
        }

        var commentText = Text(" //").foregroundColor(.secondary)
        var plain = plainMoves + " //"
        func comment(_ s: String, _ color: Color) {
            commentText = commentText + Text(" " + s).foregroundColor(color)
            plain += " " + s
        }

        let (label, color) = caseLabel(alg.type)
        comment(label, color)
        if row.match == nil && !isMistake { comment("not recognized", .red) }
        // The alg isn't published for this case: let the user say how they turned it, seeded
        // with the moves of this very row. A clean solve has already recorded it as theirs
        // (`AlgDatabase.registerAlgUsage`), in which case the row asks; on any other solve the
        // button is the way to record it. Rows carrying blamed DNF moves aren't their alg.
        var addContext: AddAlgContext?
        if !isMistake, highlightOffsets.isEmpty {
            let target = replayState(alg.moves)
            let key = RawMoveKey.canonical(alg.moves).key
            let unspelled = customAlgs.unspelled(forState: AlgDatabase.stateKey(target))
                .contains { $0.rawKey == key }
            if unspelled || row.match?.rawKey != key {
                addContext = AddAlgContext(target: target,
                                           preferred: AlgDatabase.preferredTable(for: alg.type) ?? .corner,
                                           capturedMoves: alg.moves)
            }
            if unspelled {
                // A prompt, not part of the reconstruction — kept out of the copied text.
                commentText = commentText
                    + Text(" new alg, tap to say how you turned it").foregroundColor(.orange)
            }
        }
        if let canceled = alg.canceledMoves { comment("\(canceled) cancels into", .orange) }
        if let match = row.match, match.hadCorrections, match.correctionIndices.isEmpty {
            // Three identical turns in a row — can't localize which move cancelled.
            comment("corrected mistake?", .orange)
        }
        if !highlightOffsets.isEmpty { comment("suspected mistake", .orange) }
        if alg.endTime > 0 {
            comment(String(format: "%.2f/%.2f", alg.endTime, max(0, alg.endTime - prevEndTime)),
                    .secondary)
        }

        let font = Font.system(size: 13, weight: .medium, design: .monospaced)
        return SolutionLine(movesText: movesText.font(font),
                            commentText: commentText.font(font),
                            plain: plain, picker: picker, addContext: addContext,
                            algStart: alg.startTime, algEnd: alg.endTime)
    }

    /// A CubeState parsed back from an `AlgDatabase.stateKey` (40 comma-separated ints).
    private func stateFrom(stateKey: String) -> CubeState {
        let n = stateKey.split(separator: ",").compactMap { Int($0) }
        guard n.count == 40 else { return CubeState() }
        var s = CubeState()
        s.cp = Array(n[0..<8]); s.co = Array(n[8..<16])
        s.ep = Array(n[16..<28]); s.eo = Array(n[28..<40])
        return s
    }

    /// The case state produced by replaying a row's executed moves from solved.
    private func replayState(_ moves: [String]) -> CubeState {
        var s = CubeState()
        for m in moves { s.applyMoveString(m) }
        return s
    }

    /// Branch-2 display pieces: the recognized alg with its corrected-mistake moves
    /// re-inserted. Seam cancellations are merged into the db alg FIRST (the same
    /// `applySeams` algebra branch 1 uses), so a corrected row sitting at a cancelled
    /// seam still renders native notation — it used to fall back to the raw outer
    /// moves, where a slice showed as its components (`M` as `L' R`). The correction
    /// indices (into the full `alg.moves`, synthetic slots included) are remapped onto
    /// the executed mid-range; nil when one lands in a synthetic slot (the layout
    /// invariant broke) — the caller then falls back to raw, as before.
    private func correctedPieces(match: AlgDBMatch, alg: AnalyzedAlg,
                                 leadingCancel: [String], trailingCancel: [String],
                                 leadK: Int, trailK: Int) -> [AlgCorrectionInsert.Piece]? {
        let range = leadK ..< max(leadK, alg.moves.count - trailK)
        let corr = Set(match.correctionIndices.compactMap { range.contains($0) ? $0 - leadK : nil })
        guard corr.count == match.correctionIndices.count else { return nil }
        let tokens = MoveTokenAlgebra.applySeams(
            displayAlg: match.displayAlg,
            leadingCancel: leadingCancel, applyLeading: leadK > 0,
            trailingCancel: trailingCancel, applyTrailing: trailK > 0)
        return AlgCorrectionInsert.insert(displayTokens: tokens,
                                          rawMoves: Array(alg.moves[range]),
                                          correctionIndices: corr)
    }

    /// One resolved row per analyzed alg — the single source of the native tokens BOTH the
    /// solution card and the 3D player use, so they can never disagree. Covers both of
    /// `solutionLine`'s native branches: a clean match (branch 1, db alg with seam
    /// cancellations applied via `MoveTokenAlgebra.applySeams` — real layer algebra, so a
    /// cancel into a slice/wide edge token reads as what the hands turned: `M`+cancel `R` →
    /// `r'`, not `M R'`) and a match found after a corrected mistake with the cancelled moves
    /// re-inserted (branch 2, `correctionIndices` non-empty). `pieces` is nil for rows the
    /// card shows raw — a mistake block, a DNF-highlighted row, or an unrecognized alg — and
    /// `reason` records WHY, printed by the DEBUG stream dump, since a row silently falling
    /// back is exactly how a slice ends up replaying as its wire components.
    ///
    /// After the per-row pass, adjacent rows that shared a cancelled seam get their residues
    /// combined (`… r'` + `x …` → one `L'`; `… z'` + `z …` → gone), so the seam shows exactly
    /// as many physical moves as the hardware recorded. That combination moves a token ACROSS
    /// a row boundary, which is the one place the card and the player deliberately differ:
    /// see `playerTokens`.
    private struct ResolvedRow {
        /// The row's rendered tokens, each flagged as a re-inserted corrected-mistake move
        /// (red) or not — nil for a row the card shows raw. Branch-1 rows are all-plain;
        /// branch-2 rows carry `AlgCorrectionInsert`'s pieces verbatim.
        var pieces: [AlgCorrectionInsert.Piece]?
        var tokens: [String]? { pieces?.map(\.token) }
        /// What the PLAYER replays: the same tokens, except that the cross-seam residue
        /// combination is not applied. That combination moves a token from one row to its
        /// neighbour (`… r'` + `x …` → one `L'`), which is fine for a card that describes
        /// the seam as a whole but leaves BOTH rows no longer reproducing their own raw
        /// transition — and `buildNative` accepts a row's native tokens only when they do,
        /// so the combined form silently dropped both rows back to raw outer moves and
        /// their slices replayed as `L' R` / `F' B`. Split, each row reproduces exactly and
        /// the leftover rotation animates as the regrip keyframe it is.
        var playerTokens: [String]?
        var clean = false           // branch-1 match
        var corrected = false       // branch-2 match (alg + re-inserted corrected mistake)
        var leadApplied = false
        var trailApplied = false
        var reason = "native"
        /// Both branches show native tokens with the seam cancellations already merged, so
        /// both can carry a cross-seam residue.
        var seamEligible: Bool { clean || corrected }
    }

    private func resolvedRows() -> [ResolvedRow] {
        typealias Row = ResolvedRow
        var rows: [Row] = []
        var prevCancel: [String] = []
        for (rowIndex, alg) in analysis.enumerated() {
            let trailing = alg.canceledMoves.map { $0.split(separator: " ").map(String.init) } ?? []
            var row = Row()
            // The player gets whatever the card row resolved to, minus the cross-seam
            // combination applied below (see `playerTokens`).
            defer { row.playerTokens = row.tokens; rows.append(row); prevCancel = trailing }
            if case .mistake = alg.type { row.reason = "mistake block"; continue }
            let highlightOffsets: Set<Int> = extraMoveIndices.isEmpty ? [] :
                Set(alg.rawIndices.indices.filter { alg.rawIndices[$0].map(extraMoveIndices.contains) == true })
            let matched = rowMatch(for: alg, rowIndex: rowIndex, isMistake: false,
                                   highlights: highlightOffsets)
            guard let match = matched.match, highlightOffsets.isEmpty else {
                row.reason = matched.match == nil ? "no db match" : "DNF-blamed moves in row"
                continue
            }
            let leadK = seamCount(prevCancel, in: alg, leading: true)
            let trailK = seamCount(trailing, in: alg, leading: false)
            row.leadApplied = leadK > 0
            row.trailApplied = trailK > 0
            // Branch 1: clean match — the db alg with seam cancellations applied.
            if match.correctionIndices.isEmpty {
                row.pieces = MoveTokenAlgebra.applySeams(
                    displayAlg: match.displayAlg,
                    leadingCancel: prevCancel, applyLeading: leadK > 0,
                    trailingCancel: trailing, applyTrailing: trailK > 0)
                    .map { AlgCorrectionInsert.Piece(token: $0, isCorrection: false) }
                row.clean = true
                continue
            }
            // Branch 2: matched after a corrected mistake — the recognized alg (seam
            // cancellations applied) with the cancelled moves re-inserted at the point
            // they were executed (the solution's red inline moves), so the player replays
            // what the hands actually did.
            if let pieces = correctedPieces(match: match, alg: alg,
                                            leadingCancel: prevCancel,
                                            trailingCancel: trailing,
                                            leadK: leadK, trailK: trailK) {
                row.pieces = pieces
                row.corrected = true
            } else {
                row.reason = "corrected mistake couldn't be re-inserted"
            }
        }
        // Cross-seam pass: only across a seam both sides actually merged. A corrected row's
        // re-inserted moves at the boundary are looked past (`tailSkip`/`headSkip`) — a
        // taken-back mistake is a net-identity detour, so it can't stop the seam's
        // bookkeeping rotations from resolving.
        for i in rows.indices.dropLast() {
            guard rows[i].seamEligible, rows[i + 1].seamEligible,
                  rows[i].trailApplied, rows[i + 1].leadApplied,
                  let a = rows[i].pieces, let b = rows[i + 1].pieces
            else { continue }
            let tailSkip = a.reversed().prefix { $0.isCorrection }.count
            let headSkip = b.prefix { $0.isCorrection }.count
            guard let (na, nb) = MoveTokenAlgebra.combineSeamResidue(
                    tail: a.map(\.token), head: b.map(\.token),
                    tailSkip: tailSkip, headSkip: headSkip)
            else { continue }
            rows[i].pieces = Self.applyResidue(na, to: a, at: a.count - 1 - tailSkip)
            rows[i + 1].pieces = Self.applyResidue(nb, to: b, at: headSkip)
            // `playerTokens` deliberately keep the split form — see the property's doc.
            rows[i].reason = "native (cross-seam residue combined; player keeps the split form)"
            rows[i + 1].reason = rows[i].reason
        }
        return rows
    }

    /// Write `combineSeamResidue`'s token result back onto a row's pieces: the merge either
    /// dropped the boundary token at `index` or replaced it (its correction flag is
    /// preserved — the boundary token is an alg token, never a re-inserted move).
    private static func applyResidue(_ tokens: [String], to pieces: [AlgCorrectionInsert.Piece],
                                     at index: Int) -> [AlgCorrectionInsert.Piece] {
        var out = pieces
        if tokens.count == pieces.count {
            out[index] = AlgCorrectionInsert.Piece(token: tokens[index],
                                                  isCorrection: pieces[index].isCorrection)
        } else {
            out.remove(at: index)
        }
        return out
    }

    /// How many synthetic seam moves actually sit at the given edge of the row: the expected
    /// count when all those slots are synthetic (rawIndices nil), else 0 — the seam layout is
    /// an analyzer invariant, but if it ever doesn't hold (e.g. a DNF correction re-inserted
    /// an executed move past the seam), displaying the full alg beats merging wrong algebra.
    private func seamCount(_ cancel: [String], in alg: AnalyzedAlg, leading: Bool) -> Int {
        let k = cancel.count
        guard k > 0, alg.moves.count > k, alg.rawIndices.count == alg.moves.count else { return 0 }
        let slots = leading ? alg.rawIndices.prefix(k) : alg.rawIndices.suffix(k)
        return slots.allSatisfy { $0 == nil } ? k : 0
    }

    /// Comment label + color per alg type — colors match the execution graph's staircase.
    private func caseLabel(_ type: AlgType) -> (String, Color) {
        switch type {
        case .edgeCycle(let letters, let stickers, let buffer):
            let floating = BLDBuffers.isMainBuffer(buffer, type: .edge) ? "" : " floating"
            return ("\(buffer)-\(stickers) (\(letters))\(floating)", .blue)
        case .cornerCycle(let letters, let stickers, let buffer):
            let floating = BLDBuffers.isMainBuffer(buffer, type: .corner) ? "" : " floating"
            return ("\(buffer)-\(stickers) (\(letters))\(floating)", .green)
        case .edgeCycleNoBuffer(let letters, let stickers):
            return ("\(stickers) (\(letters)) no buffer", .blue)
        case .cornerCycleNoBuffer(let letters, let stickers):
            return ("\(stickers) (\(letters)) no buffer", .green)
        case .edgeTwist(let stickers):
            return ("twist \(stickers)", .blue)
        case .cornerTwist(let stickers):
            return ("twist \(stickers)", .green)
        case .parity(let edgeStickers, let cornerStickers):
            return ("parity \(edgeStickers), \(cornerStickers)", .purple)
        case .corner3Twist:
            return ("3-twist", .orange)
        case .ltct:
            return ("LTCT", .purple)
        case .t2c(let edgeStickers, let stickers, let letters):
            return ("T2C \(edgeStickers), \(stickers) (\(letters))", .purple)
        case .edge2e2e(let stickers):
            return ("2e2e \(stickers)", .blue)
        case .corner2c2c(let stickers):
            return ("2c2c \(stickers)", .green)
        case .mistake:
            return ("mistake somewhere here", .red)
        }
    }

    /// Db match + fallback correction offsets for one row. The DNF localizer's blamed extra
    /// moves are re-inserted into the row for display only — they were never part of the
    /// executed alg — so the lookup key and the correction scan both run on the row's moves
    /// WITHOUT them (an extra move would otherwise break the blddb key, or read as a phantom
    /// red cancellation against a neighbor it happens to invert), and the resulting offsets
    /// are mapped back onto the full row.
    private func rowMatch(for alg: AnalyzedAlg, rowIndex: Int, isMistake: Bool,
                          highlights: Set<Int>) -> (match: AlgDBMatch?, corrections: Set<Int>) {
        if isMistake { return (nil, []) }
        let kept = alg.moves.indices.filter { !highlights.contains($0) }
        func remap(_ offsets: Set<Int>) -> Set<Int> {
            highlights.isEmpty ? offsets : Set(offsets.map { kept[$0] })
        }
        let matchMoves = highlights.isEmpty ? alg.moves : kept.map { alg.moves[$0] }
        let probe = AnalyzedAlg(type: alg.type, moves: matchMoves,
                                startTime: alg.startTime, endTime: alg.endTime,
                                canceledMoves: alg.canceledMoves, rawIndices: [])
        if let m = AlgDatabase.shared.match(for: probe, preferring: algPicks[rowIndex]) {
            return (AlgDBMatch(displayAlg: m.displayAlg, table: m.table, rawKey: m.rawKey,
                               hadCorrections: m.hadCorrections,
                               correctionIndices: remap(m.correctionIndices),
                               alternatives: m.alternatives, caseKey: m.caseKey,
                               usedMainAlg: m.usedMainAlg, userAlgsInKey: m.userAlgsInKey,
                               isConjugate: m.isConjugate), [])
        }
        return (nil, remap(RawMoveKey.canonical(matchMoves).correctionIndices))
    }

    /// The executed move sequence, with the cancelled mistake+undo moves (e.g. the `R R'` the
    /// user took back mid-alg) in red, and the moves the DNF mistake localizer blames (the
    /// suspected extra/wrong move of an unsolved finish) in yellow.
    private func coloredMoves(_ moves: [String], corrections: Set<Int>,
                              highlights: Set<Int>) -> Text {
        var text = Text("")
        for (i, move) in moves.enumerated() {
            if i > 0 { text = text + Text(" ") }
            if highlights.contains(i) {
                text = text + Text(move).foregroundColor(.yellow).bold()
            } else if corrections.contains(i) {
                text = text + Text(move).foregroundColor(.red).bold()
            } else {
                text = text + Text(move)
            }
        }
        return text
    }

    /// A recognized alg with its re-inserted corrected-mistake moves (see
    /// `AlgCorrectionInsert`) drawn red/bold, the rest plain.
    private func coloredPieces(_ pieces: [AlgCorrectionInsert.Piece]) -> Text {
        var text = Text("")
        for (i, piece) in pieces.enumerated() {
            if i > 0 { text = text + Text(" ") }
            if piece.isCorrection {
                text = text + Text(piece.token).foregroundColor(.red).bold()
            } else {
                text = text + Text(piece.token)
            }
        }
        return text
    }
}

// MARK: - Ambiguous-alg picker

/// An ambiguous solution row: the executed moves match several published algs (identical
/// outer-layer key) and no main alg is set for the case.
struct AmbiguousAlgPickerInfo: Identifiable {
    /// Which reconstruction row this is — the key the choice is stored under on the solve.
    let rowIndex: Int
    let caseKey: String
    /// Full published algs sharing the key, db order (no seam merging — the user compares
    /// complete algs here, unlike the solution line's hands-only rendering).
    let alternatives: [String]
    /// The alg currently shown on the row.
    let current: String
    /// Nothing settles this row yet (no pick, and the user's own algs don't single one out) —
    /// the row draws its button border at full strength to invite the choice. False when the
    /// row is already resolved but still re-pickable.
    let needsChoice: Bool
    /// The case state (for defining a custom alg) and its lookup table.
    let target: CubeState
    let table: AlgDBTable
    var id: String { "\(rowIndex)|" + caseKey }
}

/// The case the user is defining a custom alg for (drives `AddCustomAlgView`).
struct AddAlgContext: Identifiable {
    let target: CubeState
    let preferred: AlgDBTable
    /// The execution to spell out; nil = capture one on the cube.
    var capturedMoves: [String]? = nil
    var id: String { AlgDatabase.stateKey(target) + "|" + preferred.rawValue }
}

/// List of the algs an ambiguous row could mean. Picking one records it for this row of this
/// solve and adds it to the user's algs for the case (`UserAlgStore`) — as the main alg when
/// the case has none, otherwise as an alternative next to the existing main.
private struct AmbiguousAlgPickerSheet: View {
    let info: AmbiguousAlgPickerInfo
    /// Whether the "Add your own alg" row is offered (a cube is available to capture on).
    var canAddCustom = false
    /// Called with the picked alg (the caller persists the row choice + the alg set).
    var onPick: ((String) -> Void)? = nil
    /// Invoked after dismissing when the user chooses to define a new alg for this case.
    var onAddCustom: (() -> Void)? = nil
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var userAlgs = UserAlgStore.shared

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(info.alternatives, id: \.self) { alg in
                        Button {
                            onPick?(alg)
                            dismiss()
                        } label: {
                            HStack {
                                Text(alg)
                                    .font(.subheadline.monospaced())
                                    .foregroundColor(.primary)
                                    .fixedSize(horizontal: false, vertical: true)
                                Spacer()
                                if userAlgs.mainAlg(forCase: info.caseKey) == alg {
                                    Text("Main")
                                        .font(.caption2.bold())
                                        .foregroundColor(.orange)
                                } else if userAlgs.isAlternative(alg, forCase: info.caseKey) {
                                    Text("Alt")
                                        .font(.caption2.bold())
                                        .foregroundColor(.blue)
                                }
                                if alg == info.current {
                                    Image(systemName: "checkmark")
                                        .font(.caption.bold())
                                        .foregroundColor(.secondary)
                                }
                            }
                        }
                    }
                } footer: {
                    Text("These algs produce the exact same outer-layer moves, so the cube "
                         + "can't tell them apart. Pick the one you executed — it is kept for "
                         + "this solve, and added to your algs for the case (main if you have "
                         + "none yet, otherwise an alternative).")
                }
                if canAddCustom {
                    Section {
                        Button {
                            dismiss()
                            onAddCustom?()
                        } label: {
                            Label("Add your own alg", systemImage: "plus.circle")
                        }
                    } footer: {
                        Text("None of these? Define your own by executing it on the cube.")
                    }
                }
            }
            .navigationTitle("Which alg did you do?")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }
}

/// Highlights the reconstruction row the playback cursor is currently on: a rounded
/// accent-tinted background spanning the row, animated in and out.
private struct ActiveRowHighlight: ViewModifier {
    let active: Bool
    func body(content: Content) -> some View {
        content
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 6)
                .fill(Color.accentColor.opacity(active ? 0.18 : 0)))
            .animation(.easeInOut(duration: 0.12), value: active)
    }
}

// MARK: - Execution staircase graph

/// Cumulative move count over time for one solve: a staircase colored per alg (same color
/// scheme as the reconstruction rows below it — mistakes red, so a DNF's bad stretch stands
/// out), plus a dotted constant-TPS reference line from (memo, 0) to (finish, total moves).
/// The plot background is banded per stage (`stageBands`): each alg's span in its line color
/// at low alpha — algs alternate globally by index (odd = plain color, even = brightened
/// variant) so adjacent same-type algs stay distinguishable even with no pause between
/// them — and inter-alg pauses in pink.
/// Dragging horizontally scrubs a cursor that reports which stage of the solve that moment was.
private struct SolveExecutionGraphView: View {
    let analysis: [AnalyzedAlg]
    let moveTimes: [Double]
    let memoTime: Double
    let finishTime: Double
    let isScrubbing: Binding<Bool>
    /// Mirror of the scrub position out to the analysis view, so the 3D player
    /// can follow the finger dragging over the staircase.
    var scrubTimeOut: Binding<Double?> = .constant(nil)
    /// The 3D player's current playback instant — drawn as an accent cursor so the
    /// staircase, the cube, and the reconstruction rows all track together.
    var playhead: Double? = nil

    @State private var scrubTime: Double?

    private struct Segment: Identifiable {
        let id: Int
        let color: Color
        let points: [(t: Double, count: Int)]
    }

    /// One background rectangle of the stage highlighting: an alg's time span in its line
    /// color at low alpha, or a pause between algs in pink.
    private struct StageBand: Identifiable {
        let id: Int
        let start: Double
        let end: Double
        let color: Color
    }

    private static let pauseBandColor = Color.pink.opacity(0.22)

    /// Background bands, one per stage of the solve: each alg's span filled with the same color
    /// as its staircase line (at low alpha). Algs alternate globally by their index in the
    /// reconstruction — odd algs (1st, 3rd, …) keep the plain type color, even algs get a
    /// brightened/desaturated variant at higher alpha — so any two adjacent algs always render
    /// visibly different, even same-type ones executed back-to-back with no pause between them.
    /// Gaps between algs (> 20 ms) get their own pink pause band.
    private var stageBands: [StageBand] {
        var bands: [StageBand] = []
        var cursor = memoTime
        for (i, alg) in analysis.enumerated() {
            let start = max(alg.startTime, cursor)
            if start - cursor > 0.02 {
                bands.append(StageBand(id: bands.count, start: cursor, end: start,
                                       color: Self.pauseBandColor))
            }
            let base = Self.color(alg.type)
            let color = i % 2 == 0 ? base.opacity(0.15)
                                   : Self.brightened(base).opacity(0.34)
            let end = max(alg.endTime, start)
            bands.append(StageBand(id: bands.count, start: start, end: end, color: color))
            cursor = end
        }
        return bands
    }

    /// A washed-out (lighter, less saturated) variant of a band color — the "even alg" tint.
    /// Changes hue-independent brightness/saturation rather than just alpha, so the alternation
    /// stays visible on both light and dark backgrounds.
    private static func brightened(_ color: Color) -> Color {
        let ui = UIColor(color)
        var h: CGFloat = 0, s: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        guard ui.getHue(&h, saturation: &s, brightness: &b, alpha: &a) else { return color }
        return Color(hue: Double(h), saturation: Double(s * 0.5),
                     brightness: Double(min(b * 1.3, 1)), opacity: Double(a))
    }

    /// Assigns each executed move (with its cumulative count) to the alg whose time span
    /// contains it. Each segment starts from the previous segment's last point so the
    /// staircase is continuous — the flat "pause" run before an alg's first move carries the
    /// upcoming alg's color.
    private var segments: [Segment] {
        var result: [Segment] = []
        var moveIdx = 0
        var lastPoint = (t: memoTime, count: 0)
        let eps = 1e-6
        for (i, alg) in analysis.enumerated() {
            var pts = [lastPoint]
            while moveIdx < moveTimes.count && moveTimes[moveIdx] <= alg.endTime + eps {
                moveIdx += 1
                pts.append((t: moveTimes[moveIdx - 1], count: moveIdx))
            }
            if pts.count > 1 { lastPoint = pts[pts.count - 1] }
            result.append(Segment(id: i, color: Self.color(alg.type), points: pts))
        }
        // Anything past the last alg's endTime (shouldn't happen — the analyzer partitions the
        // stream — but don't silently drop moves if it ever does) plus the final flat run out
        // to where the timer was stopped.
        var tail = [lastPoint]
        while moveIdx < moveTimes.count {
            moveIdx += 1
            tail.append((t: moveTimes[moveIdx - 1], count: moveIdx))
        }
        tail.append((t: finishTime, count: moveTimes.count))
        result.append(Segment(id: analysis.count, color: result.last?.color ?? .secondary, points: tail))
        return result
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            infoRow
            chart
                .frame(height: 190)
        }
        .padding(10)
        .background(Color(.secondarySystemBackground))
        .cornerRadius(8)
    }

    /// While scrubbing (or during playback): the stage under the cursor (colored like its
    /// reconstruction row), elapsed time and move count at that moment. Otherwise a static
    /// title/hint. Playback's `playhead` drives the same label the scrub finger does.
    @ViewBuilder
    private var infoRow: some View {
        HStack(spacing: 6) {
            if let t = scrubTime ?? playhead {
                let stage = stage(at: t)
                let count = moveCount(at: t)
                Circle().fill(stage.color).frame(width: 7, height: 7)
                Text(stage.label)
                    .font(.caption.bold())
                    .foregroundColor(stage.color)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Text(String(format: "%.2fs · %d moves", t, count))
                    .font(.caption.monospacedDigit())
                    .foregroundColor(.secondary)
            } else {
                Text("Execution")
                    .font(.caption.bold())
                Spacer(minLength: 4)
                Text("drag to inspect")
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }
        }
    }

    private var chart: some View {
        let segs = segments
        return Chart {
            // Stage background bands first, so every line mark draws on top of them.
            ForEach(stageBands) { band in
                RectangleMark(xStart: .value("Time", band.start),
                              xEnd: .value("Time", band.end))
                    .foregroundStyle(band.color)
            }

            // Constant-TPS reference: dotted line from (memo, 0) to (finish, total moves).
            LineMark(x: .value("Time", memoTime), y: .value("Moves", 0),
                     series: .value("Segment", -1))
                .foregroundStyle(Color.secondary.opacity(0.7))
                .lineStyle(StrokeStyle(lineWidth: 1, dash: [4, 3]))
            LineMark(x: .value("Time", finishTime), y: .value("Moves", moveTimes.count),
                     series: .value("Segment", -1))
                .foregroundStyle(Color.secondary.opacity(0.7))
                .lineStyle(StrokeStyle(lineWidth: 1, dash: [4, 3]))

            ForEach(segs) { seg in
                ForEach(seg.points.indices, id: \.self) { i in
                    LineMark(x: .value("Time", seg.points[i].t),
                             y: .value("Moves", seg.points[i].count),
                             series: .value("Segment", seg.id))
                        .interpolationMethod(.stepEnd)
                        .foregroundStyle(seg.color)
                        .lineStyle(StrokeStyle(lineWidth: 2))
                }
            }

            // Playback cursor (accent) — hidden while actively scrubbing, since the
            // scrub line below already marks the finger.
            if scrubTime == nil, let p = playhead {
                RuleMark(x: .value("Time", min(max(p, memoTime), finishTime)))
                    .foregroundStyle(Color.accentColor.opacity(0.9))
                    .lineStyle(StrokeStyle(lineWidth: 1.5))
            }

            if let t = scrubTime {
                RuleMark(x: .value("Time", t))
                    .foregroundStyle(Color.primary.opacity(0.35))
                    .lineStyle(StrokeStyle(lineWidth: 1))
            }
        }
        .chartXScale(domain: memoTime...finishTime)
        .chartYScale(domain: 0...max(1, moveTimes.count))
        .chartXAxis {
            AxisMarks(values: .automatic(desiredCount: 5)) {
                AxisGridLine()
                AxisValueLabel().font(.system(size: 8))
            }
        }
        .chartYAxis {
            AxisMarks(position: .leading, values: .automatic(desiredCount: 4)) {
                AxisGridLine()
                AxisValueLabel().font(.system(size: 8))
            }
        }
        .chartOverlay { proxy in
            GeometryReader { geo in
                Rectangle()
                    .fill(Color.clear)
                    .contentShape(Rectangle())
                    .gesture(scrubGesture(proxy: proxy, geo: geo))
            }
        }
    }

    private func scrubGesture(proxy: ChartProxy, geo: GeometryProxy) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { value in
                isScrubbing.wrappedValue = true
                let plotX = value.location.x - geo[proxy.plotAreaFrame].origin.x
                if let t: Double = proxy.value(atX: plotX) {
                    let clamped = min(max(t, memoTime), finishTime)
                    scrubTime = clamped
                    scrubTimeOut.wrappedValue = clamped
                }
            }
            .onEnded { _ in
                isScrubbing.wrappedValue = false
                scrubTime = nil
                scrubTimeOut.wrappedValue = nil
            }
    }

    private func moveCount(at t: Double) -> Int {
        moveTimes.filter { $0 <= t }.count
    }

    private func stage(at t: Double) -> (label: String, color: Color) {
        for alg in analysis {
            if t < alg.startTime { return ("pause", .secondary) }
            if t <= alg.endTime { return (Self.shortLabel(alg.type), Self.color(alg.type)) }
        }
        return ("done", .secondary)
    }

    /// Same color per alg type as the reconstruction rows' icons/labels.
    private static func color(_ type: AlgType) -> Color {
        switch type {
        case .edgeCycle, .edgeCycleNoBuffer, .edgeTwist, .edge2e2e: return .blue
        case .cornerCycle, .cornerCycleNoBuffer, .cornerTwist, .corner2c2c: return .green
        case .parity, .ltct, .t2c: return .purple
        case .corner3Twist: return .orange
        case .mistake: return .red
        }
    }

    private static func shortLabel(_ type: AlgType) -> String {
        switch type {
        case .edgeCycle(let letters, _, _): return "Edge comm (\(letters))"
        case .cornerCycle(let letters, _, _): return "Corner comm (\(letters))"
        case .edgeCycleNoBuffer(let letters, _): return "Edge comm (\(letters))"
        case .cornerCycleNoBuffer(let letters, _): return "Corner comm (\(letters))"
        case .edgeTwist: return "Edge flip"
        case .cornerTwist: return "Corner twist"
        case .parity: return "Parity"
        case .corner3Twist: return "3-Twist"
        case .ltct: return "LTCT"
        case .t2c(_, _, let letters): return "T2C (\(letters))"
        case .edge2e2e: return "2e2e"
        case .corner2c2c: return "2c2c"
        case .mistake: return "mistake somewhere here"
        }
    }
}
