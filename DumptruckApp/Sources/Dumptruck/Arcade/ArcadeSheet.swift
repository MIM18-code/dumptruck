import SwiftUI
import AppKit

/// The Dump Yard: four mini games for the wait while a card hauls. Opened
/// from the toolbar; entirely cosmetic — no game may ever obscure a verdict
/// (it lives in a sheet the operator dismisses).
struct ArcadeSheet: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @State private var game = 0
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

    var body: some View {
        VStack(spacing: 12) {
            HStack {
                Label("The Dump Yard", systemImage: "gamecontroller.fill")
                    .font(.headline)
                Spacer()
                Picker("Game", selection: $game) {
                    Text("Gravel Drop").tag(0)
                    Text("Checksum Pairs").tag(1)
                    Text("Convoy").tag(2)
                    Text("Scavenger").tag(3)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 420)
                Button {
                    dismiss()
                } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(HoverHighlightButtonStyle())
                    .foregroundStyle(.secondary)
                    .keyboardShortcut(.cancelAction)
                    .help("Close")
                    .accessibilityLabel("Close")
            }
            if let job = statusJob {
                ArcadeJobStatus(job: job)
            }
            // The sheet COVERS the job cards, so a standing failure must not
            // hide behind a calm active/queued row (codex v0.4.x review,
            // F6): any failed/unverified job the main window would show gets
            // its own row here, independent of the status row above.
            if let alarm = alarmJob, alarm.id != statusJob?.id {
                ArcadeJobStatus(job: alarm)
            }
            // Pause means PAUSE: the games stay mounted and their loops gate
            // on `paused`, so an app switch never destroys a run (Opus games
            // review, CRITICAL: swapping the view out of the tree wiped
            // @State — score, lives, board — while the copy promised "keep
            // playing"). The material overlay also blocks game gestures.
            Group {
                let live = scenePhase == .active && windowVisible && windowKey
                    && interruptingAlarm == nil
                ZStack {
                    switch game {
                    case 0: GravelDropView(paused: !live)
                    case 1: ChecksumPairsView(paused: !live)
                    case 2: ConvoyView(paused: !live)
                    default: ScavengerView(paused: !live)
                    }
                    if let alarm = interruptingAlarm {
                        VStack(spacing: 10) {
                            ContentUnavailableView("A card needs you",
                                                   systemImage: "exclamationmark.triangle.fill",
                                                   description: Text("\(alarm.label) did not finish clean. Check it before you clear anything."))
                            Button("Keep Playing") { seenFailures.insert(alarm.id) }
                                .buttonStyle(HoverHighlightButtonStyle())
                        }
                        .background(.regularMaterial)
                    } else if !live {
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
            }
            .frame(minWidth: 480, minHeight: 380)
        }
        .padding(16)
        .onChange(of: game) { _, _ in
            // A game left mid-note must not keep ringing under its sibling.
            ArcadeSounds.stopAll()
        }
        .onChange(of: interruptingAlarm?.id) { _, id in
            // Cut any game sound still ringing so the failure is heard alone.
            if id != nil { ArcadeSounds.stopAll() }
        }
        .onAppear {
            // A failure already standing when the sheet opens must not block play.
            seenFailures = Set(model.jobs.filter { $0.verdict == .failed || $0.verdict == .unverified }.map(\.id))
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
    private var alarmJob: Job? {
        let raw = UserDefaults.standard.string(
            forKey: ReceiptVisibility.clearedIDsKey) ?? ""
        let standing = model.jobs.filter { job in
            guard !job.isRunning, ArcadeJobStatus.needsAlarmRow(job) else { return false }
            return !ReceiptVisibility.isCleared(job, raw: raw)
        }
        return ArcadeJobStatus.alarmPick(standing, statusID: statusJob?.id)
    }

    /// The newest failure the operator has not yet seen here. Jobs the
    /// operator stopped never interrupt (no beeper or banner on Stop either).
    private var interruptingAlarm: Job? {
        model.jobs.first(where: { job in
            !job.isRunning && !job.restoredFromJournal && !job.stopRequested
                && (job.verdict == .failed || job.verdict == .unverified)
                && !seenFailures.contains(job.id)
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
    @ObservedObject var job: Job

    /// Standing keep-card facts the main window shows on the card. A routine
    /// backup-drive eject at wrap stays a quiet qualifier, not an alarm row.
    static func needsAlarmRow(_ job: Job) -> Bool {
        job.verdict == .failed || job.verdict == .unverified
            || job.verifiedNeedsAttention || job.hasCustodyFailure
            || (job.destinationAuthorityWithdrawn != nil
                && !job.destinationAuthorityWithdrawnByEjection)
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
    static func qualifier(_ job: Job) -> String? {
        if job.hasCustodyFailure { return "A later check found a damaged copy. Keep the card." }
        if let drive = job.ejectedDestinationName {
            return "\(drive) was ejected. Verify again before clearing the card."
        }
        if job.destinationAuthorityWithdrawn != nil {
            return "Clearing is no longer safe. Keep the card. The verdict above is historical."
        }
        if job.destinationCheckPending { return VerdictBadge.checkingLine }
        if job.verifiedNeedsAttention { return "Verified. Keep the card." }
        return nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Text(job.label)
                    .font(.caption.monospaced())
                    .lineLimit(1).truncationMode(.middle)
                Spacer()
                VerdictBadge(verdict: job.verdict, phaseText: job.activityText,
                             paused: job.isPaused,
                             authorityWithdrawn: job.destinationAuthorityWithdrawn != nil,
                             copyChanged: job.safeWithdrawnByCopyChange,
                             needsAttention: job.verifiedNeedsAttention,
                             stopped: job.stoppedByOperator, compact: true)
            }
            // Same 120 s threshold as the simple-view card, so the sheet does
            // not show a stall the card itself would still hide.
            if job.stallSeconds >= 120, let note = job.stallObservation {
                Label(note, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(Semantics.warningText)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let q = Self.qualifier(job) {
                // Damage and a changed copy are red on the job card; the
                // sheet must not read calmer. A routine eject stays amber.
                let damaged = job.hasCustodyFailure
                    || (job.destinationAuthorityWithdrawn != nil && job.ejectedDestinationName == nil)
                Text(q).font(.caption)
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
