import QuickLook
import SwiftUI

private struct ShootDayStorageNotice: View {
    @ObservedObject var book: ShootBook

    var body: some View {
        if let warning = book.storageWarning {
            Label(warning, systemImage: "exclamationmark.triangle.fill")
                .typeFont(Typo.safety).foregroundStyle(Semantics.warningText)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 14).padding(.vertical, 6)
                .background(Semantics.warning.opacity(Semantics.wash))
        }
    }
}

/// Center column: the bench (staging) pinned on top, then job cards whose
/// lanes run left-to-right — source side to destination side. Direction of
/// travel is physical, on screen.
struct FlowColumn: View {
    @EnvironmentObject var model: AppModel
    @Binding var forceEjectTarget: Volume?
    @AppStorage(Pref.verifyMode) private var verifyMode = "full"
    @State private var confirmJournalQuarantine = false
    /// Live jobs the operator cleared from the column this window session.
    /// IDs recorded at press time, never a time watermark, for the reasons
    /// ReceiptVisibility gives. History keeps every record.
    @State private var clearedLiveJobIDs: Set<UUID> = []
    @AppStorage(Pref.notifyOnCompletion) private var notifyOnCompletion = true
    @AppStorage("notificationsHintDismissed") private var notificationsHintDismissed = false

    var body: some View {
        VStack(spacing: 0) {
            if let journalError = model.journalError {
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Label(journalError, systemImage: "exclamationmark.octagon.fill")
                        .typeFont(Typo.safety)
                        .foregroundStyle(Semantics.dangerText)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if model.canQuarantineJournal {
                        Button("Set Aside and Start Fresh…") {
                            confirmJournalQuarantine = true
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .help("Keep the unreadable job history as a separate file and start an empty one")
                    }
                }
                .padding(.horizontal, 14).padding(.vertical, 6)
                .background(Semantics.danger.opacity(Semantics.wash))
            }
            ShootDayStorageNotice(book: model.shootBook)
            if let notice = model.journalQuarantineNotice {
                Label(notice, systemImage: "archivebox.fill")
                    .typeFont(Typo.safety)
                    .foregroundStyle(Semantics.warningText)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 14).padding(.vertical, 6)
                    .background(Semantics.warning.opacity(Semantics.wash))
            }
            if verifyMode == "fast" {
                fastModeStrip
            }
            if !model.queuedJobs.isEmpty || model.isDispatchPaused {
                QueueControlBar()
                    .padding(.horizontal, 14)
                    .padding(.top, 8)
            }
            // This session's work owns the stage; journal history opens as
            // quiet receipts at the bottom and connected hardware waits on
            // the ConnectedShelf (2026-08-26 facelift). First paint is never
            // dominated by a days-old alarm: the receipt keeps its verdict
            // chip visible and truthful, while the full-card treatment is
            // reserved for jobs from THIS session.
            let liveJobs = model.jobs.filter { !$0.restoredFromJournal }
            // A cleared job comes back if it stops being clearable (a later
            // custody failure, a changed copy): Clear hides finished good
            // news, never a new alarm.
            let shownLiveJobs = liveJobs.filter {
                !(clearedLiveJobIDs.contains($0.id) && LiveJobClearing.isClearable($0))
                    && !model.isDismissed($0)
            }
            let clearable = shownLiveJobs.filter(LiveJobClearing.isClearable)
            if model.sourcePath == nil && shownLiveJobs.isEmpty {
                IdleStage(staging: model.batchStagingModel)
            } else {
                // Once the card joins the batch, Review Batch owns its name.
                if model.sourcePath != nil, model.promotedSource == nil {
                    BenchCard()
                        .padding(.horizontal, 14).padding(.top, 12)
                }
                BatchBench(staging: model.batchStagingModel)
                if let done = model.allDoneSummary {
                    allDoneStrip(done)
                }
                if AppModel.showsNotificationsOffHint(
                    off: model.notificationsOff, notifyOnCompletion: notifyOnCompletion,
                    dismissed: notificationsHintDismissed, hasLiveJobs: !liveJobs.isEmpty) {
                    notificationsOffHint
                }
                ScrollView {
                    LazyVStack(spacing: 12) {
                        if !clearable.isEmpty {
                            clearFinishedRow(clearable, allLive: liveJobs)
                        }
                        ForEach(shownLiveJobs) { job in
                            JobCard(job: job)
                        }
                    }
                    .padding(14)
                }
            }
            ConnectedShelf(forceEjectTarget: $forceEjectTarget)
            ReceiptStrip()
        }
        .confirmationDialog("Set aside the unreadable job history?",
                            isPresented: $confirmJournalQuarantine,
                            titleVisibility: .visible) {
            Button("Set Aside and Start Fresh", role: .destructive) {
                model.quarantineInvalidJournal()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Dumptruck can't read its job history. It will move the file aside and keep it, then start an empty history. Old jobs won't appear and can't be used to eject or clear a card.")
        }
    }

    /// A long shooting day stacked every finished card in the column with no
    /// way to put them away short of relaunching (Joshua, 2026-09-28). Only
    /// settled good news is cleared; failures and anything still running
    /// stay on the stage.
    private func clearFinishedRow(_ clearable: [Job], allLive: [Job]) -> some View {
        HStack {
            Spacer()
            Button("Hide Finished (\(clearable.count))") {
                // Pruned to jobs that still exist so the set stays bounded.
                let current = Set(allLive.map(\.id))
                clearedLiveJobIDs = clearedLiveJobIDs.intersection(current)
                    .union(clearable.map(\.id))
                model.dismissAllDone()
            }
            .buttonStyle(.link).hoverHighlight()
            .typeFont(.caption)
            .help("Hide finished jobs. Failed ones stay. Everything stays in History.")
            .accessibilityLabel("Hide finished jobs from the column; records remain in History")
        }
    }

    private func allDoneStrip(_ done: AllDoneSummary) -> some View {
        let tint: Color
        let fill: Color
        let symbol: String
        switch done.tone {
        case .good: tint = Semantics.successText; fill = Semantics.success; symbol = "checkmark.seal.fill"
        case .attention: tint = Semantics.warningText; fill = Semantics.warning; symbol = "exclamationmark.triangle.fill"
        case .failed: tint = Semantics.dangerText; fill = Semantics.danger; symbol = "xmark.octagon.fill"
        }
        return HStack(spacing: 8) {
            Label(done.line, systemImage: symbol)
                .typeFont(.callout.weight(.semibold))
                .foregroundStyle(tint)
            Spacer()
            Button { model.dismissAllDone() } label: { Image(systemName: "xmark").imageScale(.small).frame(width: 18, height: 18).contentShape(Rectangle()) }
                .buttonStyle(HoverHighlightButtonStyle())
                .foregroundStyle(.secondary)
                .help("Dismiss this summary")
                .accessibilityLabel("Dismiss summary")
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .background(fill.opacity(Semantics.wash), in: .rect(cornerRadius: 8))
        .padding(.horizontal, 14).padding(.top, 10)
    }

    private var notificationsOffHint: some View {
        HStack(spacing: 8) {
            Label("Notifications are off for Dumptruck, so finished jobs won't pop up.",
                  systemImage: "bell.slash")
                .typeFont(.caption)
                .foregroundStyle(.secondary)
            Spacer()
            Button("Turn On…") {
                let id = Bundle.main.bundleIdentifier ?? ""
                if let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension?id=\(id)") {
                    NSWorkspace.shared.open(url)
                }
            }
            .buttonStyle(.link)
            .typeFont(.caption)
            Button { notificationsHintDismissed = true } label: { Image(systemName: "xmark").imageScale(.small).frame(width: 18, height: 18).contentShape(Rectangle()) }
                .buttonStyle(HoverHighlightButtonStyle())
                .foregroundStyle(.tertiary)
                .help("Don't show this again")
                .accessibilityLabel("Don't show this again")
        }
        .padding(.horizontal, 14).padding(.top, 8)
    }

    /// Fast mode is a day-long trap if it's only visible in Settings (Kimi
    /// K3 review): an ambient strip while it is active.
    private var fastModeStrip: some View {
        // The operator chose Fast mode; say so once, quietly. Each job's
        // badge still says COPIED · NOT VERIFIED (Joshua, 2026-11-03: an
        // orange strip on every screen read as a standing warning).
        Label("Fast mode: copies are size-checked, not read back",
              systemImage: "hare.fill")
            .typeFont(Typo.evidence)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 5)
            .foregroundStyle(.secondary)
            .overlay(alignment: .bottom) { Divider() }
    }
}

/// The center with no card on the bench and no job: the welcome steps, or
/// the staged batch. A batch used to leave "Insert a card" on the stage
/// over three cards waiting on the rail (2026-11-11). Observes the batch
/// model directly: its list changes without AppModel publishing.
struct IdleStage: View {
    @ObservedObject var staging: BatchSourceStagingModel

    var body: some View {
        if staging.candidates.isEmpty {
            EmptyFlowState()
        } else {
            VStack(spacing: 0) {
                BatchBenchCard(staging: staging)
                    .padding(.horizontal, 14).padding(.top, 12)
                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

/// The batch card under the bench or above the job cards, when one is staged.
struct BatchBench: View {
    @ObservedObject var staging: BatchSourceStagingModel

    var body: some View {
        if !staging.candidates.isEmpty {
            BatchBenchCard(staging: staging)
                .padding(.horizontal, 14).padding(.top, 12)
        }
    }
}

/// What Start Offload will do with the batch, on the stage where the eye
/// is: each card with its size and state, where the cards go, and the one
/// line Start would answer with. The rail list stays the place to remove a
/// card; names are changed in the batch window.
struct BatchBenchCard: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject var staging: BatchSourceStagingModel

    private static let shownRows = 5

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Batch: ^[\(staging.candidates.count) card](inflect: true)")
                        .typeFont(.headline)
                    // Wraps at the narrow window: cut in the middle it read
                    // "351 file…_A + SHUTTLE_B".
                    Text(summary)
                        .typeFont(Typo.safetyBody)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
                Button {
                    model.openBatchWindow()
                } label: {
                    Label("Review Batch…", systemImage: "square.stack.3d.up")
                }
                .buttonStyle(.bordered)
                .fixedSize()
                .help("Check or change the card names and see where each card goes")
            }
            VStack(alignment: .leading, spacing: 6) {
                ForEach(staging.candidates.prefix(Self.shownRows)) { candidate in
                    BatchBenchRow(candidate: candidate)
                }
                if staging.candidates.count > Self.shownRows {
                    Text("and \(staging.candidates.count - Self.shownRows) more in Review Batch")
                        .typeFont(Typo.evidence)
                        .foregroundStyle(.secondary)
                        .padding(.leading, 22)
                }
            }
            // Rail drops don't open the batch window, so a card left out has
            // to be explained here too.
            if let notice = staging.notice {
                HStack(spacing: 8) {
                    Label(notice, systemImage: "info.circle")
                        .typeFont(Typo.safetyBody)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    Button { staging.notice = nil } label: {
                        Image(systemName: "xmark")
                            .imageScale(.small)
                            .frame(width: 18, height: 18)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(HoverHighlightButtonStyle())
                    .foregroundStyle(.secondary)
                    .help("Dismiss this message")
                    .accessibilityLabel("Dismiss message")
                }
            }
            footer
        }
        .padding(14)
        .stagePanel()
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Staged batch")
    }

    private var summary: String {
        var parts: [String] = []
        if staging.totalCandidateBytes > 0 {
            parts.append("\(fileCount(staging.totalCandidateFiles)), \(bytesString(staging.totalCandidateBytes))")
        }
        if !model.destinationPaths.isEmpty {
            parts.append("to " + StartSummary.destinationNames(model))
        }
        return parts.isEmpty ? "Dumptruck reads the cards once you add a destination." : parts.joined(separator: " ")
    }

    /// Same voice as the bench footer: the next step quietly, a problem in
    /// the warning color, and a plain line when Start would run.
    @ViewBuilder
    private var footer: some View {
        if let reason = model.batchStartBlockedReason {
            if startsSeparateSource {
                Label("Start Offload will start only \(separateSource).", systemImage: "checkmark.circle")
                    .typeFont(Typo.safety)
                    .foregroundStyle(.secondary)
            }
            if AppModel.isNextStepReason(reason) || reason.hasPrefix(AppModel.batchWaitingPrefix) {
                Label(reason, systemImage: "info.circle")
                    .typeFont(Typo.safety)
                    .foregroundStyle(.secondary)
            } else {
                HStack(spacing: 10) {
                    Label(reason, systemImage: "exclamationmark.triangle.fill")
                        .typeFont(Typo.safety)
                        .foregroundStyle(Semantics.warningText)
                    if reason == model.orphanRecoveryBlockedReason {
                        RecoveryCheckAgainButton()
                    }
                }
            }
        } else {
            Label(readyLine, systemImage: "checkmark.circle")
                .typeFont(Typo.safety)
                .foregroundStyle(.secondary)
        }
    }

    private var startsSeparateSource: Bool {
        model.stagedCardStartsBesideBatch && model.startBlockedReason == nil
    }

    private var separateSource: String {
        model.stagedRetryLabel.map { "the retry for \($0)" } ?? model.label
    }

    private var readyLine: String {
        let ready = staging.readyCount
        let held = staging.candidates.count - ready
        if startsSeparateSource {
            let batch = ready == 1 ? "1 ready batch card" : "\(ready) ready batch cards"
            return "Start Offload starts \(ready + 1) jobs, including \(separateSource) and \(batch)."
        }
        if held == 0 {
            return ready == 1 ? "Ready. Start Offload copies this card."
                              : "Ready. Start Offload copies \(ready == 2 ? "both" : "all \(ready)") cards."
        }
        let going = ready == 1 ? "the 1 ready card" : "the \(ready) ready cards"
        let staying = held == 1 ? "The other stays here." : "The other \(held) stay here."
        return "Start Offload copies \(going). \(staying)"
    }
}

private struct BatchBenchRow: View {
    @ObservedObject var candidate: BatchSourceCandidate

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: LooseSourceStaging.sourceLocationForDisplay(candidate.path).hasPrefix("/Volumes/") ? "sdcard.fill" : "folder.fill")
                .imageScale(.small)
                .foregroundStyle(Semantics.sourceText)
                .frame(width: 14)
            Text(name)
                .typeFont(.callout.weight(.medium))
                .lineLimit(1).truncationMode(.middle)
            if let ins = candidate.inspection {
                Text((ins.cameraName.map { "\($0): " } ?? "") + "\(fileCount(ins.files)), \(bytesString(ins.bytes))")
                    .typeFont(Typo.evidenceQuiet.monospacedDigit())
                    .foregroundStyle(Typo.factInk)
                    .lineLimit(1)
                    .layoutPriority(-1)
            }
            Spacer(minLength: 8)
            status
        }
        .accessibilityElement(children: .combine)
    }

    /// The card's own name, and the name it copies under when that differs
    /// ("NO NAME → NO NAME_2").
    private var name: String {
        let label = candidate.effectiveLabel
        guard candidate.status == .ready, !label.isEmpty, label != candidate.displayName else {
            return candidate.displayName
        }
        return "\(candidate.displayName) → \(label)"
    }

    @ViewBuilder
    private var status: some View {
        switch candidate.status {
        case .pending, .inspecting:
            HStack(spacing: 5) {
                ProgressView().controlSize(.mini)
                Text("Reading…")
            }
            .typeFont(Typo.evidence).foregroundStyle(.secondary)
        case .awaitingDestinations:
            Label("Waiting for destinations", systemImage: "hourglass")
                .typeFont(Typo.evidence).foregroundStyle(.secondary)
        case .ready:
            Label("Ready", systemImage: "checkmark.circle.fill")
                .typeFont(Typo.evidence).foregroundStyle(Semantics.successText)
        case .refused(let reason):
            Label(reason, systemImage: "xmark.octagon.fill")
                .typeFont(Typo.evidence).foregroundStyle(Semantics.dangerText)
                .lineLimit(2).multilineTextAlignment(.trailing)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: 300, alignment: .trailing)
        }
    }
}

/// Plain-language pieces shared by the bench and the batch card.
enum StartSummary {
    /// "SHUTTLE_A + SHUTTLE_B", or a count once the names stop fitting.
    @MainActor
    static func destinationNames(_ model: AppModel) -> String {
        let paths = model.destinationPaths
        guard paths.count <= 3 else { return destinationCount(paths.count) }
        return paths.map { destinationName($0, in: model) }.joined(separator: " + ")
    }

    @MainActor
    static func destinationName(_ path: String, in model: AppModel) -> String {
        if path.hasPrefix("/Volumes/") { return model.endpointDisplayName(path) }
        return folderName(path, among: model.destinationPaths)
    }

    /// Include as much of the parent path as is needed to tell two folders
    /// apart. This is purely lexical, including when the drive has gone.
    static func folderName(_ path: String, among paths: [String]) -> String {
        let parts = path.split(separator: "/")
        guard !parts.isEmpty else { return path }
        let peers = paths.filter { $0 != path }.map { $0.split(separator: "/") }
        for n in 1...parts.count {
            let suffix = parts.suffix(n)
            if !peers.contains(where: { $0.suffix(n).elementsEqual(suffix) }) {
                return suffix.joined(separator: "/")
            }
        }
        return path
    }

    static func destinationCount(_ n: Int) -> String {
        n == 1 ? "1 destination" : "\(n) destinations"
    }
}

struct EmptyFlowState: View {
    @EnvironmentObject var model: AppModel

    static let logo: NSImage? = {
        guard let url = Bundle.main.url(forResource: "logo", withExtension: "png") else { return nil }
        return NSImage(contentsOf: url)
    }()

    var body: some View {
        // What to do next, in one line. The rails say where things go and the
        // list below says what is plugged in, so numbered steps here repeated
        // both to someone who offloads ten cards a day.
        let staged = model.destinationPaths.count
        let blocked = model.launchBlockedReason
        VStack(alignment: .leading, spacing: 0) {
            Spacer(minLength: 16)
            if let logo = Self.logo {
                Image(nsImage: logo)
                    .resizable().interpolation(.high)
                    .scaledToFit().frame(height: 112)
                    .scaleEffect(x: -1)
                    // The artwork's own margins, so the wheels meet the road
                    // and the bumper meets the text edge.
                    .padding(.leading, -8)
                    .padding(.bottom, -27)
                    .accessibilityHidden(true)
            }
            Capsule().fill(.quaternary).frame(height: 6)
                .accessibilityHidden(true)
            Text(blocked == nil ? "Ready to offload" : "Can't offload yet")
                .typeFont(.system(.largeTitle, weight: .bold).width(.condensed))
                .padding(.top, 18)
                .accessibilityAddTraits(.isHeader)
            Text(blocked ?? (staged == 0
                 ? "Set a card as Source below, then each backup drive as Destination."
                 : "\(StartSummary.destinationCount(staged)) selected. Set a card as Source below."))
                .typeFont(.body)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 4)
            Button("Choose Source Folder…") { model.chooseFolder(as: "source") }
                .controlSize(.large)
                .help("Copy a folder. Select the entire card to check it for clearing.")
                .padding(.top, 16)
            Spacer(minLength: 16)
        }
        .frame(maxWidth: 460, alignment: .leading)
        .padding(.horizontal, 28)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - Receipts

/// Old news opens quiet (2026-08-26 facelift): journal history renders as
/// one line per prior job — verdict chip intact and truthful, full-bleed
/// treatment reserved for failures happening NOW. A receipt expands into the
/// complete JobCard (evidence, report, Retry — recovery is the
/// workflow, so it is one click away, per Kimi K3's review), and the strip
/// links to the full searchable history. Verdicts still render from
/// Job.verdict only; nothing here re-derives safety state.
/// The one visibility rule for the operator's Clear, shared by the receipt
/// strip and the arcade alarm row (codex verify F1: duplicated logic was a
/// shared failure mode). Clear records the IDs of the receipts on screen —
/// never a timestamp: a time watermark could permanently hide a FAILURE
/// CREATED AFTER the clear, because an interrupted job recovers under its
/// pre-clear startedDate, and a clock rollback does the same to live jobs.
/// An ID can only enter the set by being a visible receipt at press time,
/// so no future record can ever be pre-cleared. A deletion this is not:
/// every record stays in the journal and the History sheet.
enum ReceiptVisibility {
    static let clearedIDsKey = "receipts.clearedIDs"

    static func decode(_ raw: String) -> Set<String> {
        Set(raw.split(separator: ",").map(String.init))
    }

    static func encode(_ ids: Set<String>) -> String {
        ids.sorted().joined(separator: ",")
    }

    /// A later check can find new damage on a previously hidden receipt.
    /// Invalidate that dismissal without putting folder paths in defaults.
    static func dismissalID(_ job: Job) -> String {
        var id = job.id.uuidString
        if job.destinationWithdrawal?.ejected == false { id += ":withdrawn" }
        for date in job.custodyFailures.values.map(\.date).sorted() {
            // Journal dates round-trip at second precision.
            id += ":\(date.timeIntervalSince1970.rounded(.down))"
        }
        return id
    }

    static func isCleared(_ job: Job, ids: Set<String>) -> Bool {
        job.restoredFromJournal && ids.contains(dismissalID(job))
    }

    /// Used by Focus on Jobs, the three-receipt limit, and the arcade.
    static func isAlarm(_ job: Job) -> Bool {
        job.verdict == .failed || job.verdict == .unverified
            || job.verifiedNeedsAttention || job.hasCustodyFailure
            || (job.destinationAuthorityWithdrawn != nil
                && !job.destinationAuthorityWithdrawnByEjection)
    }

    /// Preserve date order and exempt alarms from the quiet-row limit. While
    /// a card copies, only the receipts that already cleared a card fold away.
    static func visible(_ ordered: [Job], focusJobs: Bool, working: Bool = false) -> [Job] {
        var remaining = focusJobs ? 0 : 3
        return ordered.filter { job in
            if isAlarm(job) { return true }
            if working, job.verdict == .safeToWipe, !job.destinationCheckPending { return false }
            guard remaining > 0 else { return false }
            remaining -= 1
            return true
        }
    }
}

/// Which live (this-session) job cards the column's Hide Finished may
/// hide. Stricter than the receipt rule on purpose: a failure happening now
/// keeps its full card (the facelift rule, and the arcade alarm row shows
/// live failures unconditionally). A settled verified job, a Fast-mode copy
/// with no failed file, or a stop the operator chose qualifies, with no
/// later damage finding. A SAFE whose copy
/// changed after the verdict stays; one whose backup drive was merely
/// ejected may go (Joshua, 2026-09-28).
enum LiveJobClearing {
    static func isClearable(_ job: Job) -> Bool {
        // A transfer the operator stopped is their own choice, not an alarm.
        if !job.restoredFromJournal, !job.isRunning, job.stoppedByOperator { return true }
        guard !job.restoredFromJournal, !job.isRunning, !job.destinationCheckPending,
              // A Fast-mode copy is the result the operator asked for; with
              // Fast mode on it is every result, so it clears too.
              job.verdict == .safeToWipe || job.verdict == .verifiedKeepCard
                  || (job.verdict == .unverified && job.filesFailed == 0),
              !job.hasCustodyFailure,
              job.laterVerification?.isClean ?? true else { return false }
        return job.destinationAuthorityWithdrawn == nil
            || job.destinationAuthorityWithdrawnByEjection
    }
}

/// The per-card Dismiss rule. Unlike Hide Finished it covers failures too:
/// the operator chose to put this one card away. A running job never hides,
/// and a dismissed card returns when its alarm state changes afterwards.
enum JobDismissal {
    /// Every damage finding by destination and date, plus any withdrawal:
    /// a second destination's damage after the dismissal changes the key.
    static func alarmKey(_ job: Job) -> String {
        let damage = job.custodyFailures.keys.sorted().map { root in
            "\(root)@\(job.custodyFailures[root]!.date.timeIntervalSince1970)"
        }
        return (damage + [job.destinationAuthorityWithdrawn ?? ""]).joined(separator: "|")
    }

    static func isHidden(_ job: Job, dismissedAs key: String?) -> Bool {
        guard let key, !job.isRunning else { return false }
        return alarmKey(job) == key
    }
}

struct ReceiptStrip: View {
    @EnvironmentObject var model: AppModel
    @AppStorage("focusJobs") private var focusJobs = false
    @AppStorage(ReceiptVisibility.clearedIDsKey) private var clearedIDsRaw = ""
    @State private var expandedIDs: Set<Job.ID> = []

    private var receipts: [Job] {
        let ids = ReceiptVisibility.decode(clearedIDsRaw)
        return model.jobs.filter {
            $0.restoredFromJournal && !$0.isRunning
                && !ReceiptVisibility.isCleared($0, ids: ids)
        }
        .sorted { receiptDate($0) > receiptDate($1) }
    }

    /// Same fallback chain the journal uses to bound history — except that
    /// an interrupted restore's finishedDate is the recovery stamp (relaunch
    /// time), not a real end, so those fall through to startedDate (facelift
    /// review: an old interrupted job must not sort above newer receipts).
    private func receiptDate(_ job: Job) -> Date {
        if job.restoredInterrupted {
            return job.startedDate ?? job.createdDate
        }
        return job.finishedDate ?? job.startedDate ?? job.createdDate
    }

    var body: some View {
        // While a card is copying the old good news folds away and leaves the
        // room to the job. Anything still unresolved stays on screen.
        let working = model.jobs.contains(where: \.isRunning)
        let shown = ReceiptVisibility.visible(receipts, focusJobs: focusJobs, working: working)
        if !shown.isEmpty || (working && !focusJobs && !receipts.isEmpty) {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    RailSectionHeader(title: "Previous offloads")
                    Spacer()
                    // "Hide", never "Clear": here clearing means erasing a card.
                    if !shown.isEmpty {
                        Button("Hide") {
                            // All of them, not just the visible cap, pruned to
                            // jobs that still exist so the set stays bounded.
                            // While a card copies some are folded away, so hide
                            // only what the operator can see.
                            let current = Set(model.jobs.map(ReceiptVisibility.dismissalID))
                            var ids = ReceiptVisibility.decode(clearedIDsRaw)
                                .intersection(current)
                            ids.formUnion((working ? shown : receipts).map(ReceiptVisibility.dismissalID))
                            clearedIDsRaw = ReceiptVisibility.encode(ids)
                            expandedIDs.removeAll()
                        }
                        .buttonStyle(.link).hoverHighlight()
                        .typeFont(.caption)
                        .help("Hide these receipts from the strip. Nothing is deleted; every record stays in History.")
                        .accessibilityLabel("Hide previous offloads; records remain in History")
                    }
                    // Counts what the History sheet actually lists — every
                    // job, not just the receipts (facelift review).
                    Button("History (\(model.jobs.count))") {
                        model.historyShown = true
                    }
                    .buttonStyle(.link).hoverHighlight()
                    .typeFont(.caption)
                    .help("Search, filter, and export the transfer log")
                }
                if expandedIDs.isEmpty && shown.count <= 6 {
                    VStack(alignment: .leading, spacing: 6) { rows(shown) }
                } else {
                    // History scrolls rather than shoving the live stage off
                    // screen: an expanded receipt is a full card, and two
                    // dozen collapsed rows consumed the whole column
                    // (desktop QA round 5, R5-02).
                    ScrollView {
                        // Every alarm stays in the list. Lay out only the rows near the viewport.
                        LazyVStack(alignment: .leading, spacing: 6) { rows(shown) }
                    }
                    .frame(maxHeight: expandedIDs.isEmpty ? 200 : 320)
                }
            }
            .padding(.horizontal, 14).padding(.vertical, 10)
            .overlay(alignment: .top) { Divider() }
        }
    }

    /// One receipt off the strip, by the same ID rule as Clear.
    private func hide(_ job: Job) {
        let current = Set(model.jobs.map(ReceiptVisibility.dismissalID))
        var ids = ReceiptVisibility.decode(clearedIDsRaw).intersection(current)
        ids.insert(ReceiptVisibility.dismissalID(job))
        clearedIDsRaw = ReceiptVisibility.encode(ids)
        expandedIDs.remove(job.id)
    }

    private func rows(_ shown: [Job]) -> some View {
        ForEach(shown) { job in
            ReceiptRow(job: job, expanded: expandedIDs.contains(job.id), toggle: {
                if expandedIDs.contains(job.id) {
                    expandedIDs.remove(job.id)
                } else {
                    expandedIDs.insert(job.id)
                }
            }, close: { hide(job) })
        }
    }
}

/// The small X that closes a finished card or an earlier receipt. Quiet
/// until hovered; never red, so it reads as a control, not a verdict.
struct CloseCardButton: View {
    let name: String
    let help: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "xmark")
                .imageScale(.small)
                .frame(width: 18, height: 18)
                .contentShape(Rectangle())
        }
        .buttonStyle(HoverHighlightButtonStyle())
        .foregroundStyle(.secondary)
        .help(help)
        .accessibilityLabel("Close \(name)")
    }
}

/// Percent and time left on the left, large, because those two are read from
/// across the cart. The counts stack on the right, or drop underneath when the
/// card is narrow, so no phrase breaks in the middle.
struct ProgressStatsRow<Lead: View, ETA: View, Pct: View>: View {
    @ViewBuilder let lead: () -> Lead
    @ViewBuilder let eta: () -> ETA
    @ViewBuilder let pct: () -> Pct

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                headline
                Spacer(minLength: 12)
                VStack(alignment: .trailing, spacing: 1) { lead() }
                    .modifier(Counts())
            }
            .lineLimit(1)
            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline, spacing: 10) { headline }
                VStack(alignment: .leading, spacing: 1) { lead() }
                    .modifier(Counts())
            }
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder private var headline: some View {
        pct().typeFont(Typo.readout)
        eta().typeFont(Typo.safetyBody.monospacedDigit()).foregroundStyle(.secondary)
    }

    private struct Counts: ViewModifier {
        func body(content: Content) -> some View {
            content.typeFont(Typo.evidenceQuiet.monospacedDigit()).foregroundStyle(Typo.factInk)
        }
    }
}

struct ReceiptRow: View {
    @ObservedObject var job: Job
    let expanded: Bool
    let toggle: () -> Void
    let close: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
          HStack(spacing: 4) {
            Button(action: toggle) {
                // The counts drop first at narrow widths so the card name and
                // the verdict stay readable.
                ViewThatFits(in: .horizontal) {
                    rowContent(showCounts: true)
                    rowContent(showCounts: false)
                    // Large text: the date goes next, then the verdict takes
                    // its own line. The name never shrinks to a blank strip.
                    rowContent(showCounts: false, showDate: false)
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 10) {
                            disclosure
                            RollTape(name: job.label, size: .small)
                            Spacer(minLength: 0)
                        }
                        HStack(spacing: 10) {
                            laterWarning
                            VerdictBadge(job: job, liveClearanceNote: nil, receipt: true)
                        }
                    }
                }
                .help(dateText)
                .contentShape(Rectangle())
            }
            .buttonStyle(HoverHighlightButtonStyle())
            .accessibilityLabel("\(job.label), \(dateText), \(VerdictBadge(job: job, liveClearanceNote: nil).line)"
                + (job.laterVerification.map { ", \($0.line)" } ?? "")
                + ", \(expanded ? "expanded" : "collapsed")")
            .accessibilityHint(expanded ? "Collapses this prior job"
                                        : "Expands this prior job's full card")
            CloseCardButton(name: job.label, help: "Hide this from the list. It stays in History.", action: close)
          }
            if expanded {
                JobCard(job: job)
            }
        }
    }

    @ViewBuilder
    private func rowContent(showCounts: Bool, showDate: Bool = true) -> some View {
        HStack(spacing: 10) {
            disclosure
            if showDate {
                Text(dateText)
                    .typeFont(Typo.evidenceQuiet.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(1).fixedSize()
            }
            RollTape(name: job.label, size: .small)
                .layoutPriority(1)
            if showCounts {
                Text("\(fileCount(job.filesCopied + job.filesSkipped)), \(bytesString(job.bytesTotal))")
                    .typeFont(Typo.evidenceQuiet.monospacedDigit())
                    .foregroundStyle(Typo.factInk)
                    .lineLimit(1).fixedSize()
            }
            Spacer(minLength: 0)
            laterWarning
            VerdictBadge(job: job, liveClearanceNote: nil, receipt: true)
                .lineLimit(1).fixedSize()
                .layoutPriority(2)
        }
    }

    private var disclosure: some View {
        Image(systemName: "chevron.right")
            .imageScale(.small)
            .foregroundStyle(.tertiary)
            .rotationEffect(.degrees(expanded ? 90 : 0))
    }

    @ViewBuilder private var laterWarning: some View {
        if let later = job.laterVerification, !later.isClean {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(Semantics.dangerText)
                .help(later.line)
        }
    }

    private var dateText: String {
        // Interrupted restores: finishedDate is the recovery stamp, not a
        // real end — show when the job actually ran.
        let d = job.restoredInterrupted
            ? (job.startedDate ?? job.createdDate)
            : (job.finishedDate ?? job.startedDate ?? job.createdDate)
        return receiptDateString(d)
    }
}

// MARK: - Bench

/// The staging bench: card header, continuation banner, card-name field
/// (the continuation key), planned lanes, blocked-reason footer. Collapses
/// to a strip once its job starts — the lanes need the vertical space.
struct BenchCard: View {
    @EnvironmentObject var model: AppModel
    /// The operator asked for the full bench instead of the one-click
    /// continuation — per card, reset when the source changes.
    @State private var proposalDismissed = false
    @AppStorage(Pref.simpleView) private var simpleView = true

    var body: some View {
        Group {
            // A blocked start must stay legible — never collapse it. The one
            // exception: "this source already has a running transfer" is the
            // NORMAL state right after Start (it is why the bench collapsed),
            // not a problem the operator needs to read.
            if model.benchCollapsed,
               model.startBlockedReason != nil,
               !model.startBlockedByRunningTransferOnly {
                expanded.stagePanel()
            } else if model.benchCollapsed {
                collapsed
            } else {
                expanded.stagePanel()
            }
        }
        .onChange(of: model.sourcePath) { _, _ in proposalDismissed = false }
    }

    /// Card glyph for a card, folder glyph for a folder or a picked file set.
    private var sourceGlyph: String {
        let origin = model.sourcePath.map(LooseSourceStaging.sourceLocationForDisplay) ?? ""
        return origin.hasPrefix("/Volumes/") ? "sdcard" : "folder"
    }

    private var collapsed: some View {
        Button {
            model.benchCollapsed = false
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "chevron.right").imageScale(.small)
                let sourceName = model.sourcePath.map(model.endpointDisplayName) ?? ""
                Text("Setup for \(model.label.isEmpty ? sourceName : model.label), ^[\(model.destinationPaths.count) destination](inflect: true)")
                    .lineLimit(1).truncationMode(.middle)
                Spacer()
            }
            .typeFont(Typo.safetyBody)
            .foregroundStyle(.secondary)
            .padding(.vertical, 2)
            .contentShape(Rectangle())
        }
        .buttonStyle(HoverHighlightButtonStyle())
    }

    /// The app makes the first move (2026-08-26 facelift, the DESIGN doc's
    /// "one click or zero clicks" promise made visible): a KNOWN card whose
    /// previous drives are mounted gets one sentence and one button instead
    /// of the staging machinery. Continue runs the ordinary assignment and
    /// start gates; "Set Up Manually…" is the standing escape hatch into the
    /// full bench. Every fact on the banner is an engine fact — card
    /// registry, inspect result, mounted-volume snapshot — never inference.
    @ViewBuilder
    private var expanded: some View {
        if !proposalDismissed, let proposal = model.continuationProposal {
            proposalBanner(proposal)
        } else {
            benchForm
        }
    }

    private func proposalBanner(_ proposal: AppModel.ContinuationProposal) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        RollTape(name: model.label)
                        Text("Seen \(model.inspection?.mounts ?? 0)× before")
                            .typeFont(.headline)
                    }
                    Text(proposalSummary(proposal))
                        .typeFont(Typo.safetyBody)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }
            if proposal.unreachablePriors > 0 {
                // Stated, never silently dropped: the proposal stages fewer
                // copies than this card has had before. "Location", not
                // "drive": an off-volume folder prior is skipped too, and it
                // was never "unmounted" (facelift review). The wording must be
                // true for both an unmounted drive and a folder on this Mac.
                Label("^[\(proposal.unreachablePriors) earlier location](inflect: true) for this card \(proposal.unreachablePriors == 1 ? "isn't" : "aren't") on a connected drive, so Continue won't stage \(proposal.unreachablePriors == 1 ? "it" : "them"). Add \(proposal.unreachablePriors == 1 ? "it" : "them") by hand if you want \(proposal.unreachablePriors == 1 ? "that copy" : "those copies").",
                      systemImage: "exclamationmark.triangle.fill")
                    .typeFont(Typo.safety)
                    .foregroundStyle(Semantics.warningText)
            }
            HStack(spacing: 10) {
                Button("Continue \(model.label)") {
                    model.anchoringSetupRefusal(at: .continueCard) { model.continueKnownCard() }
                }
                .buttonStyle(BrandProminentButtonStyle())
                .help("Stage this card's previous drives and start. The same checks as a manual Start run first.")
                Button("Set Up Manually…") { proposalDismissed = true }
                    .buttonStyle(.bordered)
                    .help("Open the full bench to pick drives, folders, and the card name yourself.")
                Spacer()
            }
            SetupRefusalLine(place: .continueCard)
            // The Continue-specific reason (for example a missing card folder)
            // stays visible after the banner moves on; shown once only.
            if let refusal = model.continuationRefusal,
               refusal != model.setupRefusal(at: .continueCard) {
                Label(refusal, systemImage: "exclamationmark.triangle.fill")
                    .typeFont(Typo.safety)
                    .foregroundStyle(Semantics.warningText)
            }
        }
        .padding(14)
    }

    private func proposalSummary(_ proposal: AppModel.ContinuationProposal) -> String {
        var parts: [String] = []
        if let ins = model.inspection {
            parts.append("\(fileCount(ins.files)), \(bytesString(ins.bytes))")
        }
        let names = proposal.anchors.map { path in
            path.hasPrefix("/Volumes/") ? model.endpointDisplayName(path)
                : StartSummary.folderName(path, among: proposal.anchors)
        }.joined(separator: " + ")
        parts.append("to \(names), into its existing card folder")
        return parts.joined(separator: " ")
    }

    private var benchForm: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 10) {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 10) {
                        // The continuation key, so its label stays laid out at
                        // the 940pt window and only the tape flexes.
                        Text("Card name")
                            .typeFont(.callout)
                            .foregroundStyle(.secondary)
                            .fixedSize()
                            .accessibilityHidden(true)
                        // Writes go through operatorEditedLabel so a card read that
                        // lands after typing keeps the typed name (Joshua, 2026-09-28).
                        // The title is what VoiceOver reads; CARD_A is only the hint.
                        RollTapeField(title: "Card name", prompt: "CARD_A", text: Binding(
                            get: { model.label },
                            set: { model.operatorEditedLabel($0) }))
                            .frame(minWidth: 130, idealWidth: 240, maxWidth: 240)
                            .help("Click to rename. This is the folder name on every destination.")
                            .accessibilityHint("Folder name on every destination. Used to find this card's earlier copies.")
                        if !simpleView {
                            Text("folder name for top-ups")
                                .typeFont(Typo.hint)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .fixedSize()
                        }
                    }
                    HStack(spacing: 6) {
                        Image(systemName: sourceGlyph).foregroundStyle(Semantics.sourceText)
                        Text(sourceFacts)
                            .lineLimit(1).truncationMode(.middle)
                    }
                    .typeFont(Typo.safetyBody)
                    .foregroundStyle(.secondary)
                    .help(model.sourcePath.map(LooseSourceStaging.sourceLocationForDisplay) ?? "")
                }
                Spacer()
                if model.jobs.contains(where: { $0.isRunning }) {
                    Button {
                        model.benchCollapsed = true
                    } label: { Image(systemName: "chevron.up").imageScale(.small).frame(width: 18, height: 18).contentShape(Rectangle()) }
                        .buttonStyle(HoverHighlightButtonStyle())
                        .foregroundStyle(.secondary)
                        .help("Collapse the bench")
                        .accessibilityLabel("Collapse the bench")
                }
            }
            if let ins = model.inspection {
                ForEach(ins.notes, id: \.self) { note in
                    Text(note)
                        .typeFont(.caption)
                        .foregroundStyle(Semantics.warningText)
                }
                if ins.known {
                    // No TopUpPourView here: it rendered a green "previously
                    // verified" stratum from a fraction the engine never
                    // attested (agy feature-round audit, CRITICAL 1). The
                    // banner text carries the continuation fact; verified
                    // quantities appear only in lanes, from engine events.
                    // Say continuing only when a staged lane really is the
                    // card's earlier folder; otherwise Start makes a new
                    // full copy, and the operator should know (warn only).
                    let continues = model.stagedLanesContinueCard
                    if continues == false {
                        Label("Seen \(ins.mounts)× before, but no staged drive holds its earlier card folder. Start makes a new full copy.",
                              systemImage: "exclamationmark.triangle.fill")
                            .typeFont(Typo.safety)
                            .foregroundStyle(Semantics.warningText)
                            .fixedSize(horizontal: false, vertical: true)
                            .help(ins.previousDestinations.joined(separator: "\n"))
                    } else {
                        HStack(spacing: 8) {
                            Label(continues == true
                                  ? "Seen \(ins.mounts)× before. Continuing into its existing card folder."
                                  : model.destinationPaths.isEmpty
                                  ? "Seen \(ins.mounts)× before. Stage the drive it was copied to before and it continues into its card folder."
                                  : "Seen \(ins.mounts)× before.",
                                  systemImage: "arrow.triangle.2.circlepath")
                                .typeFont(.callout.weight(.medium))
                            Spacer()
                        }
                        .foregroundStyle(Semantics.sourceText)
                    }
                } else if !simpleView {
                    Label("New card", systemImage: "sparkles")
                        .typeFont(.caption).foregroundStyle(.secondary)
                }
            }
            if let retry = model.stagedRetryLabel {
                VStack(alignment: .leading, spacing: 6) {
                Label("Retry staged from \(retry). Press Start when ready.",
                      systemImage: "arrow.clockwise.circle")
                    .typeFont(Typo.safety)
                    .foregroundStyle(Semantics.warningText)
                    .padding(.horizontal, 10).padding(.vertical, 6)
                    .background(Semantics.warning.opacity(Semantics.wash), in: .rect(cornerRadius: 8))
                Toggle("Use current verification and report settings", isOn: $model.retryUsesCurrentSettings)
                    .typeFont(Typo.safetyBody)
                Text(model.retryUsesCurrentSettings ? "Current settings apply. Original destination folders stay the same." : "Saved job settings override Settings for this retry.")
                    .typeFont(Typo.evidenceQuiet).foregroundStyle(.secondary)
                Text(model.retrySettingsSummary).typeFont(Typo.safetyBody)
                }
            } else if let note = model.retryClearedNote {
                Label(note, systemImage: "arrow.uturn.backward.circle")
                    .typeFont(Typo.safety)
                    .foregroundStyle(Semantics.warningText)
            }
            PlannedLaneGroup()
            if let reason = model.startBlockedReason {
                startBlockedFooter(reason)
            } else if let refusal = model.postGateStartRefusal {
                // Refused after the gate: say so instead of Ready.
                startBlockedFooter(refusal)
            } else if !model.startRunsBatch {
                // The footer named every reason Start would refuse and went
                // silent once nothing was wrong; now it says so. With a
                // batch staged, the batch card speaks for Start.
                let locked = !model.readOnlyDestinationPaths.isEmpty || model.stagedSpaceWarning != nil
                Label(readyLine, systemImage: locked ? "exclamationmark.triangle.fill" : "checkmark.circle")
                    .typeFont(Typo.safety)
                    .foregroundStyle(locked ? Semantics.warningText : Typo.factInk)
            }
        }
        .padding(14)
    }

    /// "3 files, 951.4 MB from QA_A014". The camera format leads when the
    /// card has one; "Generic data" told the operator nothing.
    private var sourceFacts: String {
        if model.inspecting { return "Reading card…" }
        guard let src = model.sourcePath else { return "" }
        let origin = LooseSourceStaging.sourceLocationForDisplay(src)
        let place = origin.hasPrefix("/Volumes/") && volumeRelativePath(origin) == model.endpointDisplayName(src)
            ? model.endpointDisplayName(src) : origin
        guard let ins = model.inspection else { return model.endpointDisplayName(src) }
        let what = "\(fileCount(ins.files)), \(bytesString(ins.bytes))"
        let lead = ins.cameraName.map { "\($0): \(what)" } ?? what
        return place.isEmpty ? lead : "\(lead) from \(place)"
    }

    private var readyLine: String {
        // Start stays open, but "Ready" over a drive that cannot be written
        // sent people into the same failure twice.
        let locked = model.readOnlyDestinationPaths
        if !locked.isEmpty {
            return locked.map(model.endpointDisplayName).joined(separator: ", ")
                + (locked.count == 1 ? " is" : " are") + " read-only, so the copy will fail there."
        }
        if let warning = model.stagedSpaceWarning { return warning }
        let to = StartSummary.destinationCount(model.destinationPaths.count)
        if let bytes = model.inspection?.bytes, bytes > 0 {
            return "Ready. Start Offload copies \(bytesString(bytes)) to \(to)."
        }
        return "Ready. Start Offload copies this card to \(to)."
    }

    /// Ordinary next steps ("Add at least one destination." right after a
    /// card lands, "Reading card…") read as instructions, not alarms; only a
    /// real problem keeps the warning color (Joshua, 2026-09-28).
    @ViewBuilder
    private func startBlockedFooter(_ reason: String) -> some View {
        if AppModel.isNextStepReason(reason) {
            Label(reason, systemImage: "info.circle")
                .typeFont(Typo.safety)
                .foregroundStyle(.secondary)
        } else {
            HStack(spacing: 10) {
                Label(reason, systemImage: "exclamationmark.triangle.fill")
                    .typeFont(Typo.safety)
                    .foregroundStyle(Semantics.warningText)
                if reason == AppModel.sourceChangedReason {
                    // Same assignment path as staging the card again: a new
                    // session, a fresh read, and the typed name kept.
                    Button("Re-read Card") { model.rereadStagedSource() }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .help("Read the card again so Start can run on what is on it now")
                }
                if reason == model.orphanRecoveryBlockedReason {
                    RecoveryCheckAgainButton()
                }
            }
        }
    }

}

/// Re-runs the launch-time check for copies left running when Dumptruck
/// closed, shown beside each place Start says it is blocked on one.
private struct RecoveryCheckAgainButton: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        Button("Check Again") { model.retryOrphanRecovery() }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .help(model.orphanRecoveryError ?? "Check again for copies left running")
    }
}

/// The staged plan, one line per destination: the card folder Start will make
/// and the free space there. No bar, because nothing has moved yet; bars belong
/// to real jobs. Bench lines track the LIVE staged destinations; job lanes track
/// the frozen LaunchPlan.
struct PlannedLaneGroup: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        if !model.destinationPaths.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(model.destinationPaths, id: \.self) { path in
                    let rendered = model.effectiveDestinations([path], forSource: model.sourcePath).first ?? path
                    let cardFolder = model.label.isEmpty ? rendered
                        : (rendered as NSString).appendingPathComponent(model.label)
                    // model.volumes is the 30s-refreshed snapshot — no
                    // statfs in body (Ox review, F3: a wedged mount would
                    // block the MAIN thread mid-render).
                    let cap = model.stagedCapacity(path)
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Image(systemName: "externaldrive")
                            .foregroundStyle(Semantics.destinationText)
                        // Middle, not head: head truncation ate the
                        // volume name ("…LE_2/Raws/A001"), which is the
                        // one part that tells two shuttles apart.
                        Text("To").typeFont(.caption).foregroundStyle(.secondary)
                            .help("Start checks the folder name. If another card already uses it, Dumptruck adds a number.")
                        Text(volumeRelativePath(cardFolder))
                            .typeFont(Typo.safetyBody)
                            .lineLimit(1).truncationMode(.middle)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Group {
                            if let cap {
                                // Words and a glyph, not only colour, when the
                                // drive has less free than the card holds.
                                HStack(spacing: 4) {
                                    if shortfall(cap) {
                                        Image(systemName: "exclamationmark.triangle.fill")
                                            .imageScale(.small)
                                    }
                                    Text(shortfall(cap)
                                         ? "\(bytesString(cap.free)) free, full card is \(bytesString(model.inspection?.bytes ?? 0))"
                                         : "\(bytesString(cap.free)) free")
                                }
                                .lineLimit(1).fixedSize()
                                .typeFont(shortfall(cap)
                                      ? Typo.safety.monospacedDigit()
                                      : Typo.evidenceQuiet.monospacedDigit())
                                .foregroundStyle(shortfall(cap)
                                    ? AnyShapeStyle(Semantics.warningText)
                                    : AnyShapeStyle(.secondary))
                                .help(shortfall(cap)
                                      ? "Free space is below the card's full size. A top-up may need much less, and Dumptruck checks the exact bytes still to copy when you start."
                                      : "")
                            }
                        }
                    }
                }
            }
        }
    }

    private func shortfall(_ cap: (free: Int64, total: Int64)) -> Bool {
        guard let bytes = model.inspection?.bytes, bytes > 0 else { return false }
        return cap.free < bytes
    }
}

// MARK: - Job cards

struct JobCard: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject var job: Job
    @State private var evidenceSheetShown = false
    @State private var quickLookURL: URL?

    var body: some View {
        Group {
            if job.isRunning {
                card
            } else {
                card.contextMenu { receiptActions }
            }
        }
        .sheet(isPresented: $evidenceSheetShown) {
            JobEvidenceView(job: job)
        }
        .quickLookPreview($quickLookURL)
    }

    private var card: some View {
        VStack(alignment: .leading, spacing: 10) {
            JobHeaderBand(job: job)
            // A finished job's drives sit above its counts and buttons.
            if job.isRunning { FlowLaneGroup(job: job) }
            messagesBlock
        }
        .padding(14)
        // The badge is the one voice for the verdict. The card itself carries
        // no colour, so a stack of finished cards stays quiet and a failure's
        // filled red badge is the only red on the page.
        .stagePanel()
    }

    /// Right-click receipt actions. Handing a card back is a paperwork moment:
    /// the report, its path (for a delivery note), and the card label.
    @ViewBuilder
    private var receiptActions: some View {
        if !job.recordedNothing {
            Button {
                evidenceSheetShown = true
            } label: {
                Label("View Checksums", systemImage: "doc.text.magnifyingglass")
            }
        }

        let reports = JobEvidenceParser.validatedReportPaths(for: job) ?? []
        if !reports.isEmpty {
            ForEach(reports, id: \.self) { report in
                let ext = (report as NSString).pathExtension.uppercased()
                let name = ext.isEmpty ? "Report" : "\(ext) Report"
                Button("Open \(name)") {
                    model.withExistingEvidence(job.id, [report], noun: name) {
                        FinderEvidenceActions.openFileOrFolder($0)
                    }
                }
                Button("Quick Look \(name)") {
                    model.withExistingEvidence(job.id, [report], noun: name) {
                        quickLookURL = URL(fileURLWithPath: $0)
                    }
                }
                Button("Reveal \(name) in Finder") {
                    model.withExistingEvidence(job.id, [report], noun: name) {
                        FinderEvidenceActions.revealInFinder($0)
                    }
                }
            }
            if let primary = job.reportPath {
                Button("Copy Report Path") { FinderEvidenceActions.copyToPasteboard(primary) }
            }
        }

        let manifests = JobEvidenceParser.validatedManifestPaths(for: job) ?? []
        if !manifests.isEmpty {
            ForEach(manifests, id: \.self) { manifest in
                let filename = (manifest as NSString).lastPathComponent
                Button("Quick Look Manifest (\(filename))") {
                    model.withExistingEvidence(job.id, [manifest], noun: "Manifest") {
                        quickLookURL = URL(fileURLWithPath: $0)
                    }
                }
                Button("Reveal Manifest in Finder (\(filename))") {
                    model.withExistingEvidence(job.id, [manifest], noun: "Manifest") {
                        FinderEvidenceActions.revealInFinder($0)
                    }
                }
            }
        }

        let dests = job.destinations.isEmpty ? job.laneRoots : job.destinations
        ForEach(dests, id: \.self) { dest in
            let name = (dest as NSString).lastPathComponent
            Button("Reveal '\(name)' in Finder") {
                model.withExistingEvidence(job.id, [dest], noun: "Folder") {
                    FinderEvidenceActions.revealInFinder($0)
                }
            }
            Button("Open '\(name)'") {
                model.withExistingEvidence(job.id, [dest], noun: "Folder") {
                    FinderEvidenceActions.openFileOrFolder($0)
                }
            }
        }

        Divider()
        Button("Copy Card Name") { FinderEvidenceActions.copyToPasteboard(job.label) }
        if !job.restoredFromJournal {
            Button("Dismiss Card") { model.dismissJob(job) }
        }
    }

    private func copyToPasteboard(_ s: String) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(s, forType: .string)
    }

    private var messagesBlock: some View {
        JobMessagesView(job: job)
    }

}

private struct JobMessagesView: View {
    @ObservedObject var job: Job
    @AppStorage(Pref.simpleView) private var simpleView = true
    @State private var page = 0
    @State private var exporting = false
    @State private var exportError: String?

    var body: some View {
        // Warnings alone stay one quiet grey line, because some still matter
        // (a report that failed, a skipped file). Errors always show, in red.
        // A stopped job's one message is already on the card face; a red
        // "1 error" under it read as a second problem.
        if !job.messages.isEmpty, !(job.stoppedByOperator && job.messages.count == 1) {
            DisclosureGroup {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        // One page needs no pager; Export below still covers everything.
                        if job.messages.count > Job.messagePageSize {
                            Button("Previous Messages") { page = max(0, page - 1) }
                                .disabled(page == 0)
                            Text("Page \(page + 1) of \(max(1, (job.messages.count + Job.messagePageSize - 1) / Job.messagePageSize))")
                                .monospacedDigit()
                            Button("Next Messages") { page += 1 }
                                .disabled((page + 1) * Job.messagePageSize >= job.messages.count)
                        }
                        Spacer()
                        Button(exporting ? "Exporting…" : "Export All Messages…", action: exportMessages)
                            .disabled(exporting)
                    }
                    .typeFont(.caption)
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 4) {
                            ForEach(job.messagePage(page)) { message in
                                Label(String(message.text.prefix(4096)) + (message.text.count > 4096 ? "… [full text in export]" : ""),
                                      systemImage: message.severity == .error ? "exclamationmark.octagon.fill" : "exclamationmark.triangle.fill")
                                    .typeFont(Typo.evidenceQuiet)
                                    .foregroundStyle(message.severity == .error ? Semantics.dangerText : Semantics.warningText)
                                    .textSelection(.enabled)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .id(page)
                    .frame(maxHeight: 180)
                    if let exportError { Text(exportError).typeFont(Typo.safety).foregroundStyle(Semantics.dangerText) }
                }
            } label: {
                Text(simpleView && job.errorCount == 0
                     ? "\(job.warningCount) \(job.warningCount == 1 ? "note" : "notes")"
                     : "\(job.errorCount) \(job.errorCount == 1 ? "error" : "errors"), "
                       + "\(job.warningCount) \(job.warningCount == 1 ? "warning" : "warnings")")
                    .typeFont(Typo.safety.monospacedDigit())
                    .foregroundStyle(job.errorCount > 0 ? AnyShapeStyle(Semantics.dangerText)
                                                        : AnyShapeStyle(.secondary))
            }
        }
    }

    private func exportMessages() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "Dumptruck messages.txt"
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            exporting = true
            let messages = job.messages
            // The panel asked about replacing only a file that was there.
            let replace = FileManager.default.fileExists(atPath: url.path)
            Task {
                exportError = await JobMessage.export(messages, to: url, overwrite: replace)
                exporting = false
            }
        }
    }
}

/// The header band: label + single verdict badge, then the phase-honest
/// progress block (copy bar / re-read bar / indeterminate sealing),
/// speedometer + sparkline + windowed ETA, or the done-state summary with
/// its proof line, wipe blockers, elapsed time, report and earned-eject
/// controls. Error/warning counts live in the messagesBlock label on the
/// card face — once, not twice (2026-08-26 facelift).
struct JobHeaderBand: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.openWindow) private var openWindow
    @ObservedObject var job: Job
    @State private var stopConfirmation = false
    @State private var evidenceSheetShown = false
    @State private var quickLookURL: URL?
    /// This card's Eject Source button, so its refusal shows here.
    @State private var receiptEjectControl = UUID()
    @Environment(\.textFactor) private var textFactor
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage(Pref.verifyMode) private var verifyMode = "full"
    @AppStorage(Pref.simpleView) private var simpleView = true

    /// Drives the rolling-digit readouts. nil under Reduce Motion.
    private var digitAnimation: Animation? {
        reduceMotion ? nil : .snappy(duration: 0.25)
    }

    /// A real close button on every finished card (Joshua, 2026-11-03: the
    /// X's on a failed card looked clickable and weren't). Earlier receipts
    /// close from their own row.
    @ViewBuilder private var closeButton: some View {
        if !job.isRunning, !job.restoredFromJournal {
            CloseCardButton(name: job.label, help: "Hide this card. It stays in History.") {
                model.dismissJob(job)
            }
        }
    }

    var body: some View {
        let liveNote = model.liveClearanceNote(for: job)
        VStack(alignment: .leading, spacing: 8) {
            // Card labels are names, not identifiers — system face
            // (2026-08-26 facelift: mono is reserved for paths, hashes,
            // and byte counts). No error chip here: the counts stay on
            // the card face via the always-visible messagesBlock label
            // (Kimi K3's visibility requirement holds), and the header
            // stating them twice was half of "busy".
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    RollTape(name: job.label)
                    Spacer()
                    VerdictBadge(job: job, liveClearanceNote: liveNote)
                        .layoutPriority(1)
                    closeButton
                }
                .lineLimit(1)
                // Both do not fit: the verdict drops under the name.
                VStack(alignment: .leading, spacing: 6) {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        RollTape(name: job.label)
                        Spacer()
                        closeButton
                    }
                    VerdictBadge(job: job, liveClearanceNote: liveNote)
                }
            }
            if let warning = job.emptyClipWarning {
                Label(warning, systemImage: "exclamationmark.triangle.fill")
                    .typeFont(Typo.safety).foregroundStyle(Semantics.warningText)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if job.hasCustodyFailure {
                Label("A later check found a damaged copy. Keep the card.\n"
                      + job.custodyFailures.keys.sorted()
                          .map { path -> String in
                              // Mirrored folders share one name on every
                              // drive, so the drive is what tells them apart.
                              let parts = (path as NSString).pathComponents
                              let name = (path as NSString).lastPathComponent
                              if parts.count > 3, parts[1] == "Volumes" { return "\(name) on \(parts[2])" }
                              return name
                          }.joined(separator: ", "),
                      systemImage: "xmark.octagon.fill")
                    .typeFont(Typo.safety).foregroundStyle(Semantics.dangerText)
                Text("The verdict above records the earlier offload.").typeFont(Typo.safetyBody)
            }
            if let drive = job.ejectedDestinationName {
                // A backup drive ejected after SAFE is routine at wrap: the
                // copies are fine as far as anyone knows, they are just no
                // longer watched. Amber and plain, not the red damage line
                // below (Joshua, 2026-09-28). Authority is withdrawn the same.
                let line = "\(drive) was ejected, so its copy is no longer watched. "
                    + "Verify again before clearing the card."
                Label(line, systemImage: "eject.circle.fill")
                    .typeFont(Typo.safety).foregroundStyle(Semantics.warningText)
                    .accessibilityLabel(line)
            } else if let reason = job.destinationAuthorityWithdrawn {
                // The withdrawal sits under the badge it qualifies, always
                // visible: a green SAFE headline with the reason hidden in a
                // collapsed warning list misled the operator (desktop QA
                // round 5, R5-01).
                Label("Clearing is no longer safe. Keep the card. " + reason,
                      systemImage: "xmark.octagon.fill")
                    .typeFont(Typo.safety).foregroundStyle(Semantics.dangerText)
                    .accessibilityLabel("Clearing is no longer safe: \(reason)")
                Text(reason.hasPrefix(Job.readErrorPrefix)
                     ? "The verdict above is out of date. Offload the card again under a new name before clearing it."
                     : "The verdict above is out of date. Verify the copies again before clearing the card.")
                    .typeFont(Typo.safetyBody)
            }
            if let later = job.laterVerification {
                // The newest fact about the copy sits right under the verdict
                // it qualifies: a later check that found damage must never be
                // invisible behind an earlier green result.
                Label(later.line, systemImage: later.isClean
                      ? "checkmark.seal" : "exclamationmark.triangle.fill")
                    .typeFont(Typo.safety)
                    .foregroundStyle(later.isClean ? Semantics.successText : Semantics.dangerText)
                    .accessibilityLabel(later.line)
            }
            if job.isRunning {
                runningBody
            } else {
                finishedBody(liveNote: liveNote)
            }
        }
        // Phase swaps snap. Each phase has a different layout in the same
        // spot, so a cross-fade printed one headline over the next ("Checking
        // copies" under "Making report"). The badge keeps its own settle.
        .sheet(isPresented: $evidenceSheetShown) {
            JobEvidenceView(job: job)
        }
        .quickLookPreview($quickLookURL)
    }

    @ViewBuilder
    private var runningBody: some View {
        if job.phase == .copying {
            // No milestone ticks here: this bar measures SOURCE bytes read
            // into the pipeline, and lit milestones would imply verified
            // completion the lanes have not shown (agy audit, MEDIUM 7).
            // Amber = copying; the verify re-read below keeps indigo, and the
            // truck sits that one out: it is a safety phase, not a haul.
            if job.onlyCheckingCopies {
                // The haul is over. A full amber road with the truck parked at
                // the far end read as finished while the drives had checked
                // 9% (Astra GUI review, 2026-12-22).
                PhaseBar(fraction: job.slowestReadBackFraction, tint: Semantics.running,
                         accessibilityName: "Checking progress, \(job.label)")
                    .opacity(job.isPaused ? 0.45 : 1)
            } else {
                HaulRoad(fraction: job.fraction,
                         speed: job.isPaused ? 0 : min(1, job.currentSpeed / 400_000_000),
                         accessibilityName: "Copy progress, \(job.label)",
                         paused: job.isPaused)
                    .opacity(job.isPaused ? 0.45 : 1)
            }
            ProgressStatsRow {
                // No rolling digits on any copy counter: at copy speed a
                // roll never finishes, and screenshots caught "5_ / 129" and
                // "4_%" mid-roll beside 57 verified files and 45% of bytes
                // (Codex GUI review of 0.5.10).
                if job.onlyCheckingCopies {
                    Text(Job.checkingCopiesLine(failed: job.filesFailed))
                } else {
                    Text(Job.copyFilesLine(copied: job.filesCopied, alreadyOffloaded: job.filesSkipped,
                                           total: job.filesTotal))
                    // No rolling digits on the copy counter: the engine reports
                    // per 4 MiB chunk, hundreds of updates/sec on fast media —
                    // a 250ms roll would never complete (codex review). The
                    // once-per-second re-read counter below does roll.
                    Text("\(bytesString(job.displayedBytesDone)) of \(bytesString(job.bytesTotal))")
                }
            } eta: {
                // No ETA while paused: nothing is moving toward it.
                if !job.isPaused, let secs = copyETASeconds {
                    ETAReadout(secondsRemaining: secs)
                        .id(job.phase)
                }
            } pct: {
                if job.onlyCheckingCopies {
                    // "0 of 1 file done, 100%" read as stuck while both
                    // drives read a long clip back.
                    Text("Checking copies")
                } else {
                    // "copied" because the checks trail the copy: a bare
                    // 100% looked finished with most bytes still unchecked.
                    Text("\(Int(job.fraction * 100))%")
                        + Text(" copied").font(TypeFont.title3.weight(.semibold).font(factor: textFactor))
                }
            }
            if showsSpeedRow { speedometerRow } else { simpleViewAlerts }
        } else if job.phase == .sourceVerify, job.rereadTotal > 0 {
            let frac = Double(job.rereadDone) / Double(job.rereadTotal)
            PhaseBar(fraction: frac, tint: Semantics.running,
                     accessibilityName: "Card re-read progress, \(job.label)")
                .overlay {
                    MilestoneTicksOverlay(fraction: frac)
                }
                .opacity(job.isPaused ? 0.45 : 1)
            ProgressStatsRow {
                Text("Confirming the card read cleanly")
                Text("\(bytesString(job.rereadDone)) of \(bytesString(job.rereadTotal))")
                    .contentTransition(.numericText())
                    .animation(digitAnimation, value: job.rereadDone)
            } eta: {
                if !job.isPaused, let secs = rereadETASeconds {
                    ETAReadout(secondsRemaining: secs)
                        .id(job.phase)
                }
            } pct: {
                Text("\(Int(frac * 100))%")
                    .contentTransition(.numericText(value: frac))
                    .animation(digitAnimation, value: Int(frac * 100))
            }
            if showsSpeedRow { speedometerRow } else { simpleViewAlerts }
        } else if job.phase == .reports && job.reportTotal > 0 && !job.reportFailed {
            // Manifests are sealed before clip analysis starts, so a counted
            // bar here measures report work only.
            PhaseBar(fraction: Double(job.reportDone) / Double(max(job.reportTotal, 1)),
                     tint: Semantics.running,
                     accessibilityName: "Report progress, \(job.label)")
            Text("Making report, file \(job.reportDone) of \(job.reportTotal)")
                .typeFont(Typo.evidenceQuiet).foregroundStyle(.secondary)
            if !simpleView { sealingChecklist }
        } else if job.phase == .reports {
            // Manifest/report sealing is genuinely indeterminate — the bar
            // must never sit pinned at 100% while safety work is underway.
            PhaseBar(fraction: nil, tint: Semantics.running,
                     accessibilityName: "Finishing progress, \(job.label)", paused: job.isPaused)
            if simpleView && !job.reportFailed {
                Text("Finishing up…")
                    .typeFont(Typo.evidenceQuiet).foregroundStyle(.secondary)
            } else {
                sealingChecklist
            }
        } else if job.phase != .queued {
            PhaseBar(fraction: nil, tint: Semantics.running,
                     accessibilityName: "Progress, \(job.label)", paused: job.isPaused)
            Text(job.activityText)
                .typeFont(Typo.evidence).foregroundStyle(.secondary)
        }
        if job.phase == .queued {
            let pos = model.queuePosition(of: job) ?? 1
            let total = model.queuedJobs.count
            let isNext = (pos == 1)
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Label(
                        isNext
                            ? "Next in the queue of \(total)"
                            : "Number \(pos) of \(total) in the queue",
                        systemImage: isNext ? "arrowshape.forward.fill" : "clock.arrow.2.circlepath"
                    )
                    .typeFont(Typo.evidence.weight(.medium))
                    .foregroundStyle(isNext ? Semantics.runningText : .secondary)

                    if model.isDispatchPaused {
                        Text("Queue on hold")
                            .typeFont(Typo.evidenceQuiet)
                            .foregroundStyle(Semantics.warningText)
                    }
                    Spacer()
                }

                HStack(spacing: 8) {
                    Button {
                        _ = model.moveQueuedEarlier(job: job)
                    } label: {
                        Label("Move Earlier", systemImage: "arrow.up")
                    }
                    .controlSize(.small)
                    .disabled(!model.canMoveQueuedEarlier(job: job))
                    .help("Move this transfer earlier in the queue")
                    .accessibilityLabel("Move \(job.label) earlier in queue")

                    Button {
                        _ = model.moveQueuedLater(job: job)
                    } label: {
                        Label("Move Later", systemImage: "arrow.down")
                    }
                    .controlSize(.small)
                    .disabled(!model.canMoveQueuedLater(job: job))
                    .help("Move this transfer later in the queue")
                    .accessibilityLabel("Move \(job.label) later in queue")

                    Spacer()

                    // No Stop beside it: a queued card has copied nothing,
                    // and Remove covers it without filing a FAILED record
                    // (Joshua, 2026-09-28).
                    Button("Remove from Queue", role: .destructive) {
                        model.removeQueued(job: job)
                    }
                    .controlSize(.small)
                    .help("Remove this transfer from the queue without starting it")
                    .accessibilityLabel("Remove \(job.label) from queue")
                }
            }
        } else {
            if job.isPaused {
                // The one thing a paused card must say: it still holds the
                // card and the drives.
                Label("Paused. Nothing is being read or written. Keep the card and drives connected.",
                      systemImage: "pause.circle")
                    .typeFont(Typo.safetyBody)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 8) {
                Text(job.currentFile)
                    .typeFont(Typo.evidenceQuiet)
                    .lineLimit(1).truncationMode(.middle)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                pauseResumeButton
            Button(job.stopRequested ? "Stopping…" : "Stop Transfer", role: .destructive) {
                stopConfirmation = true
            }
            .controlSize(.small)
            .disabled(job.stopRequested)
            .accessibilityLabel(job.stopRequested ? "Stopping \(job.label)" : "Stop Transfer, \(job.label)")
            .confirmationDialog(
                reportStop ? "Stop making the report for \(job.label)?" : "Stop \(job.label)?",
                isPresented: $stopConfirmation,
                titleVisibility: .visible
            ) {
                Button("Stop", role: .destructive) {
                    model.stop(job: job)
                }
                Button(job.isPaused && !reportStop ? "Keep Paused" : "Keep Going", role: .cancel) {}
            } message: {
                if reportStop {
                    Text("The copy is finished and checked. Stopping now skips the report "
                        + "and records this run as stopped. Keep the card.")
                } else {
                    // Same consequence dumptruck-ctl states before its stop.
                    Text("It ends \(VerdictBadge.stoppedLine). Everything already verified stays "
                         + "on the drives; the rest of the card needs another run."
                         + (!job.isPaused && (job.phase == .copying || job.phase == .sourceVerify)
                            ? " Pause holds the transfer without giving it up." : ""))
                }
            }
            }
            if let refusal = model.pauseRefusals[job.id] {
                Label(refusal, systemImage: "exclamationmark.triangle.fill")
                    .typeFont(Typo.safety)
                    .foregroundStyle(Semantics.warningText)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        // A quiet, entirely optional nudge: the games exist and now is the
        // one moment they're useful. Caption-weight, dismiss-free, and it
        // never renders on a finished card. Simple view leaves it out.
        if !simpleView { arcadeNudge }
    }

    /// Pause holds a transfer where it stands and Resume carries on from the
    /// same byte; Stop abandons it. Offered while bytes are moving (copy and
    /// the second read of the card), and always while paused, so a paused
    /// card can never be left without its way back.
    @ViewBuilder
    private var pauseResumeButton: some View {
        if job.isPaused {
            Button {
                model.resume(job: job)
                Haptics.alignment()
            } label: {
                Label("Resume", systemImage: "play.fill")
            }
            .controlSize(.small)
            .help("Carry on from where this transfer was paused")
            .accessibilityLabel("Resume \(job.label)")
        } else if job.phase == .copying || job.phase == .sourceVerify {
            Button {
                if model.pause(job: job) { Haptics.alignment() } else { Haptics.level() }
            } label: {
                Label("Pause", systemImage: "pause.fill")
            }
            .controlSize(.small)
            .disabled(!model.canPause(job))
            .help(model.pauseBlockedReason(job)
                  ?? "Hold this transfer where it is. Nothing is lost; Resume carries on from the same place")
            .accessibilityLabel("Pause \(job.label)")
        }
    }

    /// Simple view keeps the speed graph off the card, except when the
    /// transfer has stalled long enough that the operator should look.
    private var showsSpeedRow: Bool {
        !simpleView || job.stallSeconds >= 120
    }

    /// Simple view hides the speed row but never anything amber: a stall
    /// from 20 s still says to check cables. Same conditions as the row.
    @ViewBuilder
    private var simpleViewAlerts: some View {
        if !job.isPaused, job.currentSpeed <= 0, !job.verifyingCopies,
           let stall = job.stallObservation {
            Label(stall, systemImage: "exclamationmark.triangle.fill")
                .typeFont(Typo.safety)
                .foregroundStyle(Semantics.warningText)
                .accessibilityLabel(stall)
        }
    }

    private var arcadeNudge: some View {
        Button {
            model.arcadeShown = true
        } label: {
            Label("Got a wait? The Dump Yard is open", systemImage: "gamecontroller")
                .typeFont(.caption2)
                .foregroundStyle(.secondary)
        }
        .buttonStyle(HoverHighlightButtonStyle())
        .help("Seven mini games to play while the card copies. Opens in a sheet that shows your current job and any card that needs you at the top.")
    }

    /// Stop after the copy is checked only skips the report, so the dialog
    /// must not talk about copying.
    private var reportStop: Bool { job.phase == .reports && job.sawAttestation }

    /// Sealing is the one wait where throughput is legitimately zero, and a
    /// bare spinner reads as a hang. Only two steps exist in the engine's
    /// event stream — manifests being sealed, and the report file landing —
    /// so only two steps are shown. No invented sub-progress.
    private var sealingChecklist: some View {
        let reportWritten = job.reportPath != nil
        let reportsEnabled = UserDefaults.standard.bool(forKey: Pref.makeReports)
        return VStack(alignment: .leading, spacing: 3) {
            sealingStep("Writing checksums", done: reportWritten, active: !reportWritten)
            // A step for a report the operator disabled would dangle at
            // "not yet" forever — omit it entirely in that case. A report
            // the engine FAILED to write says so plainly (Kimi F4).
            if job.reportFailed {
                Label("Report failed. Copies are unaffected.", systemImage: "xmark.circle")
                    .typeFont(Typo.safety)
                    .foregroundStyle(Semantics.dangerText)
            } else if reportsEnabled {
                sealingStep("Report written", done: reportWritten, active: false)
            }
        }
    }

    private func sealingStep(_ text: String, done: Bool, active: Bool) -> some View {
        Label {
            Text(text)
                .foregroundStyle(done || active ? AnyShapeStyle(.secondary)
                                                : AnyShapeStyle(.tertiary))
        } icon: {
            ManifestSealView(isSealing: active && !job.isPaused, isSealed: done, size: 14)
        }
        .typeFont(.caption)
        .accessibilityLabel(done ? "\(text): done" : (active ? "\(text): in progress"
                                                             : "\(text): not yet"))
    }

    @ViewBuilder
    private var speedometerRow: some View {
        if job.currentSpeed > 0 || job.speedHistory.count > 1 {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 8) {
                    Image(systemName: "speedometer")
                        .imageScale(.small)
                        .foregroundStyle(Semantics.runningText)
                    Group {
                        if job.isPaused {
                            Text("paused")
                                .foregroundStyle(.secondary)
                        } else if job.currentSpeed > 0 {
                            Text(speedString(job.currentSpeed))
                                .foregroundStyle(Semantics.runningText)
                                .contentTransition(.numericText(value: job.currentSpeed))
                                .animation(digitAnimation, value: speedString(job.currentSpeed))
                        } else if job.verifyingCopies {
                            // The engine's verify heartbeat: source reads are
                            // paused while copies are read back. Healthy, and
                            // said plainly so it never reads as a fault.
                            Text("verifying copies…")
                                .foregroundStyle(.secondary)
                        } else if let stallObservation = job.stallObservation {
                            // Still an observation, not a diagnosis: how long
                            // no source-read bytes have arrived. The 120-second
                            // tier names a possibility rather than a finding.
                            Label(stallObservation,
                                  systemImage: "exclamationmark.triangle.fill")
                                .foregroundStyle(Semantics.warningText)
                                .lineLimit(1)
                                .fixedSize()
                        } else {
                            // The pause is real, but a zero source-read sample does
                            // not identify WHICH side of the pipeline is waiting.
                            // Never diagnose healthy back-pressure when the source
                            // device itself could be stalled.
                            Text("waiting for I/O…")
                                .foregroundStyle(.secondary)
                        }
                    }
                    .typeFont(Typo.evidence.monospacedDigit())
                    .frame(minWidth: 74, alignment: .leading)
                    .help(job.verifyingCopies
                          ? "The card is not being read right now because Dumptruck is reading copies back from the destinations to verify them."
                          : "No data arrived from the card just now. A destination may be catching up, or the card or a drive may be slow or stalled. This reading doesn't affect the result.")
                    Sparkline(samples: job.speedHistory)
                        .frame(height: 16)
                        .frame(maxWidth: .infinity)
                        .help("Speed over the last \(job.speedHistory.count)s")
                }
                .accessibilityElement(children: .combine)
                .accessibilityLabel(speedAccessibilityLabel)
                if job.throttleAdvisory {
                    // An observation about this job's own numbers. The cause is
                    // named as a possibility, never as a finding.
                    Label("Speed well below this job's average (possible thermal or bus limit)",
                          systemImage: "thermometer.medium")
                        .typeFont(Typo.safety)
                        .foregroundStyle(Semantics.warningText)
                        .lineLimit(1)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Semantics.warning.opacity(Semantics.chip), in: .capsule)
                        .padding(.leading, 26)
                }
            }
        }
    }

    private var speedAccessibilityLabel: String {
        if job.currentSpeed > 0 { return "Current speed \(speedString(job.currentSpeed))" }
        if job.verifyingCopies { return "Verifying copies" }
        if let stallObservation = job.stallObservation {
            return stallObservation
        }
        return "Waiting for I/O"
    }

    /// ETA from the cumulative mean rates (Kimi K3: the instantaneous 1s
    /// rate whipsaws the number; the sparkline keeps the raw motion). The
    /// model owns the arithmetic so the check suite can drive it with a
    /// clock (round-3 R3-03: bytes alone read "1 second left" for minutes).
    private var copyETASeconds: Int? { job.copyETASeconds() }

    private var rereadETASeconds: Int? {
        guard let rate = job.etaRate, rate > 0, job.rereadDone > 0,
              job.rereadTotal > job.rereadDone else { return nil }
        return Int(Double(job.rereadTotal - job.rereadDone) / rate)
    }

    /// A SAFE verdict with a NAS among the copies: the local drives flushed
    /// to media, the share synced through its server (0.5.14).
    private var flushProof: String {
        job.mediaFlushConfirmed == false
            ? "local drives flushed to media, network share synced by its server"
            : "flushed to media"
    }

    /// The SAFE proof line. The read count comes from the engine, since the
    /// default reads the card once; an unknown count makes no claim.
    private var proofLine: String {
        Self.proofLine(devices: job.physicalDevices, readCount: job.sourceReadCount,
                       flush: flushProof)
    }

    static func proofLine(devices: Int, readCount: Int?, flush: String) -> String {
        var parts = ["\(devices) physical \(devices == 1 ? "device" : "devices")"]
        switch readCount {
        case 2?: parts.append("card read twice")
        case 1?: parts.append("card read once")
        default: break
        }
        parts.append(flush)
        return parts.joined(separator: ", ")
    }

    /// These counts come only from the engine. Two destination folders can
    /// share a disk, or both can be on the disk holding the source.
    static func backupSummary(for job: Job) -> String {
        let count = job.laneRoots.isEmpty ? job.destinations.count : job.laneRoots.count
        let folders = count == 1 ? "1 folder" : "\(count) folders"
        let backups = job.physicalDevices
        return folders + (backups == 1 ? ", 1 independent backup" : ", \(backups) independent backups")
    }

    /// One line of advice on the card and in the arcade. Do not infer
    /// source-disk overlap from a zero count (e.g. unknown topology).
    static func keepCardNote(for job: Job) -> String? {
        guard job.verdict == .verifiedKeepCard, !job.verifiedNeedsAttention else { return nil }
        if job.isVerifiedArchive {
            if job.copiesOnSourceDisk > 0 {
                return "Archive copy verified. It is on the same disk as the copy it was made from, so one drive failure could lose both."
            }
            return "Archive copy verified. An archive copy never makes a card safe to clear. Check the card's own offload."
        }
        if job.wipeBlockers.contains(where: { $0.hasPrefix("picked files:") }) {
            return "Keep the originals. This job covered only the selected files."
        }
        let count = job.laneRoots.isEmpty ? job.destinations.count : job.laneRoots.count
        let onSource = job.copiesOnSourceDisk
        if onSource > 0 {
            if onSource == 2 && count == 2 { return "Keep the card. Both folders are on the source disk." }
            if onSource == 1 { return "Keep the card. One folder is on the source disk." }
            return "Keep the card. \(onSource) folders are on the source disk."
        }
        if job.trustedPrior > 0 { return "Keep the card. Earlier copies still need checking." }
        if job.isFolderOffload { return "Keep the card. This job covered only the selected folder." }
        if job.launchPlanSnapshot?.shoot?.rules.copies == 3, job.physicalDevices < 3 {
            return "Keep the card. This project requires three independent backups."
        }
        if job.awaitingApproval { return "Keep the card. Record the remaining approvals in Shoot Day." }
        if job.physicalDevices < 2 { return "Keep the card. Clearing it requires two independent backups." }
        return "Keep the card."
    }

    /// A clean verified card has nothing to retry, so its button says
    /// what it does: put the card back on the workbench.
    static func offersCopyAgain(_ job: Job) -> Bool {
        (job.verdict == .safeToWipe || job.verdict == .verifiedKeepCard)
            && !job.verifiedNeedsAttention && !job.safeWithdrawnByCopyChange
    }

    static func recheckEarlier(_ job: Job, verifyMode: String) -> Bool {
        job.verdict == .verifiedKeepCard && job.trustedPrior > 0 && verifyMode == "full"
    }

    /// One name for this button on the card and in Job History.
    static func retryTitle(recheckEarlier: Bool, copyAgain: Bool, archive: Bool) -> String {
        archive ? archiveTitle : recheckEarlier ? "Recheck Earlier Copies…" : copyAgain ? "Copy Again…" : "Retry…"
    }

    /// An archive is queued from a drive, so it has no card to stage again.
    static let archiveTitle = "Open Backup Queue"
    static let archiveHelp = "Opens Shoot Day > Backup queue, where you can see archive copies and retry failed ones."

    /// Names the button on this card when it does what the reason asks for,
    /// not a trip to Settings.
    static func attentionLine(_ blocker: String, recheck: Bool) -> String {
        recheck && blocker == "no destination copy was fully read this run"
            ? "No copy was fully checked this time. Keep the card. To check earlier copies now, choose Recheck Earlier Copies."
            : Job.plainWipeBlocker(blocker)
    }

    static func checkedFilesLine(for job: Job) -> String {
        let earlier = job.trustedPrior
        let checked = max(0, job.filesCopied + job.filesSkipped - earlier)
        let skipped = earlier == 1 ? "1 earlier file skipped." : "\(earlier.formatted()) earlier files skipped."
        return "\(fileCount(checked)) checked this run. \(skipped)"
    }

    /// The facts under a keep-the-card instruction. Neutral ink: "0
    /// independent backups" beside a green tick read as good news.
    private var keepFacts: String {
        job.trustedPrior > 0 ? Self.checkedFilesLine(for: job) : Self.backupSummary(for: job)
    }

    /// "Keep the card. Both folders are on the source disk." split so the
    /// instruction can be set larger than its reason.
    static func splitNote(_ note: String) -> (instruction: String, reason: String?) {
        guard let end = note.range(of: ". ") else { return (note, nil) }
        return (String(note[..<end.lowerBound]) + ".", String(note[end.upperBound...]))
    }

    /// Why a verified card is not yet clearable, collapsed by default. The
    /// engine's reasons are proof for whoever asks, not a list of warnings
    /// on a good result (tester feedback, 2026-11-03).
    private func reasonsDisclosure(_ title: String, tint: Color) -> some View {
        DisclosureGroup {
            VStack(alignment: .leading, spacing: 2) {
                ForEach(job.wipeBlockers, id: \.self) { b in
                    Text(Job.plainWipeBlocker(b))
                        .typeFont(Typo.evidenceQuiet)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } label: {
            Text(title)
                .typeFont(Typo.safetyBody)
                .foregroundStyle(tint)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder
    private func finishedBody(liveNote: String?) -> some View {
        if let liveNote {
            HStack(spacing: 6) {
                if job.destinationCheckPending {
                    ProgressView().controlSize(.mini).accessibilityHidden(true)
                }
                Text(liveNote)
                    .typeFont(Typo.safetyBody)
                    .foregroundStyle(job.destinationCheckPending ? Semantics.runningText : Semantics.warningText)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .accessibilityElement(children: .combine)
        } else if job.verdict == .safeToWipe,
                  job.destinationAuthorityWithdrawn != nil || job.restoredFromJournal {
            // The earlier checks describe the copies at offload time only.
            Label("At offload: \(proofLine)",
                  systemImage: "clock.arrow.circlepath")
                .typeFont(Typo.safetyBody)
                .foregroundStyle(.secondary)
        } else if job.verifiedNeedsAttention {
            if job.trustedPrior > 0 {
                Text(Self.checkedFilesLine(for: job)).typeFont(Typo.safetyBody)
            }
            // Not plain good news, and on picked files too: a file changed
            // or left behind matters whatever the source was. No mascot, and
            // the reasons stay open. (A custody failure already has its red
            // line above the body.)
            VStack(alignment: .leading, spacing: 2) {
                ForEach(job.attentionBlockers, id: \.self) { b in
                    Label(Self.attentionLine(b, recheck: job.launchPlanSnapshot != nil
                                             && Self.recheckEarlier(job, verifyMode: verifyMode)),
                          systemImage: "info.circle")
                        .typeFont(Typo.safety)
                        .foregroundStyle(Semantics.warningText)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        } else if job.verdict == .safeToWipe || job.verdict == .verifiedKeepCard {
            // The instruction comes first and largest. Green already says the
            // copies are good; what to do with the card is the part that can
            // lose footage. Primary ink, not amber: nothing is wrong (tester
            // feedback, 2026-11-03).
            HStack(alignment: .center, spacing: 8) {
                VStack(alignment: .leading, spacing: 4) {
                    if let note = Self.keepCardNote(for: job) {
                        let (instruction, reason) = Self.splitNote(note)
                        Text(instruction).typeFont(.title3.weight(.semibold))
                            .accessibilityAddTraits(.isHeader)
                        if job.wipeBlockers.isEmpty || job.isVerifiedArchive {
                            if let reason { Text(reason).typeFont(Typo.safetyBody) }
                        } else {
                            reasonsDisclosure(reason ?? "Why", tint: .primary)
                        }
                        Text(keepFacts)
                            .typeFont(Typo.safetyBody).foregroundStyle(Typo.factInk)
                    } else {
                        Label("Safe to clear the card.", systemImage: "checkmark.circle")
                            .typeFont(.title3.weight(.semibold))
                            .foregroundStyle(Semantics.successText)
                    }
                    if job.awaitingApproval {
                        Button("Review Approvals…") {
                            model.shootBook.showRoll(job)
                            openWindow(id: "shoot")
                        }
                    }
                    if job.verdict == .safeToWipe, !simpleView {
                        Text(proofLine)
                            .typeFont(Typo.evidenceQuiet)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 0)
                TruckDumpView(checkCount: 12)
                    .id(job.id)
                    .frame(width: 120, height: 50)
                    .accessibilityHidden(true)
            }
        } else if let failure = job.failure(canRetry: job.launchPlanSnapshot != nil) {
            // Say why on the card's face; a failure is the one moment nobody
            // should have to open a list to learn what happened.
            VStack(alignment: .leading, spacing: 3) {
                Text(failure.headline)
                    .typeFont(Typo.safety)
                    .foregroundStyle(job.stoppedByOperator ? Semantics.warningText : Semantics.dangerText)
                    .lineLimit(4)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                // The old red card stays under the good one, and read as if
                // the retry had failed too.
                if let next = model.wasOffloadedAgain(job) ? job.repeatedLine : failure.nextStep {
                    Text(next).typeFont(Typo.safetyBody)
                }
            }
        } else if job.verdict == .unverified {
            // No mascot: the copy exists but was not read back.
            if job.wipeBlockers.isEmpty {
                Text("Copied, but not checked byte for byte. Keep the card.")
                    .typeFont(Typo.safetyBody)
                    .foregroundStyle(Semantics.warningText)
            } else {
                reasonsDisclosure("Copied, but not checked byte for byte. Keep the card.",
                                  tint: Semantics.warningText)
            }
        }
        FlowLaneGroup(job: job)
            .padding(.vertical, 2)
        // Counts on their own line, actions on theirs: sharing one row
        // wrapped the counts into three lines beside "Eject Sour…" and
        // "Open Re…" at the 685pt center width (2026-09-04 UI audit).
        HStack(spacing: 8) {
            Text(countLine)
                .typeFont(job.filesFailed > 0
                      ? Typo.safety.monospacedDigit()
                      : Typo.safetyBody.monospacedDigit())
                .foregroundStyle(job.filesFailed > 0 ? Semantics.dangerText : Typo.factInk)
            if let elapsed = elapsedText {
                Text(elapsed.prefix(1).uppercased() + elapsed.dropFirst())
                    .typeFont(Typo.safetyBody.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        // Plain values, compared before the row rebuilds. Rebuilt on every
        // job update, the split Open Report button (an AppKit segmented
        // control) was re-measured twice per pass inside ViewThatFits, and
        // that measuring is what held the main thread at 100% (sampled
        // 2026-10-12). Unchanged inputs now keep the cached size.
        ReceiptActionRow(
            jobID: job.id,
            jobLabel: job.label,
            ejectLabel: ejectableSourceLabel,
            reportPaths: shownReportPaths,
            canRetry: job.launchPlanSnapshot != nil,
            isArchive: job.isArchive,
            hasEvidence: !job.recordedNothing,
            recheckEarlier: Self.recheckEarlier(job, verifyMode: verifyMode),
            copyAgain: Self.offersCopyAgain(job),
            retryRefusal: model.retryRefusals[job.id],
            dismissRetryRefusal: { [job, model] in model.dismissRetryRefusal(job.id) },
            ejectRefusal: model.volumes.first(where: { $0.path == job.sourcePath }).flatMap {
                model.showsEjectRefusal($0, control: receiptEjectControl) ? model.ejectRefusal(for: $0) : nil
            },
            dismissEjectRefusal: { [job, model] in
                if let vol = model.volumes.first(where: { $0.path == job.sourcePath }) {
                    model.dismissEjectRefusal(vol)
                }
            },
            evidenceNote: model.evidenceNotes[job.id],
            dismissEvidenceNote: { [job, model] in model.dismissEvidenceNote(job.id) },
            withReport: { [job, model, reports = shownReportPaths] act in
                _ = model.withExistingEvidence(job.id, reports, act)
            },
            eject: { [job, model, receiptEjectControl] in
                // Re-validated at CLICK time inside ejectSource: a
                // continuation may have started since this row rendered
                // (Ox review, F1).
                model.ejectSource(of: job, from: receiptEjectControl)
            },
            showEvidence: { evidenceSheetShown = true },
            quickLook: { quickLookURL = URL(fileURLWithPath: $0) },
            retry: { [job, model, openWindow] in
                guard job.isArchive else { _ = model.stageRetry(job); return }
                model.shootBook.section = .backups
                openWindow(id: "shoot")
            })
            .equatable()
    }

    private var countLine: String {
        if let line = Job.failedCountLine(for: job) { return line }
        var line = "\(job.filesCopied.formatted()) copied" + cameFrom
        if job.filesSkipped > 0 { line += ", \(job.filesSkipped.formatted()) already offloaded" }
        if job.trustedPrior > 0 { line += " (\(job.trustedPrior.formatted()) trusted, not re-read)" }
        if job.filesFailed > 0 { line += ", \(job.filesFailed.formatted()) FAILED" }
        return line
    }

    /// The mounted name, when it isn't the name on the tape. Two cards can
    /// both mount as UNTITLED.
    private var cameFrom: String {
        let name = model.endpointDisplayName(job.sourcePath)
        return name == job.label || name.isEmpty ? "" : " from \(name)"
    }

    /// The card label when its source can be ejected from here: the
    /// earned-friction gradient, a green card ejects its source in one click
    /// right where the verdict lives.
    private var ejectableSourceLabel: String? {
        guard job.verdict == .safeToWipe,
              model.isCurrentSourceVerdict(job),
              let vol = model.volumes.first(where: { $0.path == job.sourcePath }),
              model.canEject(vol) else { return nil }
        return job.label
    }

    /// The validated reports, the primary one first. The others (the other
    /// drives, the copy on this Mac) are the fallback when a drive is gone.
    private var shownReportPaths: [String] {
        let safeReports = JobEvidenceParser.validatedReportPaths(for: job) ?? []
        return safeReports.filter { $0 == job.reportPath } + safeReports.filter { $0 != job.reportPath }
    }

    private var elapsedText: String? {
        // An interrupted restore's finishedDate is the RECOVERY stamp
        // (relaunch time), not a completion — presenting it as "done at"
        // with a duration through the downtime would be a fabricated
        // timeline (codex v0.4.x review, F2). The card's wipe-blocker line
        // already states the interruption.
        guard !job.restoredInterrupted else { return nil }
        guard let start = job.startedDate, let end = job.finishedDate else { return nil }
        return "done \(finishClockString(finishDate: end)), took \(elapsedString(end.timeIntervalSince(start)))"
    }
}

/// Keeps relative and wall-clock ETA text on the same held completion
/// projection. The raw estimator remains on Job and continues updating every
/// sample; only this display layer buckets and suppresses ordinary jitter.
private struct ETAReadout: View {
    let secondsRemaining: Int
    @State private var hold = ETADisplayHold()
    @State private var projection: ETADisplayProjection?

    var body: some View {
        Group {
            if let projection {
                Text("~\(projection.relativeText) left, done \(finishClockString(finishDate: projection.finishDate))")
            }
        }
        .onAppear { updateProjection() }
        .onChange(of: secondsRemaining) { _, _ in updateProjection() }
        .onReceive(Timer.publish(every: 1, on: .main, in: .common).autoconnect()) {
            updateProjection(at: $0)
        }
    }

    private func updateProjection(at now: Date = Date()) {
        var next = hold
        projection = next.project(secondsRemaining: secondsRemaining, now: now)
        hold = next
    }
}

// MARK: - Lanes

/// One lane per destination, running source-side to destination-side. Lanes
/// fill with engine-accounted bytes, while the caption distinguishes newly
/// verified, trusted-prior, and size-only evidence. There is exactly one
/// speedometer per job (a per-lane MB/s would be fabricated; no per-destination
/// byte counter exists in the engine).
struct FlowLaneGroup: View {
    @ObservedObject var job: Job

    var body: some View {
        if job.phase == .queued {
            // The engine counts the card once it starts.
            (job.bytesTotal > 0
                ? Text("\(bytesString(job.bytesTotal)) to ^[\(job.destinations.count) destination](inflect: true)")
                : Text("To ^[\(job.destinations.count) destination](inflect: true)"))
                .typeFont(Typo.evidenceQuiet)
                .foregroundStyle(.secondary)
        } else if !job.laneRoots.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(job.laneRoots, id: \.self) { root in
                    DestinationLane(job: job, root: root,
                                    isSlowest: slowestRoot == root && job.laneRoots.count > 1
                                               && job.phase == .copying)
                }
            }
        } else {
            // Older stream or pre-job_started: fall back to the frozen plan.
            ForEach(job.destinations, id: \.self) { d in
                Label(volumeRelativePath(d), systemImage: "externaldrive")
                    .typeFont(Typo.evidence)
                    .foregroundStyle(.secondary)
                    .contextMenu {
                        Button("Reveal in Finder") {
                            NSWorkspace.shared.activateFileViewerSelecting(
                                [URL(fileURLWithPath: d)])
                        }
                    }
            }
        }
    }

    private var slowestRoot: String? {
        // Only meaningful when the lanes have actually diverged — a tie (or
        // everyone at zero) has no laggard to call out.
        // A drive that failed or was pulled is not slow.
        let counts = job.laneRoots.filter {
            job.droppedDestinations[$0] == nil && (job.destProgress[$0]?.filesFailed ?? 0) == 0
        }.map { (job.destProgress[$0]?.completionBytes ?? 0, $0) }
        guard let minPair = counts.min(by: { $0.0 < $1.0 }),
              let maxPair = counts.max(by: { $0.0 < $1.0 }),
              minPair.0 < maxPair.0 else { return nil }
        return minPair.1
    }
}

struct DestinationLane: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject var job: Job
    let root: String
    let isSlowest: Bool
    @State private var evidenceSheetShown = false
    @State private var quickLookURL: URL?

    private var progress: DestProgress { job.destProgress[root] ?? DestProgress() }
    private var custodyFailed: Bool { job.custodyFailure(for: root) != nil }
    /// The engine gave up on this drive partway through the copy.
    private var dropped: DroppedDestination? { job.droppedDestinations[root] }
    /// macOS reported the unmount, which can come well before the engine
    /// next writes to the drive and notices.
    private var unmounted: Bool {
        job.isRunning && model.unmountedPaths.contains { pathIsAtOrInsideLexically(root, root: $0) }
    }
    /// The lane whose copy went away or changed after the verdict.
    private var authorityWithdrawnHere: Bool {
        guard let withdrawnRoot = job.destinationAuthorityWithdrawnRoot else { return false }
        return pathIsAtOrInsideLexically(withdrawnRoot, root: root)
            || pathIsAtOrInsideLexically(root, root: withdrawnRoot)
    }
    /// That lane's drive was ejected rather than its copy changed. Every lane
    /// on the ejected drive counts, including an extra folder beside the one
    /// lane the withdrawal named (Codex GUI review of 0.5.9: the extra lane
    /// stayed green after its drive was ejected).
    private var ejectedHere: Bool {
        guard job.destinationAuthorityWithdrawnByEjection,
              let withdrawnRoot = job.destinationAuthorityWithdrawnRoot else { return false }
        return authorityWithdrawnHere || onSameMountedVolume(root, withdrawnRoot)
    }

    private var fraction: Double {
        // A finished, fully verified job's lanes render complete: trusted
        // prior files are chain-verified and emit no events, so byte math
        // alone can't reach 1.0 on a continuation.
        if !job.isRunning, job.fullyVerified, progress.filesFailed == 0 { return 1 }
        guard job.bytesTotal > 0 else { return 0 }
        // While running, bytes already read back move the bar too, so a long
        // clip's check shows motion. The running tint keeps it from reading
        // as verified, and LaneTrack hides its ticks while running; the
        // caption says what is settled.
        let shown = job.isRunning ? job.readBackBytes(root) : progress.completionBytes
        return min(1, Double(shown) / Double(job.bytesTotal))
    }

    private var state: LaneTrack.LaneState {
        if custodyFailed { return .failed }
        if ejectedHere { return .detached }
        if authorityWithdrawnHere { return .failed }
        if progress.filesFailed > 0 || dropped != nil || unmounted { return .failed }
        if !job.isRunning {
            if job.stoppedByOperator { return .stopped }
            if job.fullyVerified { return .complete }
            if job.verdict == .failed {
                switch job.failedJobLane(root) {
                case .verified: return .complete
                case .notStarted, .unfinished: return .stopped
                case .atFault: return .failed
                }
            }
            // Finished clean but not read back (Fast mode): keep the card,
            // nothing failed. A failed file was caught above.
            return job.phase == .done ? .unverified : .failed
        }
        if job.phase == .reports { return .sealing }
        return .running
    }

    private var caption: String {
        if custodyFailed { return "damaged copy found, keep the card" }
        if ejectedHere { return "ejected after verification, no longer watched" }
        if authorityWithdrawnHere { return "changed or missing after verification, keep the card" }
        var parts: [String]
        if job.phase == .reports && job.isRunning && !job.isPaused && dropped == nil && !unmounted {
            parts = ["writing checksums"]
        } else {
            // Do not prepend a fabricated-looking "verified Zero KB · 0
            // files" stratum to trusted-only continuations or Fast-mode
            // size checks.  Each caption names only evidence the engine
            // actually emitted for this lane.
            parts = []
            if unmounted {
                parts.append("disconnected")
            } else if let dropped {
                parts.append(dropped == .readOnly ? "read-only" : "disconnected or folder moved")
            }
            if progress.filesVerified > 0 || progress.bytesVerified > 0 {
                // Against the whole card while it runs, so the drive's own
                // share is plain. Skipped files make that total wrong.
                let against = job.isRunning && progress.filesTrusted == 0 && progress.sizeOnly == 0
                    && job.filesSkipped == 0
                parts.append(against
                    ? "verified \(bytesString(progress.bytesVerified)) of \(bytesString(job.bytesTotal))"
                    : "verified \(bytesString(progress.bytesVerified)), \(fileCount(progress.filesVerified))")
            }
            if progress.filesTrusted > 0 {
                parts.append("\(progress.filesTrusted.formatted()) trusted, not re-read")
            }
            if progress.sizeOnly > 0 { parts.append("\(progress.sizeOnly.formatted()) copied, size-checked") }
            if progress.filesFailed > 0 { parts.append("\(progress.filesFailed.formatted()) FAILED") }
            if job.isRunning, job.isPaused {
                parts.append("paused")
            } else if job.isRunning, dropped == nil, !unmounted, let checking = readBackLine {
                parts.append(checking)
            }
            if job.stopRequested, !job.isRunning {
                parts.append("stopped")
            } else if parts.isEmpty {
                parts.append(job.isRunning ? (job.phase == .copying ? "writing…" : "waiting…")
                                           : unrecordedLine)
            }
            // Capacity outranks relative-speed commentary (agy audit 9).
            if let warning = lowSpaceWarning { parts.append(warning) }
            if isSlowest { parts.append("slowest destination") }
        } 
        return parts.joined(separator: ", ")
    }

    /// A finished lane with no file results at all.
    private var unrecordedLine: String {
        guard job.verdict == .failed else { return "no results recorded" }
        switch job.failedJobLane(root) {
        case .notStarted: return "nothing copied"
        case .unfinished: return "not finished"
        case .atFault, .verified: return job.failureIsNoSpace ? "not enough space" : "no results recorded"
        }
    }

    /// "checking 12.3 GB of 54.6 GB" for the file this lane is reading
    /// back, or "finishing one file" once that read-back reached its end.
    /// It said "checked, finishing", which read as the whole drive.
    private var readBackLine: String? {
        guard let files = job.readBackInFlight[root], !files.isEmpty else { return nil }
        let sizes = job.fileSizesForReadBack(Array(files.keys))
        let open = files.filter { path, done in done < (sizes[path] ?? Int64.max) }
        if let (path, done) = open.max(by: { $0.value < $1.value }), let size = sizes[path] {
            return "checking \(bytesString(done)) of \(bytesString(size))"
        }
        return "finishing one file"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: terminusSymbol)
                    .foregroundStyle(terminusColor)
                    .frame(width: 18)
                Text(laneDisplayName)
                    .typeFont(Typo.safety)
                    .lineLimit(1).truncationMode(.middle)
                    .help(root)
                    .layoutPriority(1)
                Text(caption)
                    .typeFont(laneCaptionIsDefect
                          ? Typo.safety.monospacedDigit()
                          : Typo.safetyBody.monospacedDigit())
                    .foregroundStyle(captionColor)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
            // A finished lane has its tick and its byte count. Two full green
            // bars under a green badge said the same thing a fourth time. Any
            // other ending keeps the bar: how far it got is the news.
            if state != .complete {
                LaneTrack(fraction: fraction, state: state)
                    .frame(height: 4)
                    .padding(.leading, 26)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(laneDisplayName): \(caption)")
        .contextMenu {
            Button("Reveal Destination in Finder") {
                model.withExistingEvidence(job.id, [root], noun: "Destination") {
                    FinderEvidenceActions.revealInFinder($0)
                }
            }
            Button("Open Destination in Finder") {
                model.withExistingEvidence(job.id, [root], noun: "Destination") {
                    FinderEvidenceActions.openFileOrFolder($0)
                }
            }
            let safeManifests = JobEvidenceParser.validatedManifestPaths(for: job) ?? []
            let matchingManifests = safeManifests.filter { pathIsAtOrInsideLexically($0, root: root) }
            ForEach(matchingManifests, id: \.self) { m in
                let name = (m as NSString).lastPathComponent
                Button("Quick Look Manifest (\(name))") {
                    model.withExistingEvidence(job.id, [m], noun: "Manifest") {
                        quickLookURL = URL(fileURLWithPath: $0)
                    }
                }
                Button("Reveal Manifest in Finder (\(name))") {
                    model.withExistingEvidence(job.id, [m], noun: "Manifest") {
                        FinderEvidenceActions.revealInFinder($0)
                    }
                }
            }
            let safeReports = JobEvidenceParser.validatedReportPaths(for: job) ?? []
            let matchingReports = safeReports.filter { pathIsAtOrInsideLexically($0, root: root) }
            ForEach(matchingReports, id: \.self) { r in
                let name = (r as NSString).lastPathComponent
                Button("Open Report (\(name))") {
                    model.withExistingEvidence(job.id, [r]) {
                        FinderEvidenceActions.openFileOrFolder($0)
                    }
                }
                Button("Quick Look Report (\(name))") {
                    model.withExistingEvidence(job.id, [r]) {
                        quickLookURL = URL(fileURLWithPath: $0)
                    }
                }
                Button("Reveal Report in Finder (\(name))") {
                    model.withExistingEvidence(job.id, [r]) {
                        FinderEvidenceActions.revealInFinder($0)
                    }
                }
            }
            Divider()
            if !job.recordedNothing {
                Button {
                    evidenceSheetShown = true
                } label: {
                    Label("View Checksums", systemImage: "doc.text.magnifyingglass")
                }
            }
            Button("Copy Destination Path") {
                FinderEvidenceActions.copyToPasteboard(root)
            }
        }
        .sheet(isPresented: $evidenceSheetShown) {
            JobEvidenceView(job: job)
        }
        .quickLookPreview($quickLookURL)
    }

    private var laneDisplayName: String {
        if root.hasPrefix("/Volumes/") {
            // An ejected drive is gone from `volumes`, but its lanes still
            // need telling apart (Mirror vs Extra): fall back to the mount
            // folder spelled in the path (Codex GUI review of 0.5.10).
            if let volume = model.volumes.first(where: {
                pathIsAtOrInsideLexically(root, root: $0.path)
            }) {
                return Self.laneDisplayName(root: root, laneRoots: job.laneRoots,
                                            volumePath: volume.path, volumeName: volume.name)
            }
            let name = endpointName(root)
            return Self.laneDisplayName(root: root, laneRoots: job.laneRoots,
                                        volumePath: "/Volumes/" + name, volumeName: name)
        }
        let folder = (root as NSString).deletingLastPathComponent
        let peers = job.laneRoots.map { ($0 as NSString).deletingLastPathComponent }
        return StartSummary.folderName(folder, among: peers)
    }

    /// Two folder endpoints on one physical drive otherwise render as
    /// indistinguishable duplicate lanes. Find the first component that
    /// differs among the collocated roots (not merely the first component
    /// below the volume: several endpoints may share a project parent) and
    /// show that operator-chosen branch. Lexical only, so it works after the
    /// drive is ejected.
    nonisolated static func laneDisplayName(root: String, laneRoots: [String],
                                            volumePath: String, volumeName: String) -> String {
        let prefix = volumePath + "/"
        let rootsOnVolume = laneRoots.filter { $0 == volumePath || $0.hasPrefix(prefix) }
        guard rootsOnVolume.count > 1 else { return volumeName }
        func components(_ path: String) -> [Substring] {
            guard path.hasPrefix(prefix) else { return [] }
            return path.dropFirst(prefix.count).split(separator: "/")
        }
        let mine = components(root)
        let peers = rootsOnVolume.map(components)
        guard !mine.isEmpty else { return volumeName }
        let differingIndex = mine.indices.first { index in
            Set(peers.map { index < $0.count ? String($0[index]) : "" }).count > 1
        }
        let branch = mine[differingIndex ?? (mine.count - 1)]
        return "\(volumeName)/\(branch)"
    }

    private var terminusSymbol: String {
        switch state {
        // A drive glyph with a badge, not a bare X: a red X at the end of
        // each lane read as a close button (beta tester, 2026-11-03).
        case .failed: return "externaldrive.fill.badge.xmark"
        case .stopped: return "externaldrive.fill.badge.minus"
        case .unverified: return "externaldrive.fill"
        case .complete: return "checkmark.circle.fill"
        case .detached: return "eject.circle.fill"
        default: return "externaldrive.fill"
        }
    }
    private var terminusColor: Color {
        switch state {
        case .failed: return Semantics.dangerText
        case .complete: return Semantics.successText
        case .unverified, .stopped: return .secondary
        // Sealing is routine work, not a warning (Joshua, 2026-11-17).
        case .sealing: return Semantics.runningText
        case .detached: return Semantics.warningText
        default: return Semantics.destinationText
        }
    }
    private var captionColor: Color {
        if custodyFailed { return Semantics.dangerText }
        if ejectedHere { return Semantics.warningText }
        if progress.filesFailed > 0 || dropped != nil || unmounted { return Semantics.dangerText }
        if lowSpaceWarning != nil { return Semantics.warningText }
        // "slowest destination" is relative trivia, not a defect — it never
        // takes the warning color; LOW SPACE owns amber alone (Kimi F16).
        return Typo.factInk
    }

    /// A lane caption naming a FAILED file or size-only evidence is a defect
    /// report, not supporting prose — it takes the heavier safety tier.
    private var laneCaptionIsDefect: Bool {
        progress.filesFailed > 0 || dropped != nil || unmounted || lowSpaceWarning != nil
    }

    private var lowSpaceWarning: String? {
        // Copying phase only (re-read and sealing write nothing new), and the
        // model's 30s-refreshed volumes, not a per-render statfs (Kimi F18).
        guard job.phase == .copying,
              let vol = model.volumes.first(where: { pathIsAtOrInsideLexically(root, root: $0.path) }),
              let free = vol.freeBytes else { return nil }
        let remaining = max(0, job.bytesTotal - progress.completionBytes)
        guard free < remaining else { return nil }
        return "LOW SPACE: \(bytesString(free)) free, \(bytesString(remaining)) still to write"
    }
}

/// The lane's visual: a quiet track with a directional fill. Dashed outline
/// for planned (bench) lanes — nothing has moved yet.
struct LaneTrack: View {
    /// `detached`: the lane's drive was ejected after the verdict. Not a
    /// failure; the copy is simply no longer watched. `unverified`: copied
    /// clean, size-checked only.
    /// `stopped`: the operator pressed Stop; the copy is incomplete.
    enum LaneState { case planned, running, sealing, complete, unverified, failed, detached, stopped }
    let fraction: Double
    let state: LaneState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var fillColor: Color {
        switch state {
        case .planned: return .clear
        case .running: return Semantics.running
        // A Fast-mode copy or a stop the operator chose: the badge says so
        // once; the bars stay quiet (the red-orange read as an alarm,
        // Joshua, 2026-11-03).
        case .unverified, .stopped: return Color.secondary.opacity(0.55)
        // Sealing manifests is routine finishing work; red-orange read as
        // an alarm (Joshua, 2026-11-17).
        case .sealing: return Semantics.running
        case .detached: return Semantics.warning
        case .complete: return Semantics.success
        case .failed: return Semantics.danger
        }
    }

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                if state == .planned {
                    Capsule()
                        .strokeBorder(style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
                        .foregroundStyle(.tertiary)
                } else {
                    Capsule().fill(.quaternary)
                    Capsule()
                        .fill(fillColor)
                        // No nub on an empty lane, but a failed or ejected
                        // lane keeps a mark even at zero.
                        .frame(width: fraction > 0 || state == .failed || state == .detached
                               ? max(6, geo.size.width * fraction) : 0)
                        .animation(reduceMotion ? nil : .linear(duration: 0.4), value: fraction)
                    // Ticks mean verified. A running lane's fraction counts
                    // read-back bytes still being checked, so no ticks then.
                    if state != .running {
                        MilestoneTicksOverlay(fraction: fraction)
                    }
                }
            }
        }
        .geometryGroup() // see PhaseBar
    }
}

/// The job header's progress bar, drawn here and not with ProgressView.
/// AppKit takes the tint off a progress indicator whose window is not the
/// key window, and in light mode the bar all but vanished. An offload runs
/// for an hour behind other windows, which is exactly when the bar is read
/// (2026-11-11). A nil `fraction` is the indeterminate sweep.
struct PhaseBar: View {
    let fraction: Double?
    let tint: Color
    /// Names the card for VoiceOver when several bars are on screen.
    var accessibilityName: String = ""
    /// Holds the indeterminate sweep still.
    var paused = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var sweep = false

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(.quaternary)
                if let fraction {
                    let clamped = min(1, max(0, fraction))
                    Capsule()
                        .fill(tint)
                        .frame(width: clamped > 0 ? max(6, geo.size.width * clamped) : 0)
                        .animation(reduceMotion ? nil : .linear(duration: 0.4), value: clamped)
                } else if reduceMotion || paused {
                    // No sweep: a steady half-strength bar still says "busy".
                    Capsule().fill(tint.opacity(0.45))
                } else {
                    let segment = geo.size.width * 0.3
                    Capsule()
                        .fill(tint)
                        .frame(width: segment)
                        .offset(x: sweep ? geo.size.width : -segment)
                        .onAppear {
                            withAnimation(.linear(duration: 1.5).repeatForever(autoreverses: false)) {
                                sweep = true
                            }
                        }
                        // So the sweep starts over after a pause.
                        .onDisappear { sweep = false }
                }
            }
            .clipShape(Capsule())
        }
        .frame(height: 6)
        // The fill animates its width only. Without this it also animates
        // its position, and drifts outside the track when the layout moves.
        .geometryGroup()
        .accessibilityElement()
        .accessibilityLabel(accessibilityName.isEmpty ? "Progress" : accessibilityName)
        .accessibilityValue(fraction.map { "\(Int(min(1, max(0, $0)) * 100)) percent" } ?? (paused ? "Paused" : "In progress"))
    }
}

/// Global queue dispatch status and operator controls. Shows whether
/// automatic dispatch of queued transfers is running or paused, and provides
/// accessible pause/resume controls.
struct QueueControlBar: View {
    @EnvironmentObject var model: AppModel

    private func status(_ count: Int) -> Text {
        if model.isDispatchPaused {
            return Text("^[\(count) transfer](inflect: true) waiting. Nothing new starts until you release the queue.")
        }
        guard count > 0 else { return Text("Nothing waiting") }
        if model.jobs.contains(where: { $0.isRunning && $0.phase != .queued }) {
            return Text("^[\(count) transfer](inflect: true) waiting. The next starts when one finishes.")
        }
        // Nothing is copying: an eject or a drive check holds the queue.
        return model.orphanRecoveryBlockedReason == nil
            ? Text("^[\(count) transfer](inflect: true) waiting for a drive being checked or ejected.")
            : Text("^[\(count) transfer](inflect: true) waiting.")
    }

    var body: some View {
        let count = model.queuedJobs.count
        HStack(spacing: 10) {
            Label {
                VStack(alignment: .leading, spacing: 1) {
                    // "Hold", not "Pause": Pause belongs to a running
                    // transfer now, and this only keeps new ones from starting.
                    Text(model.isDispatchPaused ? "Queue on hold" : "Queue")
                        .typeFont(.subheadline.weight(.semibold))
                        .foregroundStyle(model.isDispatchPaused ? Semantics.warningText : Semantics.runningText)
                    status(count)
                        .typeFont(Typo.evidenceQuiet)
                        .foregroundStyle(.secondary)
                }
            } icon: {
                Image(systemName: model.isDispatchPaused ? "pause.circle.fill" : "play.circle.fill")
                    .typeFont(.title3)
                    .foregroundStyle(model.isDispatchPaused ? Semantics.warningText : Semantics.runningText)
            }
            Spacer()
            Button {
                model.toggleDispatchPause()
            } label: {
                Label(model.isDispatchPaused ? "Release Queue" : "Hold Queue",
                      systemImage: model.isDispatchPaused ? "play.fill" : "hand.raised.fill")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .tint(model.isDispatchPaused ? Semantics.warningText : Semantics.runningText)
            .help(model.isDispatchPaused
                  ? "Let waiting transfers start again"
                  : "Keep waiting transfers from starting. Transfers already running carry on")
            .accessibilityLabel(model.isDispatchPaused ? "Release the queue" : "Hold the queue")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(model.isDispatchPaused
                    ? Semantics.warning.opacity(Semantics.wash)
                    : Semantics.running.opacity(Semantics.wash),
                    in: .rect(cornerRadius: 8))
    }
}

/// A settled card's actions. Equatable on the values it shows, so a job
/// update that changes none of them leaves the row, and its measured size,
/// alone. The closures are not compared; they act on the job at click time.
private struct ReceiptActionRow: View, Equatable {
    let jobID: UUID
    /// Names the card in the VoiceOver labels.
    let jobLabel: String
    let ejectLabel: String?
    let reportPaths: [String]
    let canRetry: Bool
    let isArchive: Bool
    let hasEvidence: Bool
    let recheckEarlier: Bool
    let copyAgain: Bool
    /// Why the last Retry click here was refused, shown on this card.
    let retryRefusal: String?
    let dismissRetryRefusal: () -> Void
    /// Why the last Eject Source click here was refused, shown on this card.
    let ejectRefusal: String?
    let dismissEjectRefusal: () -> Void
    /// Why the last report click here found nothing, shown on this card.
    let evidenceNote: String?
    let dismissEvidenceNote: () -> Void
    /// Runs the action on the first report that exists at click time.
    let withReport: (_ act: (String) -> Void) -> Void
    let eject: () -> Void
    let showEvidence: () -> Void
    let quickLook: (String) -> Void
    let retry: () -> Void

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.jobID == rhs.jobID && lhs.jobLabel == rhs.jobLabel && lhs.ejectLabel == rhs.ejectLabel
            && lhs.reportPaths == rhs.reportPaths && lhs.canRetry == rhs.canRetry
            && lhs.isArchive == rhs.isArchive
            && lhs.hasEvidence == rhs.hasEvidence
            && lhs.recheckEarlier == rhs.recheckEarlier && lhs.copyAgain == rhs.copyAgain
            && lhs.retryRefusal == rhs.retryRefusal && lhs.evidenceNote == rhs.evidenceNote
            && lhs.ejectRefusal == rhs.ejectRefusal
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            buttons
            if let ejectRefusal {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Label("Not ejected: \(ejectRefusal)", systemImage: "exclamationmark.triangle.fill")
                        .typeFont(Typo.safety)
                        .foregroundStyle(Semantics.warningText)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                    Button(action: dismissEjectRefusal) {
                        Image(systemName: "xmark")
                    }
                    .buttonStyle(HoverHighlightButtonStyle())
                    .foregroundStyle(.secondary)
                    .help("Dismiss this message")
                    .accessibilityLabel("Dismiss eject message")
                }
                .accessibilityElement(children: .contain)
            }
            if let retryRefusal {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Label(retryRefusal, systemImage: "exclamationmark.triangle.fill")
                        .typeFont(Typo.safety)
                        .foregroundStyle(Semantics.warningText)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                    Button(action: dismissRetryRefusal) {
                        Image(systemName: "xmark")
                            .imageScale(.small).frame(width: 18, height: 18).contentShape(Rectangle())
                    }
                    .buttonStyle(HoverHighlightButtonStyle())
                    .foregroundStyle(.secondary)
                    .help("Dismiss this message")
                    .accessibilityLabel("Dismiss retry message")
                }
                .accessibilityElement(children: .contain)
            }
            if let evidenceNote {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Label(evidenceNote, systemImage: "exclamationmark.triangle.fill")
                        .typeFont(Typo.safety)
                        .foregroundStyle(Semantics.warningText)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                    Button(action: dismissEvidenceNote) {
                        Image(systemName: "xmark")
                    }
                    .buttonStyle(HoverHighlightButtonStyle())
                    .foregroundStyle(.secondary)
                    .help("Dismiss this message")
                    .accessibilityLabel("Dismiss report message")
                }
                .accessibilityElement(children: .contain)
            }
        }
    }

    private var buttons: some View {
        // Four fixed-size controls want ~458pt; the 440pt center minimum
        // leaves ~384pt after card padding (codex + opus review of the
        // 2026-09-04 audit commit). Fall back to two rows rather than
        // overflow the card or truncate labels again.
        // No Dismiss button here: the card's close button in the header
        // does that, and the two said one thing twice, with Dismiss in the
        // row's first seat ahead of Eject and the report (2026-11-11).
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                ejectSourceButton
                openReportMenu
                evidenceButton
                stageRetryButton
            }
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    ejectSourceButton
                    openReportMenu
                }
                HStack(spacing: 8) {
                    evidenceButton
                    stageRetryButton
                }
            }
        }
    }

    @ViewBuilder
    private var ejectSourceButton: some View {
        if let ejectLabel {
            Button(action: eject) {
                Label("Eject Source", systemImage: "eject.fill")
            }
            .controlSize(.small)
            .fixedSize()
            .tint(Semantics.successText)
            .accessibilityLabel("Eject source \(ejectLabel)")
        }
    }

    @ViewBuilder
    private var evidenceButton: some View {
        // A refused copy saved nothing, so the button only led to a sheet
        // asking for a drive that was already connected.
        if hasEvidence {
            Button(action: showEvidence) {
                Label {
                    Text("View Checksums")
                } icon: {
                    // This symbol is taller than its neighbours' and would make
                    // the button taller too.
                    Image(systemName: "doc.text.magnifyingglass").frame(height: 12)
                }
            }
            .controlSize(.small)
            .fixedSize()
            .help("See the checksums, ASC MHL manifests and reports from this offload")
            .accessibilityLabel("View Checksums, \(jobLabel)")
        }
    }

    @ViewBuilder
    private var openReportMenu: some View {
        if let report = reportPaths.first {
            Menu {
                Button("Open Report") {
                    withReport { FinderEvidenceActions.openFileOrFolder($0) }
                }
                Button("Quick Look Report") {
                    withReport { quickLook($0) }
                }
                Button("Reveal in Finder") {
                    withReport { FinderEvidenceActions.revealInFinder($0) }
                }
                Button("Copy Report Path") {
                    FinderEvidenceActions.copyToPasteboard(report)
                }
            } label: {
                Label("Open Report", systemImage: "doc.text")
            } primaryAction: {
                withReport { FinderEvidenceActions.openFileOrFolder($0) }
            }
            .menuStyle(.button)
            .controlSize(.small)
            .fixedSize()
            .accessibilityLabel("Open Report, \(jobLabel)")
        }
    }

    @ViewBuilder
    private var stageRetryButton: some View {
        if canRetry {
            let title = JobHeaderBand.retryTitle(recheckEarlier: recheckEarlier, copyAgain: copyAgain, archive: isArchive)
            Button(action: retry) {
                Label(title, systemImage: isArchive ? "externaldrive" : "arrow.clockwise")
            }
            .controlSize(.small)
            .fixedSize()
            .accessibilityLabel("\(title), \(jobLabel)")
            .help(isArchive ? JobHeaderBand.archiveHelp : "Stage the original source and destinations. Click Start Offload to copy missing files and recheck existing copies with Full verification.")
        }
    }
}
