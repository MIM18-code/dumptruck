import SwiftUI
import AppKit

/// The Dump Yard: seven mini games for the wait while a card hauls. Opened
/// from the toolbar; entirely cosmetic — no game may ever obscure a verdict
/// (it lives in a sheet the operator dismisses).
struct ArcadeSheet: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage(ReceiptVisibility.clearedIDsKey) private var clearedIDsRaw = ""
    /// nil shows the game list.
    @State private var game: ArcadeGame? = nil
    /// Highlighted in the list; follows the pointer and the arrow keys.
    @State private var menuSelection: ArcadeGame = .gravelDrop
    /// Games opened this session stay mounted, paused, when the player goes
    /// back to the list, so stepping out never throws a run away. Only the
    /// game on screen is ever unpaused.
    @State private var opened: [ArcadeGame] = []
    @State private var windowVisible = true
    /// The sheet's window is key. Opening Settings (⌘,) or Help on top keeps
    /// the app active and the sheet visible, so scenePhase and occlusion both
    /// said "live" while every key went to the other window and the truck
    /// crashed unattended (Joshua, 2026-09-28).
    @State private var windowKey = true
    /// Failures the operator has seen or that stood before the sheet opened.
    /// A new failure not in this set pauses the game so the fun layer never
    /// competes with it.
    @State private var seenFailures: Set<UUID> = []

    private var title: some View {
        HStack(spacing: 8) {
            if let current = game {
                Button {
                    showMenu()
                } label: {
                    Label("All Games", systemImage: "chevron.left")
                        .labelStyle(.titleAndIcon)
                }
                .buttonStyle(HoverHighlightButtonStyle())
                .foregroundStyle(.secondary)
                .keyboardShortcut("[", modifiers: .command)
                .help("Back to the game list (⌘[). Your run waits here.")
                Text(current.title)
                    .typeFont(.headline)
                    .accessibilityAddTraits(.isHeader)
            } else {
                Label("The Dump Yard", systemImage: "gamecontroller.fill")
                    .labelStyle(.titleAndIcon)
                    .typeFont(.headline)
            }
        }
        .fixedSize()
    }

    private var closeButton: some View {
        Button("Close", systemImage: "xmark.circle.fill") { dismiss() }
            .buttonStyle(HoverHighlightButtonStyle())
            .foregroundStyle(.secondary)
            .keyboardShortcut(.cancelAction)
            .fixedSize()
    }

    private func showMenu() {
        if let current = game { menuSelection = current }
        ArcadeSounds.stopAll()
        game = nil
    }

    private func open(_ g: ArcadeGame) {
        if !opened.contains(g) { opened.append(g) }
        game = g
    }

    @ViewBuilder
    private func gameView(_ g: ArcadeGame, paused: Bool) -> some View {
        switch g {
        case .gravelDrop: GravelDropView(paused: paused)
        case .convoy: ConvoyView(paused: paused)
        case .scavenger: ScavengerView(paused: paused)
        case .syncSlate: SyncSlateView(paused: paused)
        case .checksumPairs: ChecksumPairsView(paused: paused)
        case .drivePacker: DrivePackerView(paused: paused)
        case .patchBay: PatchBayView(paused: paused)
        }
    }

    var body: some View {
        let status = statusJob
        let alarm = alarmJob(excluding: status?.id)
        let interruption = interruptingAlarm
        VStack(spacing: 12) {
            HStack(spacing: 12) {
                title
                Spacer(minLength: 8)
                closeButton
            }
            if let job = status {
                ArcadeJobStatus(job: job)
            }
            // The sheet COVERS the job cards, so a standing failure must not
            // hide behind a calm active/queued row (codex v0.4.x review,
            // F6): any failed/unverified job the main window would show gets
            // its own row here, independent of the status row above.
            if let alarm {
                ArcadeJobStatus(job: alarm)
            }
            // Pause means PAUSE: the games stay mounted and their loops gate
            // on `paused`, so an app switch never destroys a run (Opus games
            // review, CRITICAL: swapping the view out of the tree wiped
            // @State — score, lives, board — while the copy promised "keep
            // playing"). The material overlay also blocks game gestures.
            Group {
                let live = scenePhase == .active && windowVisible && windowKey && interruption == nil
                ZStack {
                    ForEach(opened) { g in
                        let shown = g == game
                        gameView(g, paused: !live || !shown)
                            .opacity(shown ? 1 : 0)
                            .allowsHitTesting(live && shown)
                            .accessibilityHidden(!live || !shown)
                            // A hidden game must not take focus or answer
                            // Return with its own default button.
                            .disabled(!shown)
                    }
                    if game == nil {
                        ArcadeMenu(play: open, selection: $menuSelection)
                            // The alert covers the menu, so keys and
                            // VoiceOver must not reach the games behind it.
                            .disabled(interruption != nil)
                            .accessibilityHidden(interruption != nil)
                    }
                    if let alarm = interruption {
                        VStack(spacing: 10) {
                            ContentUnavailableView("A card needs you",
                                                   systemImage: "exclamationmark.triangle.fill",
                                                   description: Text("Keep the card and check \(alarm.label) in Jobs."))
                            HStack {
                                Button("View Jobs") { dismiss() }
                                    .buttonStyle(.borderedProminent)
                                Button("Keep Playing") { seenFailures.insert(alarm.id) }
                                    .buttonStyle(HoverHighlightButtonStyle())
                            }
                        }
                        .background(.regularMaterial)
                    } else if !live, game != nil {
                        ContentUnavailableView("Dump Yard paused",
                                               systemImage: "pause.circle",
                                               description: Text(scenePhase == .active && windowVisible
                                                   ? "Click here to keep playing."
                                                   : "Return to Dumptruck to keep playing."))
                            .background(.regularMaterial)
                            // A click on an already-key sheet posts no
                            // become-key notification; re-read here so a
                            // missed one can never leave the game stuck.
                            .onTapGesture { refreshWindowVisibility() }
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .environment(\.arcadeShowMenu, showMenu)
            }
            .frame(minWidth: 600, minHeight: 440)
        }
        .padding(16)
        .onChange(of: game) { _, _ in
            // A game left mid-note must not keep ringing under its sibling.
            ArcadeSounds.stopAll()
        }
        .onChange(of: interruption?.id) { _, id in
            // Cut any game sound still ringing so the failure is heard alone.
            if id != nil { ArcadeSounds.stopAll() }
        }
        .onAppear {
            // A failure already standing when the sheet opens must not block play.
            seenFailures = Set(model.jobs.filter { ArcadeJobStatus.needsAlarmRow($0) }.map(\.id))
            // Let AppKit finish attaching the sheet before resolving its own
            // window; the parent is legitimately occluded by that sheet.
            DispatchQueue.main.async { refreshWindowVisibility() }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active { ArcadeSounds.stopAll() }
            refreshWindowVisibility()
        }
        .onReceive(NotificationCenter.default
            .publisher(for: NSWindow.didChangeOcclusionStateNotification)) { _ in
                refreshWindowVisibility()
            }
        .onReceive(NotificationCenter.default
            .publisher(for: NSWindow.didBecomeKeyNotification)) { _ in
                refreshWindowVisibility()
            }
        .onReceive(NotificationCenter.default
            .publisher(for: NSWindow.didResignKeyNotification)) { _ in
                refreshWindowVisibility()
            }
        .onDisappear { ArcadeSounds.stopAll() }
    }

    /// The status strip mirrors the job the operator is actually waiting on:
    /// an ACTIVE transfer first, then a queued one, then this session's
    /// newest settled job. Never `jobs.first` blind — with the journal
    /// restored into the same array, that could be a days-old record, and a
    /// queued job's calm chip must not stand in for a failing transfer
    /// (Opus games review, CRITICAL: fun layer obscuring safety state).
    private var statusJob: Job? {
        let live = model.jobs.filter { !$0.restoredFromJournal }
        return live.first(where: { $0.isRunning && $0.phase != .queued })
            ?? live.first(where: { $0.isRunning })
            ?? live.first
    }

    /// The newest standing failure the MAIN WINDOW would show — live jobs
    /// always, restored receipts unless the operator cleared THAT receipt
    /// (the shared ID rule in ReceiptVisibility; codex verify F1 replaced
    /// the duplicated timestamp math that could hide a post-clear failure).
    /// Rendered as its own row; the verdict still comes only from
    /// Job.verdict via the shared badge.
    private func alarmJob(excluding statusID: UUID?) -> Job? {
        let ids = ReceiptVisibility.decode(clearedIDsRaw)
        let standing = model.jobs.filter { job in
            guard !job.isRunning, ArcadeJobStatus.needsAlarmRow(job) else { return false }
            return !ReceiptVisibility.isCleared(job, ids: ids)
        }
        return ArcadeJobStatus.alarmPick(standing, statusID: statusID)
    }

    /// The newest failure the operator has not yet seen here. Jobs the
    /// operator stopped never interrupt (no beeper or banner on Stop either).
    private var interruptingAlarm: Job? {
        model.jobs.first(where: { job in
            !job.isRunning && !job.restoredFromJournal && !job.stopRequested
                && !seenFailures.contains(job.id)
                && ArcadeJobStatus.needsAlarmRow(job)
        })
    }

    private func refreshWindowVisibility() {
        // Resolve the ATTACHED SHEET, not its parent: AppKit correctly marks
        // the parent occluded while the sheet is open, which would otherwise
        // pause the game the instant it appeared.
        let key = NSApp.keyWindow
        let window = (key?.sheetParent != nil ? key : key?.attachedSheet)
            ?? NSApp.windows.first { $0.sheetParent != nil && $0.isVisible }
            ?? NSApp.mainWindow
        // An attached sheet can report an empty occlusionState while it is
        // visibly frontmost.  Treat only actual hiding/minimization as hidden;
        // scenePhase separately handles another app taking focus.
        windowVisible = window?.isVisible == true
            && window?.isMiniaturized != true
            && window?.sheetParent?.isMiniaturized != true
        // Key status of that same window. The resign/become pair can arrive
        // in either order when focus moves between two of our windows, so
        // this reads the state rather than trusting which notification fired.
        windowKey = window?.isKeyWindow == true
    }
}

/// A modal game may cover the job card, so repeat the SAME Job.verdict at the
/// top of the sheet. This is a pointer, not a second safety state machine.
struct ArcadeJobStatus: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject var job: Job

    /// Standing keep-card facts the main window shows on the card. A routine
    /// backup-drive eject at wrap stays a quiet qualifier, not an alarm row.
    static func needsAlarmRow(_ job: Job) -> Bool {
        ReceiptVisibility.isAlarm(job)
    }

    /// The job for the alarm row. A failure outranks a keep-card note, so a
    /// newer note never hides an older failure, and the job already in the
    /// status row is skipped so a second standing problem still shows.
    static func alarmPick(_ standing: [Job], statusID: UUID?) -> Job? {
        let others = standing.filter { $0.id != statusID }
        return others.first(where: { $0.verdict == .failed || $0.verdict == .unverified })
            ?? others.first
    }

    /// One keep-card line under the badge, same order as the card's header.
    static func qualifier(_ job: Job, liveClearanceNote: String? = nil) -> String? {
        if job.hasCustodyFailure { return "A later check found a damaged copy. Keep the card." }
        if let drive = job.ejectedDestinationName {
            return "\(drive) was ejected. Verify again before clearing the card."
        }
        if job.destinationAuthorityWithdrawn != nil {
            return "Clearing is no longer safe. Keep the card and check the copies."
        }
        if let liveClearanceNote { return liveClearanceNote }
        if job.destinationCheckPending { return VerdictBadge.checkingLine }
        if job.verifiedNeedsAttention { return "Verified. Keep the card." }
        if job.verdict == .verifiedKeepCard { return JobHeaderBand.keepCardNote(for: job) }
        return nil
    }

    var body: some View {
        let liveNote = model.liveClearanceNote(for: job)
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Text(job.label)
                    .typeFont(.caption.monospaced())
                    .lineLimit(1).truncationMode(.middle)
                Spacer()
                VerdictBadge(job: job, liveClearanceNote: liveNote, compact: true)
            }
            // Same 120 s threshold as the simple-view card, so the sheet does
            // not show a stall the card itself would still hide.
            if job.stallSeconds >= 120, let note = job.stallObservation {
                Label(note, systemImage: "exclamationmark.triangle.fill")
                    .typeFont(.caption)
                    .foregroundStyle(Semantics.warningText)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let q = Self.qualifier(job, liveClearanceNote: liveNote) {
                // Damage and a changed copy are red on the job card; the
                // sheet must not read calmer. A routine eject stays amber.
                let damaged = job.hasCustodyFailure
                    || (job.destinationAuthorityWithdrawn != nil && job.ejectedDestinationName == nil)
                Text(q).typeFont(.caption)
                    .foregroundStyle(q == VerdictBadge.checkingLine ? Semantics.runningText
                                     : damaged ? Semantics.dangerText : Semantics.warningText)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 6)
        .background(.quaternary.opacity(0.35), in: .rect(cornerRadius: 8))
        .accessibilityElement(children: .combine)
    }
}
