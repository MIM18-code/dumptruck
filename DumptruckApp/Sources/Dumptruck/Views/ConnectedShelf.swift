import AppKit
import SwiftUI

func shelfEjectVolume(for endpoint: Endpoint, in volumes: [Volume]) -> Volume? {
    guard endpoint.kind == .volume else { return nil }
    return volumes.first { $0.path == endpoint.path }
}

/// Connected endpoints stay here until staged in a rail or used by a transfer.
struct ConnectedShelf: View {
    @EnvironmentObject var model: AppModel
    @Binding var forceEjectTarget: Volume?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage("focusJobs") private var focusJobs = false
    @State private var selection = Set<String>()
    @State private var shelfWidth: CGFloat = 600
    @State private var selectionAnchor: String?
    @State private var tileFrames: [String: CGRect] = [:]
    @State private var sectionTileFrames: [String: CGRect] = [:]
    @State private var shelfViewport: CGRect = .zero
    @State private var dropTargeted = false
    /// The eject-all button, so each card it could not eject says why there.
    @State private var ejectAllControl = UUID()

    private struct ShelfEntry: Identifiable {
        let endpoint: Endpoint
        let canSource: Bool
        let canDestination: Bool
        var id: String { endpoint.path }
    }

    private var entries: [ShelfEntry] {
        // A path a running transfer reads or writes is offered in neither
        // role, the same overlap assignmentBlockedReason refuses, so the
        // shelf never shows a button that can only be refused.
        // Snapshots, not the computed lists: candidate computation resolves
        // symlinks and must stay off the render path (codex review F5). The
        // running-job filter below is pure string work.
        let runningJobs = model.jobs.filter { $0.isRunning }
        func usedByRunningJob(_ c: Endpoint) -> Bool {
            runningJobs.contains { job in
                // Lexical only: this runs from body (codex verify F2).
                ([job.sourcePath] + job.destinations).contains {
                    pathIsAtOrInsideLexically($0, root: c.path) || pathIsAtOrInsideLexically(c.path, root: $0)
                }
            }
        }
        let sourceEligible = model.sourceCandidatesSnapshot.filter { !usedByRunningJob($0) }
        let destEligible = model.destinationCandidatesSnapshot.filter { !usedByRunningJob($0) }
        let srcPaths = Set(sourceEligible.map(\.path))
        let dstPaths = Set(destEligible.map(\.path))
        var seen = Set<String>()
        var result: [ShelfEntry] = []
        for e in sourceEligible + destEligible {
            guard !seen.contains(e.path) else { continue }
            seen.insert(e.path)
            result.append(ShelfEntry(endpoint: e,
                                     canSource: srcPaths.contains(e.path),
                                     canDestination: dstPaths.contains(e.path)))
        }
        return result
    }

    /// Something is on a rail, so the shelf must exist as the place to
    /// drag it back to.
    private var somethingStaged: Bool {
        model.sourcePath != nil || !model.destinationPaths.isEmpty
            || !model.batchStagingModel.candidates.isEmpty
    }

    /// Focus on Jobs collapses chrome — but at a cold open there is nothing
    /// to focus ON, and the welcome copy points at this shelf; hiding it
    /// then would make step 1 a lie (facelift review).
    private var coldOpen: Bool {
        model.sourcePath == nil && model.destinationPaths.isEmpty
            && !model.jobs.contains { !$0.restoredFromJournal }
    }

    /// Arrival is an event, not a role: dual-eligible hardware pulses brand
    /// amber (chrome — the Brand contract only bars amber from verdict
    /// vocabulary); single-role tiles pulse their one eligible role color.
    private func pulseColor(_ entry: ShelfEntry) -> Color {
        if entry.canSource && entry.canDestination { return Brand.amber }
        return entry.canSource ? Semantics.source : Semantics.destination
    }

    var body: some View {
        let entries = entries
        Group {
            // The shelf stays on screen while anything is staged, even with
            // nothing left on it: it is the only place a card can be dragged
            // back to, and with every connected card on a rail it vanished
            // and "doesnt drag back" (Joshua, 2026-10-05).
            if !entries.isEmpty || somethingStaged, !focusJobs || coldOpen {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        RailSectionHeader(title: "Connected")
                        let dumped = model.dumpedCardVolumes
                        if !dumped.isEmpty {
                            // The pile at wrap: every card a settled job
                            // read and one-click eject already allows.
                            Button {
                                model.ejectDumpedCards(from: ejectAllControl)
                                Haptics.alignment()
                            } label: {
                                Label(dumped.count == 1
                                      ? "Eject Verified Card"
                                      : "Eject \(dumped.count) Verified Cards",
                                      systemImage: "eject")
                                    .font(.caption)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .help("Eject every card whose offload is verified: "
                                  + dumped.map(\.name).joined(separator: ", "))
                            .accessibilityLabel(dumped.count == 1 ? "Eject Verified Card"
                                                : "Eject \(dumped.count) Verified Cards")
                            // A card it could not eject says why on this
                            // button, not only in the window banner.
                            .popover(isPresented: Binding(
                                get: { !model.ejectRefusals(initiatedBy: ejectAllControl).isEmpty },
                                set: { if !$0 {
                                    for r in model.ejectRefusals(initiatedBy: ejectAllControl) {
                                        model.dismissEjectRefusal(r.volume)
                                    }
                                } }),
                                     arrowEdge: .bottom) {
                                VStack(alignment: .leading, spacing: 6) {
                                    ForEach(model.ejectRefusals(initiatedBy: ejectAllControl), id: \.volume.id) { r in
                                        Label("\(r.volume.name) was not ejected: \(r.reason)",
                                              systemImage: "eject.circle")
                                    }
                                }
                                .font(.callout)
                                .foregroundStyle(Semantics.dangerText)
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(maxWidth: 300, alignment: .leading)
                                .padding(12)
                            }
                        }
                        Spacer()
                        if !selection.isEmpty {
                            Text("\(selection.count) selected")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        if !entries.isEmpty {
                            Text("Drag to select · ⌘/⇧ click")
                                .font(.caption2).foregroundStyle(.tertiary)
                        }
                    }
                    if entries.isEmpty {
                        RailDropSlot(title: "Everything connected is staged",
                                     subtitle: "drop a card here to take it off a rail",
                                     tint: Brand.amber)
                            .frame(maxWidth: .infinity)
                    } else {
                    ScrollView {
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 240), spacing: 8)], spacing: 8) {
                            ForEach(entries) { entry in
                                ShelfTile(endpoint: entry.endpoint,
                                          canSource: entry.canSource,
                                          canDestination: entry.canDestination,
                                          isSelected: selection.contains(entry.id),
                                          forceEjectTarget: $forceEjectTarget,
                                          stage: { stage(entry.id, as: $0, entries: entries) },
                                          toggleSelection: { toggle(entry.id) })
                                    .contentShape(Rectangle())
                                    // Drag first, click second. An exclusive
                                    // tap gesture applied before .draggable
                                    // owned the mouse-down, so a press-and-
                                    // move on a tile never became a drag and
                                    // nothing could be dropped on either
                                    // rail (Joshua, 2026-10-05). A
                                    // simultaneous tap selects on click and
                                    // stays out of the drag's way.
                                    .draggable(ShelfDragPayload(paths: selection.contains(entry.id)
                                        ? entries.map(\.id).filter { selection.contains($0) } : [entry.id]))
                                    .simultaneousGesture(TapGesture().onEnded {
                                        // A click on a tile's Source or
                                        // Destination button ends this tap
                                        // too. Settle the selection one turn
                                        // later so the button stages the
                                        // group the operator had selected,
                                        // whichever handler the system runs
                                        // first.
                                        DispatchQueue.main.async {
                                            select(entry.id, paths: entries.map(\.id))
                                        }
                                    })
                                    .volumeArrivalPulse(trigger: entry.endpoint.id, color: pulseColor(entry))
                                    .background(GeometryReader { geometry in
                                        Color.clear
                                            .preference(key: ConnectedShelfFramesKey.self,
                                                value: [entry.id: geometry.frame(in: .named("ConnectedShelfGrid"))])
                                            .preference(key: ConnectedShelfSectionFramesKey.self,
                                                value: [entry.id: geometry.frame(in: .named("ConnectedShelfSection"))])
                                    })
                            }
                        }
                        .padding(8)
                        // Fill the visible shelf so the strip under the last
                        // row starts a marquee too.
                        .frame(maxWidth: .infinity, minHeight: shelfHeight(count: entries.count),
                               alignment: .top)
                        .coordinateSpace(name: "ConnectedShelfGrid")
                        .background {
                            ConnectedShelfInteraction(paths: entries.map(\.id), frames: tileFrames,
                                                      selection: $selection)
                        }
                        .onPreferenceChange(ConnectedShelfFramesKey.self) { tileFrames = $0 }
                    }
                    .frame(height: shelfHeight(count: entries.count))
                    .background(GeometryReader { geometry in
                        Color.clear.preference(key: ConnectedShelfWidthKey.self, value: geometry.size.width)
                            .preference(key: ConnectedShelfViewportKey.self,
                                        value: geometry.frame(in: .named("ConnectedShelfSection")))
                    })
                    .onPreferenceChange(ConnectedShelfWidthKey.self) { shelfWidth = $0 }
                    .onPreferenceChange(ConnectedShelfViewportKey.self) { shelfViewport = $0 }
                    }

                }
                .padding(.horizontal, 14).padding(.vertical, 10)
                .coordinateSpace(name: "ConnectedShelfSection")
                // The grid's own surface covers only the gaps between tiles.
                // A sweep started from the header or the margins around the
                // cards did nothing, so a group took Shift-clicks (Joshua,
                // 2026-10-12). This surface covers the rest of the shelf.
                .background {
                    if !entries.isEmpty {
                        ConnectedShelfInteraction(paths: entries.map(\.id),
                                                  frames: ConnectedShelfInteraction.visibleFrames(
                                                      sectionTileFrames, in: shelfViewport),
                                                  selection: $selection)
                    }
                }
                .onPreferenceChange(ConnectedShelfSectionFramesKey.self) { sectionTileFrames = $0 }
                .overlay(alignment: .top) { Divider() }
                // The shelf is the unassigned pool, so a card dragged back
                // here leaves whatever rail it was on (Joshua, 2026-10-05:
                // "doesnt let me drag it back").
                .overlay(
                    RoundedRectangle(cornerRadius: 6)
                        .strokeBorder(Brand.amber,
                                      style: StrokeStyle(lineWidth: 2, dash: [6, 4]))
                        .padding(3)
                        .opacity(dropTargeted ? 1 : 0)
                        .allowsHitTesting(false)
                )
                .contentShape(Rectangle())
                .dropDestination(for: ShelfDragPayload.self) { items, _ in
                    let paths = items.flatMap(\.paths)
                    guard !paths.isEmpty else { return false }
                    // A card in a running transfer stays on its rail; say
                    // why instead of letting the drag bounce silently.
                    let held = model.pathsHeldByRunningTransfer(paths)
                    let released = RailMotion.run(reduceMotion: reduceMotion) {
                        model.releaseStaged(paths)
                    }
                    if let first = held.first {
                        model.lastSetupError = "\(model.endpointDisplayName(first)) is in a running transfer. "
                            + "It stays on its rail until the copy ends."
                    }
                    if released && held.isEmpty { Haptics.alignment() } else { Haptics.level() }
                    return released
                } isTargeted: { targeted in
                    withAnimation(.easeOut(duration: 0.14)) { dropTargeted = targeted }
                }
            }
        }
        .onChange(of: entries.map(\.id)) { _, paths in
            selection.formIntersection(paths)
        }
    }

    private func select(_ path: String, paths: [String]) {
        let modifiers = NSEvent.modifierFlags
        if modifiers.contains(.shift), let selectionAnchor,
           let a = paths.firstIndex(of: selectionAnchor), let b = paths.firstIndex(of: path) {
            let range = Set(paths[min(a, b)...max(a, b)])
            selection = modifiers.contains(.command) ? selection.union(range) : range
        } else if modifiers.contains(.command) {
            toggle(path)
        } else {
            selection = [path]
            selectionAnchor = path
        }
    }

    /// Command-click, also offered to VoiceOver as a Select action so a
    /// group can be built without a mouse.
    private func toggle(_ path: String) {
        if !selection.insert(path).inserted { selection.remove(path) }
        selectionAnchor = path
    }

    private func shelfHeight(count: Int) -> CGFloat {
        let columns = max(1, Int((max(0, shelfWidth - 16) + 8) / 248))
        let rows = max(1, (count + columns - 1) / columns)
        return min(190, CGFloat(rows) * 84 + 24)
    }

    private func stage(_ path: String, as role: EndpointRole, entries: [ShelfEntry]) {
        let paths = selection.contains(path)
            ? entries.map(\.id).filter { selection.contains($0) } : [path]
        let landed = RailMotion.run(reduceMotion: reduceMotion) {
            switch role {
            case .source: return model.stageDroppedSources(paths) != nil
            case .destination:
                return paths.count == 1 ? model.assign(path, as: role)
                                        : model.assignDroppedDestinations(paths)
            }
        }
        if landed { Haptics.alignment() } else { Haptics.level(); model.setupRefusalPlace = .shelfTile(path) }
    }
}

private struct ConnectedShelfWidthKey: PreferenceKey {
    static let defaultValue: CGFloat = 600
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = nextValue() }
}

/// The visible shelf, in the section's space, so the header marquee only
/// reaches tiles on screen.
private struct ConnectedShelfViewportKey: PreferenceKey {
    static let defaultValue: CGRect = .zero
    static func reduce(value: inout CGRect, nextValue: () -> CGRect) { value = nextValue() }
}

/// A drive or folder with staging buttons and a selection outline.
private struct ShelfTile: View {
    @EnvironmentObject var model: AppModel
    let endpoint: Endpoint
    let canSource: Bool
    let canDestination: Bool
    let isSelected: Bool
    @Binding var forceEjectTarget: Volume?
    let stage: (EndpointRole) -> Void
    let toggleSelection: () -> Void

    /// Folder endpoints have no volume of their own.
    private var volume: Volume? {
        shelfEjectVolume(for: endpoint, in: model.volumes)
    }

    private var capacity: (free: Int64, total: Int64)? {
        model.volumes.first { $0.path == endpoint.path }
            .flatMap { v in v.totalBytes.flatMap { t in v.freeBytes.map { ($0, t) } } }
    }

    private var displayName: String {
        if let picked = LooseSourceStaging.displayName(for: endpoint.path) { return picked }
        return endpoint.kind == .folder
            ? volumeRelativePath(endpoint.path)
            : model.endpointDisplayName(endpoint.path)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: endpoint.kind == .folder ? "folder" : "externaldrive")
                    .foregroundStyle(.secondary)
                Text(displayName)
                    .font(.callout.weight(.medium))
                    .lineLimit(1).truncationMode(.middle)
                    .help(displayName + "\n" + endpoint.path)
                Spacer()
                if let cap = capacity {
                    Text("\(bytesString(cap.free)) free")
                        .font(Typo.evidenceQuiet.monospacedDigit())
                        .foregroundStyle(.tertiary)
                }
                if let vol = volume {
                    EjectControl(volume: vol, forceEjectTarget: $forceEjectTarget)
                }
            }
            HStack(spacing: 6) {
                if canSource {
                    stageButton("Source", role: .source,
                                help: "Add \(displayName) as a source. Unstarted cards collect in a batch.")
                }
                if canDestination {
                    stageButton("Destination", role: .destination,
                                help: "Copy TO \(displayName)")
                }
                Spacer(minLength: 0)
                // The folder-inside affordance the old AVAILABLE rows kept
                // visible — a context menu alone hides it (facelift review).
                if endpoint.kind == .volume, canSource || canDestination {
                    Menu {
                        folderInsideItems
                    } label: {
                        Image(systemName: "folder.badge.plus")
                    }
                    .menuStyle(.borderlessButton).hoverHighlight()
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .foregroundStyle(.secondary)
                    .help("Choose a folder or files inside \(displayName) instead of the whole drive")
                    .accessibilityLabel("Choose a folder or files inside \(displayName)")
                }
            }
            SetupRefusalLine(place: .shelfTile(endpoint.path))
        }
        .padding(.horizontal, 10).padding(.vertical, 8)
        .background(.background.secondary, in: .rect(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8)
            .fill(isSelected ? Color.accentColor.opacity(0.12) : .clear)
            .allowsHitTesting(false))
        .overlay(RoundedRectangle(cornerRadius: 8)
            .strokeBorder(isSelected ? Color.accentColor : Color(nsColor: .separatorColor),
                          lineWidth: isSelected ? 2 : 1))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityAction(named: isSelected ? "Deselect" : "Select") { toggleSelection() }
        .contextMenu {
            if canSource, let current = model.sourcePath, model.promotedSource == nil,
               current != endpoint.path, !model.stagedSourceAlreadyRan {
                Button("Replace Source with \(displayName)") {
                    model.anchoringSetupRefusal(at: .shelfTile(endpoint.path)) {
                        _ = model.assign(endpoint.path, as: .source)
                    }
                }
            }
            if endpoint.kind == .volume {
                folderInsideItems
            }
            Button("Reveal in Finder") {
                NSWorkspace.shared.activateFileViewerSelecting(
                    [URL(fileURLWithPath: endpoint.path)])
            }
        }
    }

    @ViewBuilder
    private var folderInsideItems: some View {
        if canSource {
            Button("Choose Source Folder Inside…") {
                model.anchoringSetupRefusal(at: .shelfTile(endpoint.path)) { model.chooseFolder(inside: endpoint.path, as: .source) }
            }
            Button("Choose Source Files Inside…") {
                model.anchoringSetupRefusal(at: .shelfTile(endpoint.path)) { model.chooseSourceFiles(inside: endpoint.path) }
            }
        }
        if canDestination {
            Button("Choose Destination Folder Inside…") {
                model.anchoringSetupRefusal(at: .shelfTile(endpoint.path)) { model.chooseFolder(inside: endpoint.path, as: .destination) }
            }
        }
    }

    private func stageButton(_ title: String, role: EndpointRole,
                             help: String) -> some View {
        Button {
            stage(role)
        } label: {
            Label(title, systemImage: role == .source
                  ? "arrow.up.forward.square" : "arrow.down.forward.square")
                .font(.caption)
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .fixedSize()
        .tint(role == .source ? Semantics.source : Semantics.destination)
        .help(help)
        .accessibilityLabel("Stage \(displayName) as \(title.lowercased())")
    }
}
