import SwiftUI
import UniformTypeIdentifiers

/// Right rail: where bytes go TO. Staged destinations carry the capacity
/// gauge, shortfall flag, rendered template path, lock, and eject — a row of
/// their own on a surface that isn't also holding cards.
struct DestinationsRail: View {
    @EnvironmentObject var model: AppModel
    @Binding var forceEjectTarget: Volume?
    @AppStorage("focusJobs") private var focusJobs = false
    @ObservedObject private var presetStore = IngestPresetStore.shared
    @State private var dropTargeted = false
    @State private var savePresetShown = false
    @State private var pendingDeletePreset: IngestPreset?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(spacing: 0) {
            if focusJobs {
                RailSpine(role: .destination, forceEjectTarget: $forceEjectTarget)
            } else {
                railHeader
                Divider()
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        SetupRefusalLine(place: .destinationsRail)
                        stagedSection
                        runningSection
                    }
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                Spacer(minLength: 0)
                Divider()
                railFooter
            }
        }
        .overlay(
            RoundedRectangle(cornerRadius: 6)
                .strokeBorder(Semantics.destination,
                              style: StrokeStyle(lineWidth: 2, dash: [6, 4]))
                .padding(3)
                .opacity(dropTargeted ? 1 : 0)
                .allowsHitTesting(false)
        )
        .contentShape(Rectangle())
        .dropDestination(for: ShelfDragPayload.self) { items, _ in
            let paths = items.flatMap(\.paths)
            guard !paths.isEmpty, paths.allSatisfy({ $0.hasPrefix("/") }) else { return false }
            let landed = RailMotion.run(reduceMotion: reduceMotion) {
                model.assignDroppedDestinations(paths)
            }
            if landed { Haptics.alignment() } else { Haptics.level(); model.setupRefusalPlace = .destinationsRail }
            return landed
        } isTargeted: { targeted in
            withAnimation(.easeOut(duration: 0.14)) { dropTargeted = targeted }
        }
        .sheet(isPresented: $savePresetShown) {
            SaveIngestPresetSheet()
                .environmentObject(model)
        }
        // Same question Settings asks: a slip in the menu must not remove a
        // saved setup outright.
        .confirmationDialog(
            "Delete preset \"\(pendingDeletePreset?.name ?? "")\"?",
            isPresented: Binding(
                get: { pendingDeletePreset != nil },
                set: { if !$0 { pendingDeletePreset = nil } }),
            presenting: pendingDeletePreset
        ) { preset in
            Button("Delete Preset", role: .destructive) {
                if let error = presetStore.delete(id: preset.id) {
                    model.lastSetupError = error
                    model.setupRefusalPlace = .presets
                }
                pendingDeletePreset = nil
            }
            Button("Cancel", role: .cancel) { pendingDeletePreset = nil }
        } message: { _ in
            Text("Its saved destinations and settings are removed. Drives and folders are not touched.")
        }
    }

    // One quiet header; the two-separate-drives badge lives on it so the
    // count survives the removal of the section scaffolding (2026-08-26
    // facelift — the badge is a safety affordance and must never vanish).
    private var railHeader: some View {
        // Green only when 2+ drives or folders (extra folders do not count)
        // are staged AND none share a volume. Two folders on one drive are
        // ONE copy, and this badge must never pre-grant the two-copy
        // condition the engine hasn't attested (Kimi K3 workbench audit
        // finding 1).
        let twoSeparate = model.destinationAnchorsWithoutExtraFolders.count >= 2
            && model.sameDriveDestinationPaths.isEmpty
        return VStack(alignment: .trailing, spacing: 1) {
            HStack(spacing: 8) {
                Spacer()
                if !model.destinationPaths.isEmpty {
                    Label {
                        Text("\(model.destinationPaths.count)")
                            .monospacedDigit()
                    } icon: {
                        Image(systemName: twoSeparate
                              ? "checkmark.circle.fill" : "externaldrive")
                    }
                    .font(Typo.safety)
                    // One drive is a normal offload, not a fault: grey,
                    // not amber. Green still means two separate drives.
                    .foregroundStyle(twoSeparate
                                     ? AnyShapeStyle(Semantics.successText)
                                     : AnyShapeStyle(.secondary))
                    .accessibilityLabel(badgeSpokenLabel(twoSeparate: twoSeparate))
                    .accessibilityHint("The engine confirms separate physical drives when the job starts.")
                    .help("Two destinations on separate physical devices are required before a card can be called safe to clear. The engine resolves physical devices at Start; its attestation is what decides \(Job.Verdict.safeToWipe.displayLine).")
                }
                Text(model.destinationPaths.count == 1 ? "Destination" : "Destinations")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Semantics.destinationText)
                    .accessibilityAddTraits(.isHeader)
            }
            if !model.destinationFolderRelativePath.isEmpty {
                Text("into …/\(model.destinationFolderRelativePath)")
                    .font(Typo.evidenceQuiet.monospaced())
                    .foregroundStyle(.tertiary)
                    .lineLimit(1).truncationMode(.head)
                    .help("This folder is used on every destination when the job starts")
            }
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
        .padding(.horizontal, 12).padding(.vertical, 8)
    }

    /// What the badge's glyph and colour say, in words for VoiceOver. It
    /// never claims physical separation: that is the engine's call at Start.
    private func badgeSpokenLabel(twoSeparate: Bool) -> String {
        let n = model.destinationPaths.count
        if twoSeparate {
            // Extra folders share their drive, so only the anchors are
            // separate.
            let anchors = model.destinationAnchorsWithoutExtraFolders.count
            return anchors == n ? "\(n) destinations on separate drives"
                                : "\(n) destinations, \(anchors) on separate drives"
        }
        if n == 1 {
            return "1 destination. A second separate drive is needed before a card can be called safe to clear"
        }
        return "\(n) destinations, not on separate drives"
    }

    @ViewBuilder
    private var stagedSection: some View {
        if let notice = model.destinationsRemovedNotice {
            Label(notice, systemImage: "exclamationmark.triangle.fill")
                .font(Typo.safety)
                .foregroundStyle(Semantics.warningText)
        }
        if model.destinationPaths.isEmpty {
            // Empty means invitation — and the safety sentence stays: it is
            // the one line a first-time operator must read.
            RailDropSlot(title: "Drop drives here",
                         subtitle: "Two separate drives let Dumptruck tell you a card is safe to clear.",
                         tint: Semantics.destination)
        } else {
            let sameDrive = model.sameDriveDestinationPaths
            ForEach(model.destinationPaths, id: \.self) { path in
                DestinationCard(path: path,
                                sharesDriveWithAnother: sameDrive.contains(path),
                                forceEjectTarget: $forceEjectTarget)
                    .transition(.scale.combined(with: .opacity))
            }
            if !sameDrive.isEmpty {
                Label("Two of these are on the same drive, so they count as one copy.",
                      systemImage: "exclamationmark.triangle.fill")
                    .font(Typo.safety)
                    .foregroundStyle(Semantics.warningText)
            }
            let readOnly = model.readOnlyDestinationPaths
            if !readOnly.isEmpty {
                Label("\(readOnly.map(model.endpointDisplayName).joined(separator: ", ")) "
                      + (readOnly.count == 1 ? "is" : "are")
                      + " read-only, so the copy will fail there. macOS can't write to NTFS or locked drives.",
                      systemImage: "exclamationmark.triangle.fill")
                    .font(Typo.safety)
                    .foregroundStyle(Semantics.warningText)
            }
        }
    }

    /// Drives a running job is still writing to, once the operator has taken
    /// them off the staged list to set up the next card. Without this row the
    /// drive looks free on this rail while bytes are still landing on it.
    @ViewBuilder
    private var runningSection: some View {
        let roots = model.jobs.filter(\.isRunning).flatMap(\.destinations)
        let drives = roots.map { root in
            model.volumes.first { pathIsAtOrInsideLexically(root, root: $0.path) }?.path ?? root
        }
        let unique = (Array(NSOrderedSet(array: drives)) as? [String] ?? []).filter { drive in
            !model.destinationPaths.contains {
                pathIsAtOrInsideLexically($0, root: drive) || pathIsAtOrInsideLexically(drive, root: $0)
            }
        }
        if !unique.isEmpty {
            RailSectionHeader(title: "Running")
            ForEach(unique, id: \.self) { drive in
                RunningRailRow(path: drive, role: .destination, forceEjectTarget: $forceEjectTarget)
            }
        }
    }

    private var railFooter: some View {
        HStack {
            if !model.destinationFolderRelativePath.isEmpty {
                Button("Stop Using Folder") {
                    model.clearMirroredDestinationFolder()
                }
                .font(.caption)
                .buttonStyle(HoverHighlightButtonStyle())
                .help("Copy into each drive's root instead of …/\(model.destinationFolderRelativePath)")
            }
            Spacer()
            presetMenu
            Button {
                model.anchoringSetupRefusal(at: .destinationsRail) { model.chooseFolder(as: "dest") }
            } label: {
                ViewThatFits(in: .horizontal) {
                    Label("Choose Destination Folder…", systemImage: "folder.badge.plus")
                        .fixedSize()
                    Label("Choose Folder…", systemImage: "folder.badge.plus")
                        .fixedSize()
                    Image(systemName: "folder.badge.plus")
                }
                .font(.caption)
            }
            .accessibilityLabel("Choose Destination Folder")
            .buttonStyle(HoverHighlightButtonStyle())
            .help("Copy into an existing folder instead of a drive root. The card folder is created inside it.")
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
    }

    private var presetMenu: some View {
        Menu {
            Button {
                savePresetShown = true
            } label: {
                Label("Save Current as Preset…", systemImage: "bookmark")
            }

            Menu {
                if presetStore.presets.isEmpty {
                    Text("No saved presets")
                } else {
                    ForEach(presetStore.presets) { preset in
                        Button {
                            if model.applyIngestPreset(preset) != nil { model.setupRefusalPlace = .presets }
                        } label: {
                            Text(preset.name)
                        }
                    }
                }
            } label: {
                Label("Apply Preset", systemImage: "arrow.down.doc")
            }

            Button {
                if model.applyLastIngestDestinations() != nil { model.setupRefusalPlace = .presets }
            } label: {
                Label("Use Last Destinations", systemImage: "clock.arrow.circlepath")
            }
            // Dimmed, the macOS way, when nothing is remembered yet.
            .disabled(presetStore.lastDestinations == nil)

            if !presetStore.presets.isEmpty {
                Divider()
                Menu {
                    ForEach(presetStore.presets) { preset in
                        Button(role: .destructive) {
                            pendingDeletePreset = preset
                        } label: {
                            Text(preset.name)
                        }
                    }
                } label: {
                    Label("Delete Preset", systemImage: "trash")
                }
            }

            if let notice = presetStore.storageNotice {
                Divider()
                Label(notice, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(Semantics.warningText)
            }
        } label: {
            Label("Presets", systemImage: presetStore.storageNotice == nil
                  ? "bookmark"
                  : "bookmark.slash")
                .font(.caption)
        }
        // The label's own .font does not reach a borderless menu's title;
        // it drew at body size beside the caption-size button next to it.
        .menuStyle(.borderlessButton).hoverHighlight()
        .font(.caption)
        .controlSize(.small)
        .fixedSize()
        .help("Save, apply, delete, or restore destination presets")
        .accessibilityLabel("Destination presets")
        // A refused preset action says why on this menu, not only in the
        // window banner (no silent buttons, 2026-11-19).
        .popover(isPresented: Binding(
            get: { model.setupRefusal(at: .presets) != nil },
            set: { if !$0, model.setupRefusalPlace == .presets { model.setupRefusalPlace = nil } }),
                 arrowEdge: .top) {
            Label(model.setupRefusal(at: .presets) ?? "", systemImage: "exclamationmark.triangle.fill")
                .font(.callout)
                .foregroundStyle(Semantics.warningText)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: 300, alignment: .leading)
                .padding(12)
        }
    }
}

/// A staged destination: identity, lock, eject, capacity gauge with the
/// shortfall flag, and the rendered template path — everything the operator
/// checks before trusting a drive with footage.
struct DestinationCard: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let path: String
    let sharesDriveWithAnother: Bool
    @Binding var forceEjectTarget: Volume?

    private var volume: Volume? {
        model.volumes.first { pathIsAtOrInsideLexically(path, root: $0.path) }
    }

    private var isExtraFolder: Bool { model.isExtraDestinationFolder(path) }

    private var templatePreflight: TemplateRenderer.PreflightReport {
        let d = UserDefaults.standard
        let template = d.string(forKey: Pref.folderTemplate) ?? ""
        let project = d.string(forKey: Pref.projectName) ?? ""
        let volName = model.sourcePath.map(LooseSourceStaging.templateVolumeName) ?? ""
        let context = TemplateContext(
            project: project,
            volumeName: volName,
            cardLabel: model.label,
            date: Date(),
            cameraFormat: (model.inspection?.formatName == "?" ? "" : (model.inspection?.formatName ?? "")).replacingOccurrences(of: "/", with: "-"),
            reel: model.inspection?.reelName ?? "",
            jobID: "PREVIEW"
        )
        return TemplateRenderer.preflight(template, context: context)
    }

    @ViewBuilder
    private func preflightBadge(_ report: TemplateRenderer.PreflightReport) -> some View {
        if !report.template.isEmpty {
            if report.hasMalformed {
                Label {
                    Text(report.summaryDescription)
                        .font(Typo.safety)
                        .fixedSize(horizontal: false, vertical: true)
                } icon: {
                    Image(systemName: "exclamationmark.octagon.fill")
                }
                .foregroundStyle(Semantics.warningText)
                .help(report.summaryDescription)
                .accessibilityLabel("Destination template malformed: \(report.accessibilitySummary)")
            } else if report.hasUnavailable {
                Label {
                    Text(report.summaryDescription)
                        .font(Typo.safety)
                        .fixedSize(horizontal: false, vertical: true)
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill")
                }
                .foregroundStyle(Semantics.warningText)
                .help(report.summaryDescription)
                .accessibilityLabel("Destination template tokens unavailable: \(report.accessibilitySummary)")
            } else if report.hasOmitted {
                // No project name is a normal day: the path above already
                // shows where the footage lands, so the card says nothing.
                // The yellow note on every destination read as a standing
                // error (tester feedback, 2026-11-03).
                EmptyView()
            } else if report.hasFallback {
                Label {
                    Text(report.summaryDescription)
                        .font(Typo.safety)
                        .fixedSize(horizontal: false, vertical: true)
                } icon: {
                    Image(systemName: "questionmark.circle")
                }
                .foregroundStyle(.secondary)
                .help("Placeholder values will resolve when live inputs are confirmed at start")
                .accessibilityLabel("Destination template fallback inputs: \(report.accessibilitySummary)")
            } else if !report.tokens.isEmpty {
                // "Tokens resolved (1)" was template-engine vocabulary on
                // an operator's card (Joshua, 2026-09-04). The rendered
                // path above already shows the result; this line only
                // needs to say the folder is settled, and the tooltip
                // keeps the placeholder-to-value detail for anyone curious.
                Label {
                    Text("Folder path ready")
                        .font(Typo.safety)
                } icon: {
                    Image(systemName: "checkmark.circle")
                }
                .foregroundStyle(.secondary)
                .help("Every placeholder in the folder template has a value:\n"
                      + report.tokens.map { "\($0.token): \($0.value ?? "")" }.joined(separator: "\n"))
                .accessibilityLabel("Destination folder path ready: \(report.accessibilitySummary)")
            }
        }
    }

    /// The folder choices for a drive card, shared by its folder button and
    /// its right-click menu so the wording lives in one place.
    @ViewBuilder
    private func folderItems(_ vol: Volume) -> some View {
        Button("Choose Destination Folder Inside \(vol.name)…") {
            model.anchoringSetupRefusal(at: .destinationsRail) {
                model.chooseDestinationFolder(on: vol.path)
            }
        }
        if path == vol.path {
            Button("Also Copy to Another Folder on This Drive…") {
                model.anchoringSetupRefusal(at: .destinationsRail) {
                    model.chooseExtraDestinationFolder(onDrive: vol.path)
                }
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Image(systemName: volume == nil ? "folder.fill" : "externaldrive.fill")
                    .foregroundStyle(Semantics.destinationText)
                // Names in the system face; mono stays reserved for paths.
                Text(model.endpointDisplayName(path))
                    .font(.callout.weight(.medium))
                    .lineLimit(1).truncationMode(.middle)
                    .help(model.endpointDisplayName(path) + "\n" + path)
                Spacer()
                if let vol = volume, case let state = model.ejectState(vol), !state.oneClick {
                    Image(systemName: "lock.fill")
                        .foregroundStyle(Semantics.warningText)
                        .help(state.hold?.summary ?? "Transfer in progress. Do not remove this drive.")
                        .accessibilityLabel(state.hold?.summary ?? "Transfer in progress. Do not remove this drive.")
                }
                if let vol = volume, !isExtraFolder {
                    if path == vol.path {
                        // A context menu alone hid the extra-folder item, so
                        // the button opens a menu with both choices.
                        Menu {
                            folderItems(vol)
                        } label: {
                            Image(systemName: "folder.badge.plus")
                        }
                        .menuStyle(.button)
                        .buttonStyle(HoverHighlightButtonStyle())
                        .menuIndicator(.hidden)
                        .fixedSize()
                        .foregroundStyle(Semantics.destinationText)
                        .help("Select a destination folder on \(vol.name), or also copy to "
                              + "another folder on this drive. The same folder path "
                              + "is used on every destination. Shortcut: ⇧⌘O")
                        .accessibilityLabel("Select destination folder on \(vol.name)")
                    } else {
                        Button {
                            model.anchoringSetupRefusal(at: .destinationsRail) {
                                model.chooseDestinationFolder(on: vol.path)
                            }
                        } label: {
                            Image(systemName: "folder.badge.plus")
                        }
                        .buttonStyle(HoverHighlightButtonStyle())
                        .foregroundStyle(Semantics.destinationText)
                        .help("Select a destination folder on \(vol.name). The same folder path "
                              + "is used on every destination. Shortcut: ⇧⌘O")
                        .accessibilityLabel("Select destination folder on \(vol.name)")
                    }
                    EjectControl(volume: vol, forceEjectTarget: $forceEjectTarget)
                }
                Button {
                    RailMotion.run(reduceMotion: reduceMotion) {
                        model.unassignDestination(path)
                    }
                } label: { Image(systemName: "minus.circle") }
                    .buttonStyle(HoverHighlightButtonStyle())
                    .foregroundStyle(.tertiary)
                    .help("Remove from this job")
                    .accessibilityLabel("Remove destination from this job")
            }
            // Mounted drives read the 30 s volume snapshot, never statfs in
            // body: a stalled mount would freeze the window. A folder on the
            // Mac's own disk is not in that snapshot, so it keeps statfs.
            if let cap = volume.flatMap({ v -> (free: Int64, total: Int64)? in
                   guard let f = v.freeBytes, let t = v.totalBytes else { return nil }
                   return (free: f, total: t)
               }) ?? (path.hasPrefix("/Volumes/") ? nil : Volume.capacity(ofPath: path)) {
                CapacityGauge(free: cap.free, total: cap.total,
                              needed: (model.inspection?.bytes).flatMap { $0 > 0 ? $0 : nil })
            }
            if let rendered = model.effectiveDestinations([path], forSource: model.sourcePath).first,
               rendered != path {
                Text("…/" + volumeRelativePath(rendered).split(separator: "/")
                        .dropFirst().joined(separator: "/"))
                    .font(Typo.evidence.monospaced())
                    .foregroundStyle(.tertiary)
                    .lineLimit(1).truncationMode(.head)
                    .help("Destination folder + Organize template. The card-name folder goes inside it.")
            }
            // Extra folders take no Organize template, so its note does not
            // apply to them (Codex GUI review of 0.5.10).
            if !templatePreflight.template.isEmpty, !isExtraFolder {
                preflightBadge(templatePreflight)
            }
            if isExtraFolder, let vol = volume {
                // Picked on purpose from the drive's menu: a quiet note, not
                // a warning, and never a claim of a second copy.
                Text("Extra folder on \(vol.name) · same drive, not a separate copy")
                    .font(Typo.safety)
                    .foregroundStyle(.secondary)
            } else if sharesDriveWithAnother {
                Label("same drive as another destination", systemImage: "link")
                    .font(Typo.safety)
                    .foregroundStyle(Semantics.warningText)
            }
        }
        .padding(8)
        .background(.background.secondary, in: .rect(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8)
            .strokeBorder(Semantics.destination.opacity(0.35)))
        .ejectGlide(isEjecting: volume.map {
            model.ejectingVolumePaths.contains($0.path)
        } ?? false)
        .contextMenu {
            if let vol = volume, !isExtraFolder {
                folderItems(vol)
            }
            Button("Reveal in Finder") {
                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
            }
        }
        .draggable(URL(fileURLWithPath: path))
    }
}
