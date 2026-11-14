import SwiftUI

struct SettingsView: View {
    @ObservedObject private var settings = AppSettings.shared

    /// Non-nil = the (?) help alert is showing. Section descriptions live behind the help
    /// icons instead of always-on footers, so the form stays compact.
    @State private var helpInfo: HelpInfo?
    @State private var showOnboarding = false

    private struct HelpInfo: Identifiable {
        let title: String
        let text: String
        var id: String { title }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("Solving order", selection: $settings.solveOrder) {
                        ForEach(SolveOrder.allCases) { order in
                            Text(order.label).tag(order)
                        }
                    }
                } header: {
                    helpHeader("Method",
                               "Where parity is handled: CEEC ends corners on a last target plus an edge swap; ECCE ends edges on a last target plus a corner swap. Drives the Solve tab's parity label and the parity training cases.")
                }

                Section {
                    BufferListEditor(title: "Edges", type: .edge)
                    BufferListEditor(title: "Corners", type: .corner)
                } header: {
                    helpHeader("Buffers",
                               "Your buffers in preferred execution order — the first is the main buffer, the rest are floats. A buffer's training cases exclude the pieces of every earlier buffer in the list. Tap the arrows to rotate a buffer's orientation (UF → FU, UFR → RFU → FRU), drag a buffer to reorder, tap its name to remove it, and use + to add one. Recorded times are never deleted by buffer edits.")
                }

                Section {
                    OrientationColorRows()
                } header: {
                    helpHeader("Solving Orientation",
                               "How you hold the cube while solving. Front can't be the top color or its opposite — changing the top color auto-adjusts a conflicting front color. Move tracking follows this mapping, so change it only while the cube is solved.")
                }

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
                    NavigationLink("Modify letter pairs dictionary") {
                        MemoDictionaryEditorView()
                    }
                } header: {
                    helpHeader("Memo",
                               "The lettering scheme labels every sticker; the dictionary maps letter pairs to memo words shown in training and stats.")
                }

                Section {
                    Button("Run setup guide") { showOnboarding = true }
                } header: {
                    helpHeader("Setup",
                               "Walks through the solving order, buffers, orientation and lettering again — the same settings as above, in the order a new user needs them. Nothing is reset: each screen starts from what you have now.")
                }

                Section {
                    NavigationLink("Export & import data") {
                        DataTransferView()
                    }
                    NavigationLink("Diagnostics log") {
                        DiagnosticsLogView()
                    }
                } header: {
                    helpHeader("Data",
                               "Save your solves, training times and algs to a file — as a backup, or to move them to another device (AirDrop the file, then import it there). Importing can merge into what's already here or replace it.\n\nThe diagnostics log records how your cube connects and can be exported as a text file — send it along if you report a problem with a cube.")
                }

                Section("About") {
                    LabeledContent("Version", value: Self.versionString)
                    // GPL-3.0 §6: every copy must come with a way to get the source.
                    Link(destination: URL(string: "https://github.com/gpjalocha/BLDTrainer")!) {
                        LabeledContent("Source code") {
                            Label("GitHub", systemImage: "arrow.up.right.square")
                        }
                    }
                    NavigationLink("Acknowledgements") {
                        AcknowledgementsView()
                    }
                }
            }
            .navigationTitle("Settings")
            .fullScreenCover(isPresented: $showOnboarding) {
                OnboardingView()
            }
            .alert(helpInfo?.title ?? "",
                   isPresented: Binding(get: { helpInfo != nil },
                                        set: { if !$0 { helpInfo = nil } }),
                   presenting: helpInfo) { _ in
                Button("OK", role: .cancel) {}
            } message: { info in
                Text(info.text)
            }
        }
    }

    /// "1.3 (10)" — the marketing version and build, so a bug report can say which build it is.
    private static let versionString: String = {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        return "\(version) (\(build))"
    }()

    /// Section header with a (?) icon that shows the section's description in an alert.
    private func helpHeader(_ title: String, _ text: String) -> some View {
        HStack(spacing: 5) {
            Text(title)
            Button {
                helpInfo = HelpInfo(title: title, text: text)
            } label: {
                Image(systemName: "questionmark.circle")
                    .font(.footnote)
            }
            .buttonStyle(.plain)
            .foregroundColor(.secondary)
        }
    }

}

// MARK: - Inline help icon

/// A (?) icon that explains one control, shown as an alert on tap.
///
/// Owns its own presentation state deliberately: the Settings tab threads a single `helpInfo`
/// through its section headers, but the training menu needs the icon *inside* form rows next
/// to individual pickers, where hoisting one alert per row would be pure ceremony.
struct HelpIcon: View {
    let title: String
    let text: String
    @State private var showing = false

    var body: some View {
        Button { showing = true } label: {
            Image(systemName: "questionmark.circle")
                .font(.footnote)
        }
        .buttonStyle(.plain)
        .foregroundColor(.secondary)
        .alert(title, isPresented: $showing) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(text)
        }
    }
}

// MARK: - Solving orientation picker

/// The Top/Front color rows of the Settings "Solving Orientation" section. Shared with the
/// first-run setup guide, which asks the same question with the same controls.
struct OrientationColorRows: View {
    @ObservedObject private var settings = AppSettings.shared

    var body: some View {
        colorRow(title: "Top color",
                 order: AppSettings.topColorOrder,
                 selection: settings.topColor,
                 isDisabled: { _ in false },
                 select: { settings.topColor = $0 })
        colorRow(title: "Front color",
                 order: AppSettings.frontColorOrder,
                 selection: settings.frontColor,
                 isDisabled: { !CubeOrientation.isValidPair(top: settings.topColor, front: $0) },
                 select: { settings.frontColor = $0 })
    }

    private func colorRow(title: String,
                          order: [CubeColor],
                          selection: CubeColor,
                          isDisabled: @escaping (CubeColor) -> Bool,
                          select: @escaping (CubeColor) -> Void) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
            HStack(spacing: 10) {
                ForEach(order, id: \.self) { color in
                    colorButton(color,
                                selected: color == selection,
                                disabled: isDisabled(color),
                                action: { select(color) })
                }
            }
        }
        .padding(.vertical, 2)
    }

    private func colorButton(_ color: CubeColor,
                             selected: Bool,
                             disabled: Bool,
                             action: @escaping () -> Void) -> some View {
        Button(action: action) {
            RoundedRectangle(cornerRadius: 7)
                .fill(color.swiftUIColor)
                .frame(width: 36, height: 36)
                .overlay(
                    RoundedRectangle(cornerRadius: 7)
                        .stroke(selected ? Color.accentColor : Color.primary.opacity(0.25),
                                lineWidth: selected ? 3 : 1)
                )
                .overlay {
                    if selected {
                        Image(systemName: "checkmark")
                            .font(.system(size: 15, weight: .bold))
                            .foregroundColor(color.contrastingTextColor)
                    }
                }
                .opacity(disabled ? 0.25 : 1)
                .accessibilityLabel(color.label)
        }
        .buttonStyle(.plain)   // required in a Form: default style makes the whole row one tap target
        .disabled(disabled)
    }
}

// MARK: - Buffer list editor

/// One row of the Settings "Buffers" section: the user's buffers for a piece type as a
/// wrapping row of chips in execution order. Each chip shows the ORIENTED sticker name with
/// a rotate button (cycles the sticker through the piece's orientations); tap the name to
/// remove the buffer (confirmation; the last buffer can't be removed), long-press-drag to
/// reorder, and the trailing + menu adds any remaining piece (oriented-side sticker name —
/// rotate after adding if needed). Writes straight to AppSettings.edgeBuffers/cornerBuffers;
/// recorded times are keyed by whatever buffer string was active when trained, so edits here
/// never destroy data (the Stats tab lists user buffers ∪ stored keys). Also used by the
/// first-run setup guide, which asks for the buffer lists with these same chips.
struct BufferListEditor: View {
    let title: String
    let type: PieceType   // .edge or .corner

    @ObservedObject private var settings = AppSettings.shared
    @State private var removalCandidate: String?

    // Hand-rolled reorder (long-press ~0.25 s lifts a chip, drag over another chip swaps
    // into its slot, live). NOT onDrag/onDrop: inside a Form (a List) the system drag
    // lifts the entire row — the whole "Edges" cell dragged as one block.
    /// Chip frames in the flow layout's coordinate space, for hit-testing the drag location.
    @State private var chipFrames: [String: CGRect] = [:]
    /// The lifted chip. @GestureState so it auto-clears even when the sequenced gesture is
    /// cancelled mid-flight (e.g. the Form scrolls) — onEnded isn't called then.
    @GestureState private var liftedBuffer: String?

    private static let flowSpaceName = "bufferFlow"

    private var buffers: [String] {
        type == .edge ? settings.edgeBuffers : settings.cornerBuffers
    }

    private func setBuffers(_ new: [String]) {
        if type == .edge { settings.edgeBuffers = new } else { settings.cornerBuffers = new }
    }

    /// Pieces not yet in the list, as their oriented-side (orientation-0) sticker names,
    /// in piece-index order.
    private var remainingStickers: [String] {
        let sm  = type == .edge ? StickerMap.edges : StickerMap.corners
        let rev = type == .edge ? StickerMap.edgesRev : StickerMap.cornersRev
        let used = Set(buffers.compactMap { sm[$0]?.0 })
        let pieceCount = type == .edge ? 12 : 8
        return (0..<pieceCount).compactMap { used.contains($0) ? nil : rev[0]?[$0] }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(title)
                .font(.subheadline)
                .foregroundColor(.secondary)
            BufferFlowLayout(spacing: 6) {
                ForEach(buffers, id: \.self) { buffer in
                    chip(buffer)
                        .scaleEffect(liftedBuffer == buffer ? 1.12 : 1)
                        .shadow(color: .black.opacity(liftedBuffer == buffer ? 0.25 : 0),
                                radius: 4, y: 2)
                        .zIndex(liftedBuffer == buffer ? 1 : 0)
                        .onGeometryChange(for: CGRect.self) { proxy in
                            proxy.frame(in: .named(Self.flowSpaceName))
                        } action: { chipFrames[buffer] = $0 }
                        .gesture(reorderGesture(for: buffer))
                }
                if !remainingStickers.isEmpty {
                    addMenu
                }
            }
            .coordinateSpace(name: Self.flowSpaceName)
            .animation(.spring(duration: 0.25), value: buffers)
            .animation(.spring(duration: 0.2), value: liftedBuffer)
        }
        .padding(.vertical, 2)
        .confirmationDialog("Remove buffer \(removalCandidate ?? "")?",
                            isPresented: Binding(get: { removalCandidate != nil },
                                                 set: { if !$0 { removalCandidate = nil } }),
                            titleVisibility: .visible) {
            Button("Remove", role: .destructive) {
                if let candidate = removalCandidate {
                    setBuffers(buffers.filter { $0 != candidate })
                }
                removalCandidate = nil
            }
            Button("Cancel", role: .cancel) { removalCandidate = nil }
        } message: {
            Text("Its recorded times are kept and stay visible in Stats.")
        }
    }

    private func chip(_ buffer: String) -> some View {
        HStack(spacing: 5) {
            Text(buffer)
                .font(.system(.subheadline, design: .monospaced).weight(.semibold))
                .foregroundColor(.primary)
                .contentShape(Rectangle())
                .onTapGesture {
                    guard buffers.count > 1 else { return }   // at least one buffer must remain
                    removalCandidate = buffer
                }
            Button {
                rotate(buffer)
            } label: {
                Image(systemName: "arrow.triangle.2.circlepath")
                    .font(.caption2.weight(.semibold))
                    .foregroundColor(.accentColor)
            }
            .buttonStyle(.borderless)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 7))
    }

    private var addMenu: some View {
        Menu {
            ForEach(remainingStickers, id: \.self) { sticker in
                Button(sticker) { setBuffers(buffers + [sticker]) }
            }
        } label: {
            Image(systemName: "plus")
                .font(.subheadline.weight(.semibold))
                .foregroundColor(.accentColor)
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 7))
        }
    }

    /// Rotate a buffer chip one orientation step in place (UF → FU; UFR → RFU → FRU).
    /// Same piece, different sticker — uniqueness within the list is preserved by construction.
    private func rotate(_ buffer: String) {
        var list = buffers
        guard let i = list.firstIndex(of: buffer) else { return }
        list[i] = BLDBuffers.rotated(buffer, type: type)
        setBuffers(list)
    }

    /// Long-press lifts the chip, then dragging it over another chip moves it into that
    /// slot immediately (live reorder — the list under the finger is always the final
    /// order). The long-press prerequisite keeps Form scrolling working.
    private func reorderGesture(for buffer: String) -> some Gesture {
        LongPressGesture(minimumDuration: 0.25)
            .sequenced(before: DragGesture(minimumDistance: 0,
                                           coordinateSpace: .named(Self.flowSpaceName)))
            .updating($liftedBuffer) { value, state, _ in
                if case .first(false) = value { return }
                state = buffer
            }
            .onChanged { value in
                guard case .second(true, let drag?) = value else { return }
                // Stale frames for rotated/removed names can linger in chipFrames — only
                // chips currently in the list count as drop slots.
                guard let target = chipFrames.first(where: {
                          $0.value.contains(drag.location) && buffers.contains($0.key)
                      })?.key,
                      target != buffer else { return }
                var list = buffers
                guard let from = list.firstIndex(of: buffer),
                      let to = list.firstIndex(of: target) else { return }
                list.move(fromOffsets: IndexSet(integer: from), toOffset: to > from ? to + 1 : to)
                setBuffers(list)
            }
    }
}

/// Minimal left-aligned wrapping layout for the buffer chips ("next to each other, almost
/// no border" — wraps to new rows as the list grows).
private struct BufferFlowLayout: Layout {
    var spacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        var x: CGFloat = 0, y: CGFloat = 0, rowHeight: CGFloat = 0, widest: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > 0, x + size.width > maxWidth {
                x = 0
                y += rowHeight + spacing
                rowHeight = 0
            }
            x += size.width + spacing
            widest = max(widest, x - spacing)
            rowHeight = max(rowHeight, size.height)
        }
        return CGSize(width: maxWidth == .infinity ? widest : maxWidth, height: y + rowHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX, y = bounds.minY, rowHeight: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > bounds.minX, x + size.width > bounds.maxX {
                x = bounds.minX
                y += rowHeight + spacing
                rowHeight = 0
            }
            subview.place(at: CGPoint(x: x, y: y), proposal: .unspecified)
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
    }
}

#Preview {
    SettingsView()
}
