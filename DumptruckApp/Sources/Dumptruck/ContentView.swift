import SwiftUI

// Semantic state palette: pinned, never the user's system accent (a safety
// vocabulary must not be recolorable from System Settings). Warning is pushed
// redder than .orange so it never reads as the brand's amber.
//
// These are the VIBRANT tokens — shape fills, bars, tracks, progress tints,
// drop-target strokes, decorative role glyphs. Text and small safety glyphs
// take the appearance-resolved `Semantics.*Text` variants in SemanticColors.swift,
// which clear WCAG AA against a white ground.
//
// `running` is indigo, not blue: blue now means source-side only.
enum Semantics {
    static let success = Color.green
    /// #D2450A, hue 38° (2026-08-28 color audit): pushed off the brand amber.
    /// The old #E8730A sat ΔE00 10.29 from Brand.amber under deuteranopia —
    /// on the confusable threshold, with both ambers in adjacent columns on
    /// the default screen. 38° measures ΔE00 19.9 deuteranopia / 29.3
    /// protanopia from brand, and clears the 3:1 non-text bar on white
    /// (4.57:1) so gauge boundaries read.
    static let warning = Color(red: 0.824, green: 0.271, blue: 0.039)
    static let danger = Color.red
    static let running = Color.indigo
    static let source = Color.blue
    static let destination = Color.teal
}

/// The two-sided workbench: SOURCES | FLOW | DESTINATIONS. Role is expressed
/// by position — a disk on the left is a source, a disk on the right is a
/// destination; bytes travel left-to-right, physically, on screen.
struct ContentView: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.openWindow) private var openWindow
    @State private var forceEjectTarget: Volume?
    /// Why the last click on Start was refused, shown beside the button.
    @State private var startRefusal: String?
    // Watched so the Start tooltip follows the Settings picker at once.
    @AppStorage(Pref.verifyMode) private var verifyModeRaw = "full"

    var body: some View {
        WorkbenchLayout {
            SourcesRail(forceEjectTarget: $forceEjectTarget)
        } center: {
            VStack(spacing: 0) {
                errorStrip
                FlowColumn(forceEjectTarget: $forceEjectTarget)
            }
        } destinations: {
            DestinationsRail(forceEjectTarget: $forceEjectTarget)
        }
        .navigationTitle("Dumptruck")
        .toolbar {
            // Declared before Start: items sharing a placement render in
            // declaration order, so the arcade sits just left of the primary
            // button and the leading title region stays clean. Not
            // .secondaryAction — macOS can fold that into an overflow menu and
            // hide the entrance entirely.
            ToolbarItemGroup(placement: .primaryAction) {
                Button { openWindow(id: "shoot") } label: {
                    Label("Shoot Day", systemImage: "list.clipboard")
                        .labelStyle(.titleAndIcon)
                }
                .help("Shoot Day: rolls, clips, verification and backups (⇧⌘D)")
                // One GROUP, not four items: macOS 26 draws adjacent toolbar
                // items as a shared capsule and mis-sizes it when the items
                // are declared separately — the capsule's leading edge cut
                // through the first icon (alpha round 29 report).
                Button {
                    model.historyShown = true
                } label: {
                    Image(systemName: "clock.arrow.circlepath")
                }
                .help("Job History & CSV Export (\u{2318}Y). Search, filter, and export transfer logs.")
                .accessibilityLabel("Open Job History and CSV Export")
                Button {
                    openWindow(id: "verify")
                } label: {
                    Image(systemName: "checkmark.shield")
                }
                .help("Re-check a card folder Dumptruck copied earlier against its saved checksums (\u{21E7}\u{2318}V)")
                .accessibilityLabel("Verify old copies")
                Button {
                    openWindow(id: "help")
                } label: {
                    Image(systemName: "questionmark.circle")
                }
                .help("Open the Dumptruck guide (also in the Help menu, \u{2318}?)")
                .accessibilityLabel("Open the Dumptruck guide")
                // Always present, by Joshua's explicit call (2026-08-26): an
                // earlier facelift pass showed this only while a job ran, and
                // he wants the Dump Yard one click away at all times. Kept as
                // a stable group member so the macOS 26 capsule never
                // re-lays under the cursor. Last in the group, so play does
                // not sit between History and verification.
                Button {
                    model.arcadeShown = true
                } label: { Image(systemName: "gamecontroller") }
                    .help("The Dump Yard: mini games to play while cards copy")
                    .accessibilityLabel("Open the Dump Yard arcade")
            }
            ToolbarItem(placement: .primaryAction) {
                // Always clickable: SwiftUI toolbar items cache .disabled past
                // invalidation, silently eating clicks. Blocked clicks explain
                // themselves via startOrExplain instead.
                // Read the gate BEFORE starting: once start() runs, canStart
                // is answering about the job that just launched, not the click.
                Button("Start Offload") {
                    let blocked = model.toolbarStartBlockedReason
                    if blocked == nil { Haptics.alignment() } else { Haptics.level() }
                    model.startOrExplain()
                    // A refusal raised after the gate also shows at the button.
                    startRefusal = blocked ?? model.postGateStartRefusal
                    // An ordinary next step is said once, at the button. The
                    // orange strip as well read as an error and pushed the
                    // window down.
                    if let blocked, AppModel.isNextStepReason(blocked), model.lastSetupError == blocked {
                        model.lastSetupError = nil
                    }
                }
                    // Brand amber, not the system accent: the one loud thing
                    // in the chrome (2026-08-26 facelift).
                    // Dimmed, not disabled, when nothing can start: it read
                    // as ready beside three running cards with nothing
                    // staged (Joshua, 2026-11-17). A click still explains.
                    .buttonStyle(BrandProminentButtonStyle(dimmed: model.toolbarStartBlockedReason != nil
                                                              || model.stagedCardAlreadyCopied != nil))
                    .keyboardShortcut(.defaultAction)
                    .help(model.toolbarStartBlockedReason ?? model.postGateStartRefusal
                          ?? model.stagedCardAlreadyCopied.map {
                              "\($0) was already copied. Start checks for anything new."
                          }
                          ?? Self.startHelp(batch: model.startRunsBatch, fast: verifyModeRaw == "fast"))
                    // The reason also shows in the strip over the center, far
                    // from this button, so say it here where the click was.
                    .popover(isPresented: Binding(get: { startRefusal != nil },
                                                  set: { if !$0 { startRefusal = nil } }),
                             arrowEdge: .bottom) {
                        Label(startRefusal ?? "", systemImage: "info.circle")
                            .typeFont(.callout)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: 300, alignment: .leading)
                            .padding(12)
                    }
                    .onChange(of: model.toolbarStartBlockedReason) { old, new in
                        // A click can set the reason and the refusal in one
                        // update; that refusal has to stay up.
                        if new == nil || startRefusal == old { startRefusal = nil }
                    }
            }
        }
        .sheet(item: $forceEjectTarget) { ForceEjectSheet(volume: $0) }
        .sheet(isPresented: $model.arcadeShown) { ArcadeSheet() }
        .sheet(isPresented: $model.historyShown) { JobHistoryView() }
        .sheet(isPresented: $model.cameraTermsShown) { CameraComponentTermsSheet() }
        // Verify Old Copies is its own window (DumptruckCoreApplication),
        // not a sheet: a re-read can take hours, and as a sheet it held this
        // whole window modal, with no drops, eject or Start the entire time
        // (Joshua, 2026-09-28). The app owns its model and result wiring.
        // The batch list is its own window (DumptruckCoreApplication): as a
        // sheet it made this window modal, and the third card dragged to
        // the rail, where the first two went, bounced off (Joshua,
        // 2026-09-21). Each drop or pick that lands in the list fronts the
        // window so the card is seen arriving.
        .onChange(of: model.batchStagingOpenRequests) { _, _ in
            openWindow(id: "batch")
        }
        // Last modifier on the body so the toolbar, the force-eject sheet and
        // the arcade sheet all inherit the operator's Text Size choice.
        .textScaled()
    }

    /// Fast mode only compares sizes, so the tooltip must not promise a verify.
    static func startHelp(batch: Bool, fast: Bool) -> String {
        switch (batch, fast) {
        case (true, true): return "Start the batch. Fast mode: size check only. Copies are not verified (\u{2318}R)"
        case (false, true): return "Begin copy. Fast mode: size check only. Copies are not verified (\u{2318}R)"
        case (true, false): return "Start the batch: copy + verify every card (\u{2318}R)"
        case (false, false): return "Begin copy + verify (\u{2318}R)"
        }
    }

    private func updateLine(_ update: AvailableUpdate) -> String {
        switch model.updatePhase {
        case .downloading: return "Downloading Dumptruck \(update.version)…"
        case .verifying: return "Verifying Dumptruck \(update.version)…"
        case .cancelling: return "Cancelling the update…"
        case .ready: return "Dumptruck \(update.version) is ready to install."
        default: return "Dumptruck \(update.version) is available."
        }
    }

    /// Setup/eject problems surface over the center, where the eye already
    /// is — the rails stay clean for state.
    @ViewBuilder
    private var errorStrip: some View {
        // Manual check results belong in Software Update. Reopening it
        // from here must not replace the release or interrupt a download.
        if let update = model.availableUpdate {
            HStack(spacing: 10) {
                Label(updateLine(update), systemImage: "arrow.down.circle")
                    .typeFont(Typo.safety)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button("Update…") { openWindow(id: "updates") }
                    .controlSize(.small)
                    .help("Open Software Update")
                if model.updatePhase.canHide {
                    Button {
                        model.hideAvailableUpdate()
                    } label: {
                        Image(systemName: "xmark")
                            .frame(width: 18, height: 18).contentShape(Rectangle())
                    }
                    .buttonStyle(HoverHighlightButtonStyle())
                    .foregroundStyle(.secondary)
                    .help("Hide this until the next version")
                    .accessibilityLabel("Hide the update notice until the next version")
                }
            }
            .padding(.horizontal, 14).padding(.vertical, 5)
            .background(Brand.amber.opacity(Semantics.chip))
        }
        if let err = model.engineConfigurationError,
           model.lastSetupError != err {
            Label(err, systemImage: "gearshape.2.fill")
                .typeFont(Typo.safety)
                .foregroundStyle(Semantics.dangerText)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 14).padding(.vertical, 5)
                .background(Semantics.danger.opacity(Semantics.wash))
        }
        if let notice = model.engineResolutionNotice {
            Label(notice, systemImage: "shippingbox.fill")
                .typeFont(Typo.safety)
                .foregroundStyle(Semantics.warningText)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 14).padding(.vertical, 5)
                .background(Semantics.warning.opacity(Semantics.wash))
        }
        if let err = model.lastSetupError {
            // Dismissable: a setup refusal is a message about one click, and
            // it stayed on screen long after its cause was fixed (Joshua,
            // 2026-09-28). The Start gate itself still re-checks everything.
            HStack(spacing: 8) {
                Label(err, systemImage: "exclamationmark.triangle.fill")
                    .typeFont(Typo.safety)
                    .foregroundStyle(Semantics.warningText)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button {
                    model.lastSetupError = nil
                } label: {
                    Image(systemName: "xmark")
                        .frame(width: 18, height: 18).contentShape(Rectangle())
                }
                .buttonStyle(HoverHighlightButtonStyle())
                .foregroundStyle(.secondary)
                .help("Dismiss this message")
                .accessibilityLabel("Dismiss setup message")
            }
            .padding(.horizontal, 14).padding(.vertical, 5)
            .background(Semantics.warning.opacity(Semantics.wash))
        }
        if let err = model.lastEjectError {
            // Dismissable like the setup message: it can outlive its cause
            // once the drive is ejected in Finder or unplugged.
            HStack(spacing: 8) {
                Label(err, systemImage: "eject.circle")
                    .typeFont(Typo.safety)
                    .foregroundStyle(Semantics.dangerText)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button {
                    model.lastEjectError = nil
                } label: {
                    Image(systemName: "xmark")
                        .frame(width: 18, height: 18).contentShape(Rectangle())
                }
                .buttonStyle(HoverHighlightButtonStyle())
                .foregroundStyle(.secondary)
                .help("Dismiss this message")
                .accessibilityLabel("Dismiss eject message")
            }
            .padding(.horizontal, 14).padding(.vertical, 5)
            .background(Semantics.danger.opacity(Semantics.wash))
        }
    }
}

/// The banner's setup refusal, repeated beside the control that caused it.
/// Dismissing the banner clears this too.
struct SetupRefusalLine: View {
    @EnvironmentObject var model: AppModel
    let place: AppModel.SetupRefusalPlace

    var body: some View {
        if let reason = model.setupRefusal(at: place) {
            Label(reason, systemImage: "exclamationmark.triangle.fill")
                .typeFont(Typo.safety)
                .foregroundStyle(Semantics.warningText)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}
