import SwiftUI

/// One-click eject for verified-safe volumes; anything less routes to the
/// warning sheet. Semantics unchanged from the sidebar era.
struct EjectControl: View {
    @EnvironmentObject var model: AppModel
    let volume: Volume
    @Binding var forceEjectTarget: Volume?
    /// This control's identity: the model records which control was
    /// clicked last for a mount, and only that one shows the reason.
    @State private var controlID = UUID()

    var body: some View {
        control
            // A refused eject says why on the button that was clicked, not
            // only in the window banner (no silent buttons, 2026-11-19).
            .popover(isPresented: Binding(
                get: { model.showsEjectRefusal(volume, control: controlID) },
                set: { if !$0 { model.dismissEjectRefusal(volume) } }),
                     arrowEdge: .bottom) {
                Label("\(volume.name) was not ejected: \(model.ejectRefusal(for: volume) ?? "")",
                      systemImage: "eject.circle")
                    .typeFont(.callout)
                    .foregroundStyle(Semantics.dangerText)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: 300, alignment: .leading)
                    .padding(12)
            }
    }

    @ViewBuilder private var control: some View {
        if model.offersEject(volume) {
            let state = model.ejectState(volume)
            if state.oneClick {
                Button {
                    // Re-check on the click: a source-tree event can retire a
                    // verdict between SwiftUI rendering this branch and the
                    // operator pressing the control.
                    if model.canEject(volume) || model.ejectIsHarmless(volume) {
                        model.eject(volume, from: controlID)
                    } else {
                        model.armForceEject(volume, control: controlID)
                        forceEjectTarget = volume
                    }
                } label: { Image(systemName: "eject") }
                    .buttonStyle(HoverHighlightButtonStyle())
                    .help(oneClickHelp(state.hold))
                    .accessibilityLabel(state.hold?.keepReminder.map { "Eject \(volume.name). \($0)" }
                                        ?? "Eject \(volume.name)")
            } else {
                let reason = state.hold?.summary ?? "Eject asks first"
                Button { model.armForceEject(volume, control: controlID); forceEjectTarget = volume } label: {
                    Image(systemName: "eject")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(HoverHighlightButtonStyle())
                .help(reason)
                .accessibilityLabel("Eject \(volume.name): \(reason)")
            }
        }
    }

    /// Ejecting a backup drive is ordinary at wrap, but it ends the live
    /// watch that keeps a card's SAFE TO WIPE current. Say so before the
    /// click, not after (Joshua, 2026-09-28). A card verified but not safe
    /// to clear ejects on one click too, so the tooltip says to keep it.
    private func oneClickHelp(_ hold: AppModel.EjectHold?) -> String {
        var parts = ["Eject."]
        if let reminder = hold?.keepReminder { parts.append(reminder) }
        let labels = model.forDisplay { model.safeWatchesEndedByEjecting(volume) }
        if let first = labels.first {
            let more = labels.count > 1 ? " and \(labels.count - 1) more" : ""
            parts.append("Ends SAFE TO CLEAR status for \(first)\(more).")
        }
        return parts.count == 1 ? "Eject" : parts.joined(separator: " ")
    }
}

/// The warning sheet. It names the real reason one-click eject was withheld
/// (AppModel.ejectHold), the job behind it, and what ejecting now means.
/// It used to demand the volume's name typed back (Joshua, 2026-09-21:
/// "a warning, not homework"). When ejecting would risk a copy, Force Eject
/// owns no key, so the destructive choice is always a deliberate click
/// (Opus GUI audit 2026-08-19, finding b). When the copy is already proven
/// and only the wipe is on hold, ejecting is ordinary and Return takes it.
/// A card never offloaded ejects with a plain click and no key, and so does
/// a card whose SAFE verdict is stale or still being re-checked: ejecting a
/// card never damages a copy, the risk is only in wiping it later.
/// Return stays off those so the keep-the-card line gets read.
struct ForceEjectSheet: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    let volume: Volume
    /// Set on the Stop Transfer click so the button turns to Stopping… at
    /// once; the job's own flag is not published to this view.
    @State private var stoppingJobID: UUID?

    var body: some View {
        // Read once per render: ejectHold walks every job and resolves paths.
        let hold = model.ejectHold(volume)
        let risky = Self.ejectIsRisky(hold)
        VStack(alignment: .leading, spacing: 14) {
            Label(title(hold), systemImage: "exclamationmark.triangle.fill")
                .typeFont(.title3.weight(.semibold))
                .foregroundStyle(risky ? Semantics.dangerText : Semantics.warningText)
            Text(message(hold))
                .typeFont(.callout)
                .fixedSize(horizontal: false, vertical: true)
            if case .verifiedNotSafe(let job, false) = hold, !job.wipeBlockers.isEmpty {
                // Every blocker: "the reasons below" must not hide one.
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(job.wipeBlockers, id: \.self) { blocker in
                        // The same plain words the card shows for each reason.
                        Text("• " + Job.plainWipeBlocker(blocker))
                    }
                }
                .typeFont(Typo.evidence)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            }
            if let job = hold?.job {
                Label(infoLine(hold, job: job), systemImage: "info.circle")
                    .typeFont(Typo.evidence)
                    .foregroundStyle(.secondary)
            }
            HStack {
                Spacer()
                Button("Cancel") { _ = model.takeForceEjectInitiator(volume); dismiss() }
                    .keyboardShortcut(.cancelAction)
                if case .transferRunning(let job, _) = hold, model.enginePID(for: job) != nil {
                    // A live engine keeps the volume open, so macOS refuses
                    // any eject. Offer the step that works: stop it, and this
                    // sheet turns into the unverified-card eject.
                    let stopping = job.stopRequested || stoppingJobID == job.id
                    Button(stopping ? "Stopping…" : "Stop Transfer", role: .destructive) {
                        stoppingJobID = job.id
                        model.stop(job: job)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(Semantics.dangerProminent)
                    .disabled(stopping)
                } else if risky {
                    Button("Force Eject", role: .destructive) { ejectNow(hold) }
                        .buttonStyle(.borderedProminent)
                        .tint(Semantics.dangerProminent)
                } else if case .verifiedNotSafe = hold {
                    Button("Eject") { ejectNow(hold) }
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.defaultAction)
                } else {
                    Button("Eject") { ejectNow(hold) }
                        .buttonStyle(.borderedProminent)
                }
            }
        }
        .padding(24)
        .frame(width: 460)
    }

    private static func ejectIsRisky(_ hold: AppModel.EjectHold?) -> Bool {
        EjectSheetText.isRisky(hold)
    }

    private func infoLine(_ hold: AppModel.EjectHold?, job: Job) -> String {
        EjectSheetText.infoLine(hold, job: job)
    }

    private func title(_ hold: AppModel.EjectHold?) -> String {
        EjectSheetText.title(hold, volumeName: volume.name)
    }

    private func message(_ hold: AppModel.EjectHold?) -> AttributedString {
        let text = EjectSheetText.markdown(hold, volumeName: volume.name)
        return (try? AttributedString(markdown: text)) ?? AttributedString(text)
    }

    private func ejectNow(_ displayedHold: AppModel.EjectHold?) {
        // The confirmation applies to the warning shown in the sheet.
        model.eject(volume, from: model.takeForceEjectInitiator(volume),
                    approval: displayedHold.map(AppModel.EjectApproval.confirmed) ?? .oneClick)
        dismiss()
    }
}

/// The warning sheet's words, outside the view so the control socket
/// (ControlInterface.swift) answers an agent with the same text the sheet
/// shows a person.
enum EjectSheetText {
    /// Ejecting a card whose copy is proven, one never offloaded, or one
    /// whose SAFE verdict is stale or still being re-checked cannot damage
    /// any copy: the card is only read. Everything else can.
    static func isRisky(_ hold: AppModel.EjectHold?) -> Bool {
        switch hold {
        case .verifiedNotSafe, .notOffloaded, .verdictNotCurrent,
             .destinationCheckPending, .none: return false
        default: return true
        }
    }

    static func infoLine(_ hold: AppModel.EjectHold?, job: Job) -> String {
        let state: String
        if job.isRunning {
            state = job.activityText
        } else if case .verdictNotCurrent = hold {
            // Its SAFE line is history here, not the card's current state.
            state = "marked \(job.verdict.displayLine) earlier, no longer current"
        } else if case .destinationCheckPending = hold {
            // A bare "SAFE TO WIPE" here would contradict "don't wipe yet".
            state = "copies still being re-checked"
        } else {
            state = job.verdict.displayLine
        }
        return "\(job.label): \(state)"
            + (job.filesFailed > 0 ? ", \(job.filesFailed.formatted()) failed \(job.filesFailed == 1 ? "file" : "files")" : "")
    }

    /// What the job behind a transferRunning hold is doing. Queued and
    /// paused jobs count as running, and a restored job from an interrupted
    /// run holds too, so "being copied right now" fits only some of them.
    enum RunKind { case orphan, queued, paused, active }

    static func runKind(_ job: Job) -> RunKind {
        if !job.isRunning { return .orphan }
        if job.phase == .queued { return .queued }
        if job.isPaused { return .paused }
        return .active
    }

    static func title(_ hold: AppModel.EjectHold?, volumeName: String) -> String {
        switch hold {
        case .transferRunning(let job, let asSource):
            switch runKind(job) {
            case .queued:
                return asSource ? "Eject a card that is queued to copy?"
                    : "Eject a destination a queued job will write to?"
            case .orphan:
                return asSource ? "Eject a card from an interrupted run?"
                    : "Eject a destination from an interrupted run?"
            case .active, .paused:
                return asSource ? "Eject a card mid-transfer?" : "Eject a destination mid-job?"
            }
        case .copiesUnverified(_, let asSource):
            return asSource ? "Eject an UNVERIFIED card?" : "Eject a drive holding unverified copies?"
        case .custodyDamaged:
            return "A copy of this card was found damaged"
        case .verifiedNotSafe(_, let singleDrive):
            return singleDrive ? "Backed up to one drive only" : "Verified, but not yet safe to clear"
        case .verdictNotCurrent:
            return "Verdict no longer covers this card"
        case .destinationCheckPending:
            return "Still re-checking the copies"
        case .notOffloaded:
            return "Eject a card that hasn't been offloaded?"
        case .journalUnavailable:
            return "Eject without a saved verdict?"
        case .none:
            return "Eject \(volumeName)?"
        }
    }

    /// The sheet's message as markdown. The control socket strips the
    /// markup and returns the same words (`plain`).
    static func markdown(_ hold: AppModel.EjectHold?, volumeName: String) -> String {
        let name = "**\(Self.escaped(volumeName))**"
        let text: String
        switch hold {
        case .transferRunning(let job, true):
            let label = "**\(Self.escaped(job.label))**"
            switch runKind(job) {
            case .active:
                text = "\(name) is being copied right now. The copy keeps the card open, so macOS will refuse to eject it until you stop the transfer. Stop the transfer, then eject. Nothing on the card is changed."
            case .queued:
                text = "\(label) is queued to copy from \(name) and has not started. If you eject now, it will fail when its turn comes. Nothing on the card is changed."
            case .paused:
                text = "\(label) is paused on \(name). The paused copy still has the card open, so macOS will refuse to eject it. Stop the transfer first."
            case .orphan:
                text = "An earlier copy of \(name) was interrupted and may still have the card open. If macOS refuses the eject, wait a minute and try again. Nothing on the card is changed."
            }
        case .transferRunning(let job, false):
            let label = "**\(Self.escaped(job.label))**"
            switch runKind(job) {
            case .active:
                text = "A transfer is still writing or verifying copies on \(name). The copy keeps the drive open, so macOS will refuse to eject it until you stop the transfer. Stop the transfer, then eject. The source card itself is untouched."
            case .queued:
                text = "\(label) is queued to write to \(name) and has not started. If you eject now, it will fail when its turn comes. The source card itself is untouched."
            case .paused:
                text = "\(label) is paused while writing to \(name). The paused copy still has the drive open, so macOS will refuse to eject it. Stop the transfer first. The source card itself is untouched."
            case .orphan:
                text = "An earlier copy to \(name) was interrupted and may still have the drive open. If macOS refuses the eject, wait a minute and try again. The source card itself is untouched."
            }
        case .copiesUnverified(_, true):
            text = "Verification has not completed for \(name). Ejecting now means the copy is **not proven**. If you clear this card, footage may be unrecoverable."
        case .copiesUnverified(let job, false):
            text = "No transfer is running. **\(Self.escaped(job.label))** ended \(job.verdict.displayLine) with copies on \(name), so those copies are not proven. The source card itself is untouched."
        case .custodyDamaged:
            text = "A later check of the copies (Verify Old Copies) found damage in a copy of \(name). This card may now be the only good copy. **Keep it and don't format it** until the copy is replaced and verified."
        case .verifiedNotSafe(_, true):
            text = "\(name) is verified, but its footage is on only one drive. That copy is good; one copy is not a backup. Eject if you like, but **keep this card and don't format it** until a second drive holds a verified copy."
        case .verifiedNotSafe(_, false):
            text = "\(name) is verified, but not yet safe to clear, for the reasons below. Eject if you like, but **keep this card and don't format it** for now."
        case .verdictNotCurrent(let job):
            let why = job.destinationAuthorityWithdrawn.map { " (\(Self.escaped($0)))" } ?? ""
            text = "**\(Self.escaped(job.label))** was marked \(Job.Verdict.safeToWipe.displayLine), but that verdict no longer covers the card mounted now: it was re-staged, changed, or a copy moved since\(why). Treat it as unverified and keep the card."
        case .destinationCheckPending:
            text = "Dumptruck is still re-checking the copies. Ejecting the card is fine; **don't clear it** until the check finishes."
        case .notOffloaded:
            text = "\(name) is staged as a source, but nothing has been copied from it yet. Ejecting takes it off the job; nothing on the card changes."
        case .journalUnavailable:
            text = "The job history couldn't be saved, so no verdict for \(name) is saved. Treat its copies as unverified and keep the card."
        case .none:
            text = "\(name) is not in use by any transfer."
        }
        return text
    }

    static func plain(_ hold: AppModel.EjectHold?, volumeName: String) -> String {
        let text = markdown(hold, volumeName: volumeName)
        guard let attributed = try? AttributedString(markdown: text) else { return text }
        return String(attributed.characters)
    }

    /// Card names and labels are operator text: an underscore or asterisk in
    /// "A_CAM_001" must not turn into emphasis inside the markdown above, and
    /// edge spaces would stop `**…**` from rendering bold at all.
    private static func escaped(_ raw: String) -> String {
        var out = ""
        for ch in raw.trimmingCharacters(in: .whitespaces) {
            if "\\`*_[]<>#!~".contains(ch) { out.append("\\") }
            out.append(ch)
        }
        return out
    }
}
