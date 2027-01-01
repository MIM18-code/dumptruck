import Foundation

/// Why a job failed and what to do next, in the operator's words. Display
/// only: the verdict, the counts and the stored messages stay the engine's.
struct JobFailure: Equatable {
    var headline: String
    var nextStep: String?
}

/// A destination the engine gave up on partway through a copy.
enum DroppedDestination: Equatable {
    case disconnected, readOnly

    /// "/Volumes/X/A001 stopped accepting files at C0003.MP4 (the drive was
    /// unplugged or its folder was moved). The files after it …". The root
    /// must be one of the job's own and the reason must be the engine's fixed
    /// ending: a drive or clip name can contain any of these words.
    static func parse(_ message: String, roots: [String]) -> (root: String, reason: DroppedDestination)? {
        guard let root = roots.filter({ message.hasPrefix($0 + " stopped accepting files at ") })
            .max(by: { $0.count < $1.count }) else { return nil }
        let tail = " The files after it were not copied to it."
        if message.hasSuffix(" (the drive was unplugged or its folder was moved)." + tail) { return (root, .disconnected) }
        if message.hasSuffix(" (the drive became read-only)." + tail) { return (root, .readOnly) }
        return nil
    }
}

extension Job {
    private static let noSpacePrefix = "not enough space on the drive holding "

    private var failureRoots: [String] { laneRoots.isEmpty ? destinations : laneRoots }

    /// The engine's refusal to start because a drive is too full.
    private var noSpaceMessage: String? {
        guard verdict == .failed else { return nil }
        return messages.first { $0.severity == .error && $0.text.hasPrefix(Self.noSpacePrefix) }?.text
    }

    var failureIsNoSpace: Bool { noSpaceMessage != nil }

    /// The destinations that were too full, among this job's own folders.
    private func tooFullRoots(_ message: String) -> [String] {
        let list = message.dropFirst(Self.noSpacePrefix.count)
        guard let end = list.range(of: ": this card needs", options: .backwards) else { return [] }
        let named = ", " + list[..<end.lowerBound] + ", "
        return failureRoots.filter { named.contains(", " + $0 + ", ") }
    }

    private static let unproven = "copy is not fully verified"

    /// Something went wrong that `faulty` destinations don't explain: a
    /// source change, another reason to keep the card, or an error that
    /// names none of them.
    private func otherProblems(than faulty: [String]) -> Bool {
        // Pulling a FAT, exFAT or HFS+ drive also trips the engine's write
        // watch, whose message names no drive. A drive it did withdraw has
        // failed files of its own, so it is already among `faulty`.
        let pulled = faulty.contains { droppedDestinations[$0] == .disconnected }
        return sourceMutatedAfterStart || emptyClipCount > 0
            || attentionBlockers.contains { $0 != Self.unproven }
            || messages.contains { message in
                message.severity == .error && !(pulled && message.text.contains(Self.watchTripped))
                    && (message.text.hasSuffix(Self.unsteadySource)
                        || !faulty.contains { names($0, in: message.text) })
            }
    }

    /// A full or lost destination explains the whole failure.
    var onlyDestinationsFailed: Bool {
        guard verdict == .failed, !cardGone else { return false }
        if let noSpaceMessage {
            // Refused before anything was read, so only a second error counts.
            return !sourceMutatedAfterStart
                && !messages.contains { $0.severity == .error && $0.text != noSpaceMessage }
        }
        return !droppedDestinations.isEmpty && !otherProblems(than: Array(droppedDestinations.keys))
    }

    /// Clips in the backup an archive read that are missing, no longer match
    /// their recorded checksum or read back differently. A folder that only
    /// gained clips, or a failed read, is not damage.
    var damagedArchiveClips: [String] {
        guard isArchive else { return [] }
        var clips: [String] = []
        for message in messages where message.severity == .error {
            let text = message.text
            var clip: Substring?
            if let end = text.range(of: " does not match the incoming ASC MHL (") {
                // "path could not be copied (path does not match ...)." or the bare reason.
                let lead = text[..<end.lowerBound]
                clip = lead.range(of: " could not be copied (").map { lead[..<$0.lowerBound] } ?? lead
            } else if let start = text.range(of: "Incoming ASC MHL: "),
                      let end = text.range(of: " is missing or has changed size.", options: .backwards),
                      start.upperBound < end.lowerBound {
                clip = text[start.upperBound..<end.lowerBound]
            } else if let end = text.range(of: " " + Self.unsteadySource) {
                clip = text[..<end.lowerBound]
            }
            if let clip, !clips.contains(String(clip)) { clips.append(String(clip)) }
        }
        return clips
    }

    /// An archive that failed because of the backup it read, not its own drive.
    private var archiveSourceAtFault: Bool {
        guard isArchive, verdict == .failed, !stoppedByOperator, !cardGone else { return false }
        return messages.contains { message in
            message.severity == .error && !failureRoots.contains { names($0, in: message.text) }
                && !message.text.contains(Self.watchTripped)
                && (filesFailed > 0 || Self.archiveSourceErrors.contains { message.text.contains($0) })
        }
    }

    private static let archiveSourceChanged = "The archive source differs from its original offload receipt."
    /// Refusals the engine makes while listing the backup, before any file fails.
    private static let archiveSourceErrors = [archiveSourceChanged, "ncoming ASC MHL", "cannot stat source file ", "source traversal failed at "]
    private static let watchTripped = "A backup file changed during the check. No copies on that volume count."
    static let checksumListFailed = "The checksum list could not be saved to "
    private static let unsteadySource = "read differently twice from the card. The card or reader may be failing."
    static let cardRemoved = "The card was removed or stopped responding "
    static let beforeStart = "before the copy started."

    /// Whether the engine's text names this destination. A clip path can hold
    /// the same letters, so the path has to start a word. "A001" and
    /// "A001 Archive" can both be destinations: the longer one owns the text.
    private func names(_ root: String, in text: String) -> Bool {
        let longer = failureRoots.filter { $0 != root && $0.hasPrefix(root) }
        var rest = text[...]
        while let hit = rest.range(of: root) {
            if hit.lowerBound == text.startIndex || " (".contains(text[text.index(before: hit.lowerBound)]),
               !longer.contains(where: { text[hit.lowerBound...].hasPrefix($0) }) { return true }
            rest = text[hit.upperBound...]
        }
        return false
    }

    /// How one destination ended when the job as a whole failed. One bad
    /// drive used to paint the good one red too.
    enum FailedJobLane: Equatable { case atFault, verified, notStarted, unfinished }

    func failedJobLane(_ root: String) -> FailedJobLane {
        let p = destProgress[root] ?? DestProgress()
        if p.filesFailed > 0 || droppedDestinations[root] != nil { return .atFault }
        if let noSpaceMessage {
            return tooFullRoots(noSpaceMessage).contains(root) ? .atFault : .notStarted
        }
        if restoredInterrupted { return .unfinished }
        // Green only for a lane whose every file was read back and matched
        // this run, when the engine finished and blamed other lanes only.
        // Its last event also withdraws copies that changed after their check.
        let others = laneRoots.filter { lane in
            lane != root && (droppedDestinations[lane] != nil || (destProgress[lane]?.filesFailed ?? 0) > 0
                || messages.contains { $0.severity == .error && $0.text.hasPrefix(Self.checksumListFailed + lane + " (") })
        }
        if sawOffloadComplete, filesTotal > 0, p.filesVerified == filesTotal, p.sizeOnly == 0, !others.isEmpty,
           wipeBlockers.contains(Self.unproven), !otherProblems(than: others),
           !messages.contains(where: { $0.severity == .error && names(root, in: $0.text) }) {
            return .verified
        }
        return .atFault
    }

    /// The same card went to the same drives in a later job that verified.
    /// This says only that a newer job exists: the saved record can't prove
    /// both runs held the same clips, because a card can be cleared and
    /// reused without being formatted. A repeated archive gets a new folder
    /// on the same drive and may read another copy, so it is matched by roll
    /// and drive. It never answers a problem with the backup this one read.
    func wasRepeated(by later: Job) -> Bool {
        guard later.id != id, later.createdDate > createdDate, later.label == label, later.isArchive == isArchive,
              later.verdict == .safeToWipe || later.verdict == .verifiedKeepCard,
              !later.verifiedNeedsAttention, later.destinationAuthorityWithdrawn == nil,
              let plan = launchPlanSnapshot, let other = later.launchPlanSnapshot else { return false }
        if isArchive {
            // Job History drops late messages from a noisy run, and with them
            // what was wrong with the source.
            return archiveSourceNote == nil
                && !messages.contains { $0.severity == .error && $0.text.contains(JobJournalRecord.droppedMessagesNote) }
                && plan.shoot?.parentRun == other.shoot?.parentRun
                && plan.rawRoots == other.rawRoots && plan.rootVolumeUUIDs == other.rootVolumeUUIDs
                // Two network shares can take turns at one path with no ID.
                && (!plan.rootVolumeUUIDs.contains(nil) || plan.rootFileIDs == other.rootFileIDs)
        }
        guard let card = plan.sourceVolumeUUID, other.sourceVolumeUUID == card, other.src == plan.src,
              plan.destinations.count == plan.rootVolumeUUIDs.count,
              other.destinations.count == other.rootVolumeUUIDs.count else { return false }
        let used = Array(zip(other.destinations, other.rootVolumeUUIDs))
        return zip(plan.destinations, plan.rootVolumeUUIDs).allSatisfy { path, uuid in
            used.contains { $0.0 == path && $0.1 == uuid }
        }
    }

    var repeatedLine: String {
        (isArchive ? "This archive copy was made" : "This card was copied") + " again later. See the newer job for its result."
    }

    /// Nothing was saved for this job, so there are no checksums to view.
    var recordedNothing: Bool {
        verdict == .failed && manifestPaths.isEmpty && reportPaths.isEmpty && reportPath == nil
            && receiptPath == nil && verifiedFileHashes.isEmpty
            && !destProgress.values.contains { $0.completionBytes > 0 }
    }

    /// The engine sends this as a warning after the clip's own error.
    var cardGone: Bool { messages.contains { $0.severity == .warning && $0.text.hasPrefix(Self.cardRemoved) } }

    /// An archive reads one of the drives, not the card.
    private var sourceName: String {
        guard isArchive else { return "the card" }
        guard sourcePath.hasPrefix("/Volumes/"), let drive = sourcePath.split(separator: "/").dropFirst().first
        else { return "the source folder" }
        return String(drive)
    }

    private var restoreSource: String {
        (sourceName == "the source folder" ? "Restore " : "Reconnect ") + sourceName
    }

    /// The queue's note for an archive whose source backup is in doubt.
    var archiveSourceNote: String? {
        guard !damagedArchiveClips.isEmpty || archiveSourceAtFault else { return nil }
        return failure(canRetry: false).map { "\($0.headline) \($0.nextStep ?? "")" }
    }

    /// What to fix before an archive copy is tried again. That starts a new
    /// copy, so the job card's "copy the rest" would be wrong.
    func archiveFix(driveGone: Bool) -> String? {
        let lost = droppedDestinations.values.contains(.disconnected)
        if cardGone {
            return restoreSource + (lost || driveGone ? " and the archive drive"
                : failureIsNoSpace ? " and free up space on the archive drive"
                : droppedDestinations.isEmpty ? "" : " and make the archive drive writable")
        }
        if failureIsNoSpace { return "Free up space on it" }
        return lost ? "Reconnect it" : droppedDestinations.isEmpty ? nil : "Make it writable"
    }

    /// `canRetry`: the card shows a Retry button to point at.
    func failure(canRetry: Bool) -> JobFailure? {
        guard var failure = cardFailure(canRetry: canRetry) else { return nil }
        let clips = damagedArchiveClips
        if !clips.isEmpty || archiveSourceAtFault {
            let place = sourceName, on = place == "the source folder" ? "in" : "on"
            if !clips.isEmpty {
                let what = clips.count == 1 ? (clips[0] as NSString).lastPathComponent : "\(clips.count) files"
                failure.headline = "\(what) \(on) \(place) \(clips.count > 1 ? "don't" : "doesn't") match the original offload."
            } else if messages.contains(where: { $0.severity == .error && $0.text.contains(Self.archiveSourceChanged) }) {
                failure.headline = "The backup \(on) \(place) has changed since the original offload."
            }
            failure.nextStep = "Keep the card. Check \(place) with Verify Old Copies."
            return failure
        }
        // An archive is tried again from its own list, as a new copy.
        if isArchive, failure.nextStep != nil {
            failure.nextStep = (archiveFix(driveGone: false).map { $0 + ", then choose Retry" } ?? "Choose Retry")
                + " in Shoot Day > Backup queue."
        }
        return failure
    }

    private func cardFailure(canRetry: Bool) -> JobFailure? {
        guard verdict == .failed else { return nil }
        let finish = canRetry ? "Choose Retry to copy the rest." : nil
        let dropped = failureRoots.filter { droppedDestinations[$0] != nil }
        let source = sourceName, start = source.prefix(4) == "the " ? "The " + source.dropFirst(4) : source
        if !dropped.isEmpty, !stoppedByOperator {
            let gone = failureNames(dropped.filter { droppedDestinations[$0] == .disconnected })
            let locked = failureNames(dropped.filter { droppedDestinations[$0] == .readOnly })
            // The engine can't tell an unplugged drive from a moved folder.
            let left = "\(Self.joined(gone)) disconnected"
            let moved = gone.count == 1 ? "its folder" : "their folders"
            var headline: String, fix: String
            if locked.isEmpty {
                headline = "\(left), or \(moved) moved, before the copy finished."
                fix = gone.count == 1 ? "Reconnect it or put the folder back." : "Reconnect them or put the folders back."
            } else if gone.isEmpty {
                headline = "\(Self.joined(locked)) became read-only before the copy finished."
                fix = "Make \(locked.count == 1 ? "it" : "them") writable."
            } else {
                headline = "Before the copy finished, \(left) or \(moved) moved, and \(Self.joined(locked)) became read-only."
                fix = "Reconnect \(Self.joined(gone)) or put \(moved) back, and make \(Self.joined(locked)) writable."
            }
            if cardGone {
                headline = "\(start) also stopped responding. " + headline
                fix = "\(restoreSource). " + fix
            } else if otherProblems(than: dropped) {
                headline += " See this job's messages for other problems."
            }
            return JobFailure(headline: headline,
                              nextStep: canRetry ? fix + " Then choose Retry to copy the rest." : nil)
        }
        if let message = noSpaceMessage {
            let names = failureNames(tooFullRoots(message))
            let subject = names.isEmpty ? "A destination" : Self.joined(names)
            var facts = message.range(of: ": this card needs", options: .backwards)
                .map { (isArchive ? "This roll needs" : "This card needs") + message[$0.upperBound...] } ?? ""
            var next: String?
            if let advice = facts.range(of: " Free some space or choose a bigger drive.") {
                facts.removeSubrange(advice)
                next = canRetry ? "Free some space and choose Retry, or use a bigger drive."
                    : "Free some space or use a bigger drive."
            }
            facts = facts.replacingOccurrences(of: " including a small safety margin, and", with: " (including a small safety margin), and")
                .replacingOccurrences(of: "Nothing was written.", with: "Nothing was copied.")
            return JobFailure(headline: "\(subject) \(names.count > 1 ? "don't" : "doesn't") have enough space."
                              + (facts.isEmpty ? "" : " " + facts), nextStep: next)
        }
        if cardGone, !stoppedByOperator {
            if messages.contains(where: { $0.text == Self.cardRemoved + Self.beforeStart }) {
                return JobFailure(headline: "\(start) was removed before this copy started. Nothing was copied.",
                                  nextStep: canRetry ? "\(restoreSource), then choose Retry." : nil)
            }
            return JobFailure(headline: "\(start) was removed or stopped responding before the copy finished.",
                              nextStep: canRetry ? "\(restoreSource). Then choose Retry to copy the rest." : nil)
        }
        guard let first = messages.first(where: { $0.severity == .error })?.text else { return nil }
        if first.hasPrefix("Dumptruck was relaunched before this transfer finished") {
            return JobFailure(headline: "Dumptruck closed before this copy finished.", nextStep: finish)
        }
        let headline = plainFileError(first
            .replacingOccurrences(of: " " + Verdict.failed.displayLine, with: ""))
        return JobFailure(headline: headline,
                          nextStep: stoppedByOperator || filesFailed > 0 ? finish : nil)
    }

    private static func joined(_ names: [String]) -> String {
        guard names.count > 2, let last = names.last else { return names.joined(separator: " and ") }
        return names.dropLast().joined(separator: ", ") + " and " + last
    }

    /// Drive names, or for a folder on this Mac the folder that was picked
    /// rather than the card folder made inside it. Two picked folders with
    /// the same name keep their parent, so both can be told apart.
    private func failureNames(_ roots: [String]) -> [String] {
        // The plan keeps what was picked beside the folder made from it.
        let picks = launchPlanSnapshot.map { $0.rawRoots.count == $0.destinations.count
            ? Array(zip($0.destinations, $0.rawRoots)) : [] } ?? []
        func picked(_ root: String) -> String {
            let made = destinations.filter { pathIsAtOrInsideLexically(root, root: $0) }.max { $0.count < $1.count }
                ?? (root as NSString).deletingLastPathComponent
            return picks.first { $0.0 == made }?.1 ?? made
        }
        func short(_ path: String) -> String {
            path.hasPrefix("/Volumes/") ? endpointName(path) : (path as NSString).lastPathComponent
        }
        let all = Set(failureRoots.map(picked))
        var seen = Set<String>()
        return roots.map { root in
            let path = picked(root), name = short(path)
            guard !path.hasPrefix("/Volumes/"), all.contains(where: { $0 != path && short($0) == name }) else { return name }
            return (((path as NSString).deletingLastPathComponent as NSString).lastPathComponent as NSString)
                .appendingPathComponent(name)
        }.filter { seen.insert($0).inserted }
    }

    /// "CLIP/C0101.MP4 -> /Volumes/X/A001: [Errno 5] Input/output error" is
    /// the engine's own wording for a write that failed.
    func plainFileError(_ text: String) -> String {
        for root in failureRoots {
            guard let mark = text.range(of: " -> \(root): [Errno "),
                  let close = text.range(of: "] ", range: mark.upperBound..<text.endIndex),
                  text[mark.upperBound..<close.lowerBound].allSatisfy(\.isNumber) else { continue }
            let clip = (String(text[..<mark.lowerBound]) as NSString).lastPathComponent
            // Python adds the quoted path after the reason.
            var why = String(text[close.upperBound...])
            if let path = why.range(of: ": '") { why = String(why[..<path.lowerBound]) }
            return "\(clip) couldn't be copied to \(failureNames([root]).first ?? root) (\(why.prefix(1).lowercased() + why.dropFirst()))."
        }
        return text
    }

    /// The count line under the lanes. "0 copied, 12 FAILED" sat beside a
    /// drive with all 12 files verified, because a file counts as copied
    /// only once every drive has it.
    static func failedCountLine(for job: Job) -> String? {
        // Only when every file was settled and every good one was read back.
        // A run that ended early leaves files it never reached.
        guard job.filesFailed > 0, job.laneRoots.count > 1, job.trustedPrior == 0,
              // Subtraction, not a sum: a damaged history can hold any number.
              job.filesFailed <= job.filesTotal, job.filesCopied >= 0,
              job.filesCopied <= job.filesTotal - job.filesFailed,
              job.filesSkipped == job.filesTotal - job.filesFailed - job.filesCopied,
              job.destProgress.values.allSatisfy({ $0.sizeOnly == 0 && $0.filesTrusted == 0 }),
              job.destProgress.values.contains(where: { $0.completionBytes > 0 && $0.filesFailed < job.filesFailed })
        else { return nil }
        return "\(job.filesFailed.formatted()) of \(fileCount(job.filesTotal)) not verified on every drive"
    }
}
