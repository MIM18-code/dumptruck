import Foundation

/// A failed card says what went wrong and what to do, and blames only the
/// drive that failed.
package enum JobFailureCheck {
    static func require(_ condition: @autoclosure () -> Bool, _ message: String) {
        guard condition() else { fatalError(message) }
    }

    @MainActor
    package static func run() async throws {
        let good = "/Volumes/BACKUP/A001", bad = "/Volumes/SHUTTLE/A001"
        func failedJob() -> Job {
            let job = Job(label: "A001", sourcePath: "/Volumes/CARD", destinations: [good, bad])
            job.laneRoots = [good, bad]
            job.filesTotal = 3
            job.phase = .failed
            job.sawOffloadComplete = true
            job.wipeBlockers = ["copy is not fully verified", "copies span only 1 known physical device(s); 2+ required"]
            return job
        }

        // One drive pulled mid-copy.
        let pulled = failedJob()
        for i in 0..<3 {
            pulled.recordDestinationStatus(root: good, status: "verified", bytes: 100)
            pulled.recordDestinationStatus(root: bad, status: i == 0 ? "verified" : "failed", bytes: 100)
        }
        pulled.filesFailed = 2
        pulled.filesCopied = 1
        pulled.warn("\(bad) stopped accepting files at CLIP/C0002.MP4 (the drive was unplugged or its folder "
                    + "was moved). The files after it were not copied to it.")
        pulled.error("CLIP/C0002.MP4 -> \(bad): [Errno 5] Input/output error")
        require(pulled.droppedDestinations == [bad: .disconnected], "the pulled drive was not noted")
        require(pulled.failure(canRetry: true) == JobFailure(
                    headline: "SHUTTLE disconnected, or its folder moved, before the copy finished.",
                    nextStep: "Reconnect it or put the folder back. Then choose Retry to copy the rest."),
                "pulled drive: \(String(describing: pulled.failure(canRetry: true)))")
        require(pulled.failure(canRetry: false)?.nextStep == nil, "no Retry button, no advice to press it")
        require(pulled.failedJobLane(good) == .verified && pulled.failedJobLane(bad) == .atFault,
                "the good drive took the blame for the pulled one")
        require(Job.failedCountLine(for: pulled) == "2 of 3 files not verified on every drive",
                "count line: \(Job.failedCountLine(for: pulled) ?? "nil")")
        require(!pulled.recordedNothing, "a verified copy has checksums to view")

        // Restored from the journal, the same facts come from the messages.
        let restored = failedJob()
        restored.replaceMessages(pulled.messages)
        require(restored.droppedDestinations == [bad: .disconnected], "a restored card forgot the pulled drive")

        // The write watch trips when a FAT or HFS+ drive is pulled, and its
        // message names no drive. That is not a second problem.
        pulled.error("(backup) could not be copied (A backup file changed during the check. No copies on that volume count. "
                     + "Keep the card and verify the copies again.).")
        require(pulled.failedJobLane(good) == .verified
                && pulled.failure(canRetry: true)?.headline.contains("other problems") == false,
                "the write watch message blamed the good drive")

        // A drive pulled after its last clip gets no "stopped accepting
        // files" warning. The engine names it, then withdraws its copies.
        func lateLoss(archive: Bool, path: String, why: String) throws -> Job {
            let job = failedJob()
            if archive {
                job.laneRoots = [bad]
                job.launchPlanSnapshot = JournalLaunchPlan(
                    src: good, rawRoots: ["/Volumes/SHUTTLE"], destinations: ["/Volumes/SHUTTLE"], args: [], enginePython: "",
                    engineRoot: "", sourceVolumeUUID: nil, rootVolumeUUIDs: [nil], sourceFileID: nil, rootFileIDs: [nil],
                    mirroredFolder: "", organizationFolder: "", cardLabel: "A001",
                    shoot: ShootContext(project: "", day: "2026-12-31", rules: ClearanceRules(), parentRun: UUID()))
            }
            for root in job.laneRoots {
                for _ in 0..<3 { job.recordDestinationStatus(root: root, status: "verified", bytes: 100) }
            }
            require(AppModel.apply(event: ["event": "file_failed", "path": path, "destination": bad, "error": why], to: job),
                    "the engine's late failure was refused")
            job.withdrawDestinations([bad])
            return job
        }
        let changed = "A backup file changed during the check. No copies on that volume count. Keep the card and verify the copies again."
        for (path, why) in [("(manifest)", "destination changed while writing checksums"), ("(backup)", changed)] {
            let job = try lateLoss(archive: false, path: path, why: why)
            require(job.failedJobLane(good) == .verified && job.failedJobLane(bad) == .atFault
                    && job.failure(canRetry: true)?.headline.contains(bad) == true
                    && job.failure(canRetry: true)?.headline.contains(path) == false,
                    "\(path): a drive lost at the end took the good one with it: \(String(describing: job.failure(canRetry: true)))")
            let copy = try lateLoss(archive: true, path: path, why: why)
            require(copy.isArchive && copy.archiveSourceNote == nil
                    && copy.failure(canRetry: true)?.nextStep == "Choose Retry in Shoot Day > Backup queue.",
                    "\(path): a lost archive drive blamed the backup it read: \(String(describing: copy.failure(canRetry: true)))")
        }

        // A full drive can refuse the checksum list after its clips verified.
        let unlistedDrive = failedJob()
        for root in [good, bad] {
            for _ in 0..<3 { unlistedDrive.recordDestinationStatus(root: root, status: "verified", bytes: 100) }
        }
        require(AppModel.apply(event: ["event": "file_failed", "path": "(manifest)", "destination": bad,
                                       "error": "[Errno 28] No space left on device"], to: unlistedDrive)
                && unlistedDrive.failedJobLane(good) == .verified && unlistedDrive.failedJobLane(bad) == .atFault,
                "a drive that refused its checksum list took the good one with it")

        // The engine died before its final report, which is what withdraws a
        // copy that changed. No drive may stay green.
        let cut = failedJob()
        for i in 0..<3 {
            cut.recordDestinationStatus(root: good, status: "verified", bytes: 100)
            cut.recordDestinationStatus(root: bad, status: i == 0 ? "verified" : "failed", bytes: 100)
        }
        cut.warn("\(bad) stopped accepting files at CLIP/C0002.MP4 (the drive was unplugged or its folder "
                 + "was moved). The files after it were not copied to it.")
        cut.error("CLIP/C0002.MP4 -> \(bad): [Errno 5] Input/output error")
        require(cut.failedJobLane(good) == .verified, "the good drive took the blame")
        let saved = try JSONEncoder().encode(JobJournalRecord(job: cut, plan: nil))
        let reread = try JSONDecoder().decode(JobJournalRecord.self, from: saved)
        require(reread.finalReport == true, "the saved job lost its final report")
        cut.sawOffloadComplete = false
        require(JobJournalRecord(job: cut, plan: nil).finalReport == nil, "a missing final report was saved as received")
        require(cut.failedJobLane(good) == .atFault, "a drive stayed green without the final report")

        // Two destinations whose names start the same way.
        let twins = failedJob(), brief = "/Volumes/BACKUP/A001", longer = brief + " Archive/A001"
        twins.laneRoots = [brief, longer]
        for i in 0..<3 {
            twins.recordDestinationStatus(root: brief, status: "verified", bytes: 100)
            twins.recordDestinationStatus(root: longer, status: i == 0 ? "failed" : "verified", bytes: 100)
        }
        twins.error("CLIP/C0001.MP4 -> \(longer): [Errno 5] Input/output error")
        require(twins.failedJobLane(brief) == .verified, "a longer path's error was put on the shorter one")

        // The count line claims nothing about files never reached or not read.
        cut.filesCopied = .max
        require(Job.failedCountLine(for: cut) == nil, "a damaged count was shown")
        pulled.filesTotal = 100
        require(Job.failedCountLine(for: pulled) == nil, "files the run never reached were counted as verified")
        pulled.filesTotal = 3
        pulled.recordDestinationStatus(root: good, status: "size-only", bytes: 100)
        require(Job.failedCountLine(for: pulled) == nil, "size-checked files were counted as verified")

        // The card itself went away: the engine says so in a warning.
        let noCard = failedJob()
        noCard.error("CLIP/C0002.MP4 could not be copied (Device not configured).")
        noCard.warn("The card was removed or stopped responding at file 2 of 3. Files already verified stay "
                    + "on the drives. Reinsert the card and run it again to copy the rest.")
        require(noCard.failure(canRetry: true) == JobFailure(
                    headline: "The card was removed or stopped responding before the copy finished.",
                    nextStep: "Reconnect the card. Then choose Retry to copy the rest."), "a pulled card was not named")

        // What left the staged list: a drive once, a deleted folder by name.
        require(AppModel.lostDestinationsLine(["/Volumes/S/Raws", "/Volumes/S/Two"], mounted: ["/Volumes/B"])
                    == "S disconnected and is no longer a destination. Reconnect it and add it again.", "one drive was named twice")
        require(AppModel.lostDestinationsLine(["/Volumes/S/Two"], mounted: ["/Volumes/S"])
                    == "The folder S/Two is missing and is no longer a destination. Restore it and add it again.",
                "a deleted folder read as an unplugged drive")

        // A card problem beside the drive's: said on the card, and no green.
        for (blocker, error) in [("source tree changed after the initial scan", nil),
                                 (nil, "CLIP/C0003.MP4: source read failed: Input/output error"),
                                 (nil, "Archive\(bad)/C0003.MP4 read differently twice from the card. The card or reader may be failing.")] as [(String?, String?)] {
            let both = failedJob()
            both.replaceMessages(pulled.messages)
            for _ in 0..<3 { both.recordDestinationStatus(root: good, status: "verified", bytes: 100) }
            require(both.failedJobLane(good) == .verified, "the drive problem alone took the good lane down")
            if let blocker { both.wipeBlockers.append(blocker) }
            if let error { both.error(error) }
            require(both.failedJobLane(good) == .atFault, "a drive stayed green while the card itself had a problem")
            require(both.failure(canRetry: true)?.headline.contains("other problems") == true,
                    "the drive's failure hid the card's problem")
        }
        let unfinished = failedJob()
        unfinished.replaceMessages(pulled.messages)
        for _ in 0..<3 { unfinished.recordDestinationStatus(root: good, status: "verified", bytes: 100) }
        unfinished.wipeBlockers = []
        require(unfinished.failedJobLane(good) == .atFault, "green without the engine's final word")

        // Drive and clip names may contain the engine's own phrases.
        let oddRoot = "/Volumes/Backup stopped accepting files at Studio/A001"
        let oddClip = "CLIP (the drive was unplugged or its folder was moved). /C1.MP4"
        let odd = Job(label: "A001", sourcePath: "/Volumes/CARD", destinations: [oddRoot, good])
        odd.laneRoots = [oddRoot, good]
        require(AppModel.apply(event: ["event": "source_warning", "message": "\(oddRoot) stopped accepting files at "
                    + "\(oddClip) (the drive became read-only). The files after it were not copied to it."], to: odd)
                && odd.droppedDestinations == [oddRoot: .readOnly], "odd names were misread: \(odd.droppedDestinations)")
        odd.warn("\(good) stopped accepting files at C2.MP4 (the drive was unplugged or its folder was moved). "
                 + "The files after it were not copied to it.")
        odd.phase = .failed
        let oddFailure = odd.failure(canRetry: true)
        require(oddFailure?.headline.contains("BACKUP disconnected") == true
                && oddFailure?.headline.contains("Studio became read-only") == true
                && oddFailure?.nextStep?.contains("writable") == true, "one drive's problem hid the other's: \(String(describing: oddFailure))")

        // Never green on a guess: an error naming the drive, a missing
        // file, a size-only file, or a failure of the whole card.
        pulled.error("\(good): destination volume changed during the job (unmounted or replaced).")
        require(pulled.failedJobLane(good) == .atFault, "a drive named in an error was shown as verified")
        let short = failedJob()
        short.recordDestinationStatus(root: good, status: "verified", bytes: 1)
        short.recordDestinationStatus(root: bad, status: "failed", bytes: 1)
        require(short.failedJobLane(good) == .atFault, "a drive missing files was shown as verified")
        let sized = failedJob()
        for _ in 0..<2 { sized.recordDestinationStatus(root: good, status: "verified", bytes: 1) }
        sized.recordDestinationStatus(root: good, status: "size-only", bytes: 1)
        sized.recordDestinationStatus(root: bad, status: "failed", bytes: 1)
        require(sized.failedJobLane(good) == .atFault, "a size-only file was shown as verified")
        let whole = failedJob()
        for root in [good, bad] { for _ in 0..<3 { whole.recordDestinationStatus(root: root, status: "verified", bytes: 1) } }
        whole.error("The card changed while it was being copied.")
        require(whole.failedJobLane(good) == .atFault, "a card-wide failure was shown as verified")

        // One drive too full: nothing was written anywhere.
        let full = failedJob()
        full.error("not enough space on the drive holding \(bad): this card needs about 6.1 GB including a small "
                   + "safety margin, and 208 MB is free. Nothing was written. Free some space or choose a bigger drive.")
        require(full.failure(canRetry: true) == JobFailure(
                    headline: "SHUTTLE doesn't have enough space. This card needs about 6.1 GB (including a small "
                        + "safety margin), and 208 MB is free. Nothing was copied.",
                    nextStep: "Free some space and choose Retry, or use a bigger drive."),
                "full drive: \(String(describing: full.failure(canRetry: true)))")
        require(full.failedJobLane(bad) == .atFault && full.failedJobLane(good) == .notStarted,
                "the drive with room took the blame for the full one")
        require(full.recordedNothing, "a refused copy has nothing to view")

        // Quit mid-copy, an operator's stop, and the engine's raw wording.
        let quit = failedJob()
        quit.error("Dumptruck was relaunched before this transfer finished. \(Job.Verdict.failed.displayLine)")
        require(quit.failure(canRetry: true) == JobFailure(headline: "Dumptruck closed before this copy finished.",
                                                           nextStep: "Choose Retry to copy the rest."),
                "quit mid-copy: \(String(describing: quit.failure(canRetry: true)))")
        let stopped = failedJob()
        stopped.stopRequested = true
        stopped.error(Job.stoppedMessage)
        require(stopped.failure(canRetry: true) == JobFailure(headline: Job.stoppedMessage,
                                                              nextStep: "Choose Retry to copy the rest."),
                "stopped: \(String(describing: stopped.failure(canRetry: true)))")
        require(full.plainFileError("CLIP/C1.MP4 -> \(bad): [Errno 13] Permission denied: '\(bad)/C1.MP4'")
                    == "C1.MP4 couldn't be copied to SHUTTLE (permission denied).", "raw engine wording reached the card")
        // Two folders on this Mac with the same name keep their parents.
        let local = Job(label: "A001", sourcePath: "/Volumes/CARD", destinations: ["/Users/dit/Primary/Raws", "/Users/dit/Secondary/Raws"])
        local.laneRoots = local.destinations.map { $0 + "/A001" }
        require(local.plainFileError("C1.MP4 -> /Users/dit/Secondary/Raws/A001: [Errno 28] No space left on device")
                    == "C1.MP4 couldn't be copied to Secondary/Raws (no space left on device).", "two local folders read as one")
        // Picked folders, not the folder both were given inside them.
        let made = Job(label: "A001", sourcePath: "/Volumes/CARD", destinations: ["/Users/dit/Primary/Raws/Day 03", "/Users/dit/Secondary/Raws/Day 03"])
        made.laneRoots = made.destinations.map { $0 + "/A001" }
        made.launchPlanSnapshot = JournalLaunchPlan(
            src: "/Volumes/CARD", rawRoots: ["/Users/dit/Primary/Raws", "/Users/dit/Secondary/Raws"], destinations: made.destinations,
            args: [], enginePython: "", engineRoot: "", sourceVolumeUUID: nil, rootVolumeUUIDs: [nil, nil],
            sourceFileID: nil, rootFileIDs: [nil, nil], mirroredFolder: "", organizationFolder: "", cardLabel: "A001")
        require(made.plainFileError("C1.MP4 -> /Users/dit/Primary/Raws/Day 03/A001: [Errno 28] No space left on device")
                    == "C1.MP4 couldn't be copied to Primary/Raws (no space left on device).", "rendered folders were named instead of picked ones")
        require(full.plainFileError("Something else went wrong.") == "Something else went wrong.",
                "an ordinary message was rewritten")
        let done = Job(label: "A001", sourcePath: "/Volumes/CARD", destinations: [good])
        done.phase = .done
        done.fullyVerified = true
        require(done.failure(canRetry: true) == nil, "a finished copy has no failure")

        // An old red card is answered only by the same card on the same drives.
        func plan(card: String?, drives: [String]) -> JournalLaunchPlan {
            JournalLaunchPlan(src: "/Volumes/CARD", rawRoots: drives, destinations: drives, args: [],
                              enginePython: "", engineRoot: "", sourceVolumeUUID: card,
                              rootVolumeUUIDs: drives.map { "uuid " + $0 }, sourceFileID: nil,
                              rootFileIDs: drives.map { _ in nil }, mirroredFolder: "", organizationFolder: "",
                              cardLabel: "A001")
        }
        func laterJob(card: String?, drives: [String], phase: JobPhase = .done) -> Job {
            let job = Job(label: "A001", sourcePath: "/Volumes/CARD", destinations: drives, createdDate: Date() + 60)
            job.launchPlanSnapshot = plan(card: card, drives: drives)
            job.phase = phase
            job.fullyVerified = phase == .done
            return job
        }
        // A verified archive says so. It must not sound like a verdict on the card.
        let archive = Job(label: "A001", sourcePath: good, destinations: [bad])
        archive.phase = .done
        archive.fullyVerified = true
        archive.physicalDevices = 1
        archive.wipeBlockers = ["selected folder: this run copied a folder, not a whole card"]
        require(archive.displayVerdictLine == Job.folderVerifiedLine, "a folder copy lost its scope")
        var copyPlan = plan(card: "card 1", drives: [bad])
        copyPlan.shoot = ShootContext(project: "", day: "2026-12-31", rules: ClearanceRules(), parentRun: UUID())
        archive.launchPlanSnapshot = copyPlan
        require(archive.displayVerdictLine == Job.archiveVerifiedLine && archive.verdictLine == Job.folderVerifiedLine
                && archive.verdict == .verifiedKeepCard && !archive.safeToWipe
                && JobHeaderBand.keepCardNote(for: archive)?.contains("never makes a card safe to clear") == true,
                "a verified archive was presented as a card verdict")
        archive.copiesOnSourceDisk = 1
        require(JobHeaderBand.keepCardNote(for: archive)?.contains("same disk") == true,
                "an archive beside its source did not say so")
        archive.copiesOnSourceDisk = 0
        archive.wipeBlockers.append("a file changed during the copy")
        require(archive.displayVerdictLine == VerdictBadge.attentionLine, "an archive problem read as verified")

        // A pulled card also trips the watch for changed files.
        let pulledCard = Job(label: "A001", sourcePath: "/Volumes/CARD", destinations: [good])
        pulledCard.phase = .failed
        pulledCard.noteSourceMutation()
        require(pulledCard.failure(canRetry: true)?.headline.hasPrefix("Source changed") == true, "a changed card lost its reason")
        pulledCard.warn(Job.cardRemoved + "during the copy.")
        require(pulledCard.failure(canRetry: true)?.headline.hasPrefix(Job.cardRemoved) == true
                && pulledCard.failure(canRetry: true)?.nextStep?.hasPrefix("Reconnect the card.") == true,
                "a pulled card was reported as a changed file")

        let waiting = Job(label: "A001", sourcePath: "/Volumes/CARD", destinations: [good])
        waiting.phase = .failed
        waiting.noteSourceMutation()
        waiting.warn(Job.cardRemoved + Job.beforeStart)
        require(waiting.failure(canRetry: true) == JobFailure(
                    headline: "The card was removed before this copy started. Nothing was copied.",
                    nextStep: "Reconnect the card, then choose Retry."), "a queued card pulled early sounded half copied")
        pulledCard.launchPlanSnapshot = plan(card: nil, drives: [good])
        pulledCard.launchPlanSnapshot?.shoot = ShootContext(project: "", day: "2026-12-31", rules: ClearanceRules(), parentRun: UUID())
        require(pulledCard.archiveFix(driveGone: false) == "Reconnect CARD"
                && pulledCard.archiveFix(driveGone: true) == "Reconnect CARD and the archive drive"
                && pulledCard.failure(canRetry: false)?.headline.hasPrefix("CARD was removed") == true,
                "an archive called its source drive a card")
        // Only a problem with the archive drive leaves the card out of it.
        func failedArchive(_ note: (Job) -> Void) -> Job {
            let job = Job(label: "A001", sourcePath: "/Volumes/CARD/A001", destinations: [good])
            job.launchPlanSnapshot = pulledCard.launchPlanSnapshot
            job.phase = .failed
            note(job)
            return job
        }
        let fullNote = "not enough space on the drive holding \(good): this card needs about 6 GB, and 1 GB is free. Nothing was written."
        let tooFull = failedArchive {
            $0.wipeBlockers = ["terminal verification did not authorize clearing"]
            $0.error(fullNote)
        }
        require(tooFull.displayVerdictLine == Job.archiveFailedLine && tooFull.verdictLine == Job.Verdict.failed.displayLine,
                "a full archive drive told the operator to keep a cleared card")
        let mismatch = "DCIM/C0001.MP4 does not match the incoming ASC MHL (xxh64). Keep the original and recover this file from another copy."
        for text in ["DCIM/C0001.MP4 could not be copied (\(mismatch)).", mismatch] {
            let damaged = failedArchive { $0.error(text); $0.error(fullNote) }
            require(damaged.damagedArchiveClips == ["DCIM/C0001.MP4"]
                    && damaged.displayVerdictLine == Job.Verdict.failed.displayLine
                    && damaged.failure(canRetry: true) == JobFailure(
                        headline: "C0001.MP4 on CARD doesn't match the original offload.",
                        nextStep: "Keep the card. Check CARD with Verify Old Copies."),
                    "a damaged backup read as an archive drive problem")
        }
        let missingClip = failedArchive { $0.error("Incoming ASC MHL: dcim/c0001.mp4 is missing or has changed size.") }
        require(missingClip.damagedArchiveClips == ["dcim/c0001.mp4"]
                && missingClip.failure(canRetry: true)?.nextStep == "Keep the card. Check CARD with Verify Old Copies.",
                "a clip missing from the backup was not reported")
        let unsteady = failedArchive { $0.filesFailed = 1; $0.error("DCIM/C0001.MP4 read differently twice from the card. The card or reader may be failing.") }
        require(unsteady.damagedArchiveClips == ["DCIM/C0001.MP4"], "an unsteady backup was not reported")
        // A newer offload can add clips to the folder. That is not damage.
        let differs = failedArchive { $0.error("The archive source differs from its original offload receipt.") }
        require(differs.damagedArchiveClips.isEmpty && differs.displayVerdictLine == Job.Verdict.failed.displayLine
                && differs.failure(canRetry: true) == JobFailure(
                    headline: "The backup on CARD has changed since the original offload.",
                    nextStep: "Keep the card. Check CARD with Verify Old Copies."),
                "a changed backup read as damaged, or as an archive drive problem")
        let unreadable = failedArchive { $0.filesFailed = 1; $0.error("C0001.MP4 could not be copied (Input/output error).") }
        require(unreadable.damagedArchiveClips.isEmpty && unreadable.displayVerdictLine == Job.Verdict.failed.displayLine
                && unreadable.failure(canRetry: true)?.nextStep == "Keep the card. Check CARD with Verify Old Copies.",
                "a backup that could not be read lost its warning")
        let unlisted = failedArchive { $0.error("cannot stat source file /Volumes/CARD/A001/C0001.MP4: [Errno 5] Input/output error") }
        require(unlisted.failure(canRetry: false)?.nextStep == "Keep the card. Check CARD with Verify Old Copies.",
                "a backup that could not be listed gave no next step")
        let badWrite = failedArchive { $0.filesFailed = 1; $0.error("The copy of C0001.MP4 on \(good) did not match the card.") }
        require(badWrite.failure(canRetry: true)?.nextStep == "Choose Retry in Shoot Day > Backup queue.",
                "a bad archive write blamed the backup it read")
        require(pulledCard.displayVerdictLine == Job.Verdict.failed.displayLine
                && AllDoneSummary.from([pulledCard, laterJob(card: "card 1", drives: [good])])?.line
                    == "Last run, 2 jobs: 1 verified, 1 failed.", "a failed archive was counted against its card")
        let halted = failedArchive { $0.stopRequested = true }
        require(halted.stoppedByOperator && halted.displayVerdictLine == Job.archiveStoppedLine,
                "a stopped archive told the operator to keep the card")
        require(pulledCard.failure(canRetry: true)?.nextStep == "Reconnect CARD, then choose Retry in Shoot Day > Backup queue.",
                "an archive pointed at the card's own Retry")

        // Reconnecting gives a drive a new device number. Retry takes the same
        // volume and folder back, and nothing else.
        var pinned = plan(card: "card 1", drives: [good, bad])
        pinned.sourceFileID = "10:2"
        pinned.rootFileIDs = ["11:20", "12:30"]
        func repin(card: String?, _ ids: [String: String]) -> [String?] {
            let now = AppModel.repinned(pinned, volumeUUID: { $0 == "/Volumes/CARD" ? card : "uuid " + $0 }, fileID: { ids[$0] })
            return [now.sourceFileID] + now.rootFileIDs
        }
        require(repin(card: "card 1", ["/Volumes/CARD": "40:2", good: "11:20", bad: "42:30"]) == ["40:2", "11:20", "42:30"],
                "a reconnected card or drive could not be retried")
        require(repin(card: "card 2", ["/Volumes/CARD": "40:2", good: "11:99", bad: "42:30"]) == ["10:2", "11:20", "42:30"],
                "another card or folder was taken for the original")
        require(repin(card: nil, [:]) == ["10:2", "11:20", "12:30"], "a volume with no ID was accepted")

        full.launchPlanSnapshot = plan(card: "card 1", drives: [good, bad])
        require(full.wasRepeated(by: laterJob(card: "card 1", drives: [good, bad])), "the repeated copy was not matched")
        let swapped = laterJob(card: "card 1", drives: [good, bad])
        swapped.launchPlanSnapshot = JournalLaunchPlan(
            src: "/Volumes/CARD", rawRoots: [good, bad], destinations: [good, bad], args: [], enginePython: "",
            engineRoot: "", sourceVolumeUUID: "card 1", rootVolumeUUIDs: ["uuid " + bad, "uuid " + good],
            sourceFileID: nil, rootFileIDs: [nil, nil], mirroredFolder: "", organizationFolder: "", cardLabel: "A001")
        for (other, why) in [(laterJob(card: "card 2", drives: [good, bad]), "another card with the same name"),
                             (laterJob(card: nil, drives: [good, bad]), "a card with no identity"),
                             (laterJob(card: "card 1", drives: [good]), "a copy to fewer drives"),
                             (swapped, "other drives mounted at the same paths"),
                             (laterJob(card: "card 1", drives: [good, bad], phase: .failed), "another failure"),
                             (full, "itself")] {
            require(!full.wasRepeated(by: other), "a failed card was answered by \(why)")
        }

        // A retried archive lands in a new folder on the same drive.
        let retried = failedArchive { $0.error(fullNote) }
        func laterArchive(of first: Job, drive: String = good, sameRoll: Bool = true) -> Job {
            let job = laterJob(card: nil, drives: [drive])
            job.launchPlanSnapshot?.shoot = ShootContext(project: "", day: "2026-12-31", rules: ClearanceRules(),
                                                         parentRun: sameRoll ? first.launchPlanSnapshot?.shoot?.parentRun : UUID())
            return job
        }
        require(retried.wasRepeated(by: laterArchive(of: retried)) && retried.repeatedLine.hasPrefix("This archive copy was made again")
                && full.repeatedLine.hasPrefix("This card was copied again"), "a repeated archive still asked for a retry")
        let hurt = failedArchive { $0.error(mismatch) }
        require(!retried.wasRepeated(by: laterArchive(of: retried, sameRoll: false))
                && !retried.wasRepeated(by: laterArchive(of: retried, drive: bad))
                && !retried.wasRepeated(by: laterJob(card: nil, drives: [good]))
                && !hurt.wasRepeated(by: laterArchive(of: hurt)), "an archive was answered by the wrong job, or hid a damaged backup")

        // A noisy run loses its later messages in Job History. The reopened
        // job must not let a newer archive answer for a problem it can't show.
        let noisy = failedArchive { job in
            for i in 0..<120 { job.warn("Skipped item \(i)") }
            job.error(missingClip.messages[0].text)
        }
        let reopened = failedArchive { _ in }
        reopened.replaceMessages(JobJournalRecord.boundedMessages(noisy.messages).map {
            JobMessage(severity: $0.severity == "error" ? .error : .warning, text: $0.text)
        })
        require(!reopened.wasRepeated(by: laterArchive(of: reopened)), "a reopened archive hid its source problem")

        // The card icon looks at folder names only.
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("dt-card-look-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: root) }
        try fm.createDirectory(at: root.appendingPathComponent("Raws/A001/DCIM"), withIntermediateDirectories: true)
        require(!Volume.looksLikeCameraCard(root.path), "a drive holding an offloaded card is not a card")
        try fm.createDirectory(at: root.appendingPathComponent("PRIVATE/M4ROOT"), withIntermediateDirectories: true)
        require(Volume.looksLikeCameraCard(root.path), "a Sony card was not recognized")
        print("JobFailureCheck: PASS")
    }
}
