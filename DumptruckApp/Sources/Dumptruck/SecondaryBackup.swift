import Foundation

extension BackupRequest {
    var folder: String { "\(context.day)/Backup \(id.uuidString.prefix(8))" }
    var base: String { (destination.path as NSString).appendingPathComponent(folder) }
    var roll: String { (base as NSString).appendingPathComponent(label) }

    var drivePaths: Set<String>? {
        BackupDrive.outputPaths(root: destination.path, base: base, label: label)?.union([source.path])
    }
    /// Work the archive drive still needs. Cancelled copies were a choice.
    var isUnfinished: Bool { state == .waiting || state == .running || state == .failed }
    var archiveStatus: String {
        switch state {
        case .waiting: "Archive waiting"
        case .running: "Archive copying"
        case .failed: "Archive needs attention"
        case .done: "Archive verified"
        case .cancelled: "Archive cancelled"
        }
    }

    @MainActor
    var waitReason: String {
        if !source.connected { return "Can’t find the source copy. Reconnect its drive, or put the folder back where it was." }
        if !destination.connected { return "Can’t find the archive folder. Reconnect its drive, or put the folder back where it was." }
        return "Waiting for other transfers to finish."
    }
}

extension ShootBook {
    /// A returning archive or queued source should wake the backup queue,
    /// even when automatic card detection is on.
    func expectsBackupVolume(_ mount: String) -> Bool {
        func onVolume(_ location: BackupLocation) -> Bool {
            pathIsAtOrInsideLexically(location.path, root: mount)
        }
        return data.profiles.values.contains { $0.secondary.map(onVolume) == true }
            || data.backups.contains { request in
                (request.state == .waiting || request.state == .running)
                    && (onVolume(request.source) || onVolume(request.destination))
            }
    }

    /// Archive copies of this roll that are waiting, copying or failed. A
    /// failed copy of an earlier offload stops counting once the current
    /// offload has a verified copy in the same archive folder.
    func unfinishedBackups(_ roll: DayRoll) -> [BackupRequest] {
        let all = data.backups.filter { roll.matches($0.context, label: $0.label) }
        return all.filter { item in
            guard item.state == .failed else { return item.isUnfinished }
            return !all.contains {
                $0.state == .done && $0.context.parentRun == roll.runID
                    && $0.destination.path == item.destination.path
                    && $0.destination.volumeUUID == item.destination.volumeUUID
            }
        }
    }

    @discardableResult
    func changeBackup(_ id: UUID, _ edit: (inout BackupRequest) -> Void) -> Bool {
        save { ledger in
            if let i = ledger.backups.firstIndex(where: { $0.id == id }) { edit(&ledger.backups[i]) }
        }
    }

    func reconcile(_ jobs: [Job]) {
        for request in data.backups where request.state == .running {
            if let job = jobs.first(where: { $0.id == request.jobID && $0.launchPlanSnapshot?.shoot?.parentRun == request.context.parentRun }) {
                if !job.isRunning { finishBackup(job) }
            } else {
                changeBackup(request.id) {
                    $0.state = .failed
                    $0.message = "The prior session ended without a recorded result. Verify the archive before retrying."
                }
            }
        }
        for row in data.rolls where row.stage == .copying {
            if let job = jobs.first(where: { $0.runID == row.runID }) { record(job) }
            else {
                editRoll(row.id) {
                    $0.stage = .attention
                    $0.releaseRecorded = false
                    $0.log.append(.init(text: "Transfer interrupted. Recheck the original card."))
                }
            }
        }
    }

    func finishBackup(_ job: Job) {
        guard let parent = job.launchPlanSnapshot?.shoot?.parentRun,
              let request = data.backups.first(where: {
                  $0.context.parentRun == parent && $0.base == job.destinations.first
              }) else { return }
        changeBackup(request.id) { row in
            row.jobID = job.id
            if job.phase == .done && job.fullyVerified && !job.verifiedNeedsAttention && !job.hasCustodyFailure {
                row.state = .done
                row.message = row.roll
            } else {
                row.state = job.stopRequested ? .cancelled : .failed
                let driveGone = AppModel.destinationDriveIsGone(row.destination.path, mountedVolumePaths: AppModel.mountedVolumePaths())
                let plain = job.archiveSourceNote ?? job.archiveFix(driveGone: driveGone).flatMap { fix in
                    job.failure(canRetry: false).map { "\($0.headline) \(fix), then choose Retry to make the archive copy again." }
                }
                row.message = plain ?? job.messages.last(where: { $0.severity == .error })?.text
                    ?? "The archive copy needs checking. Inspect its job history before retrying."
            }
        }
    }
}

extension AppModel {
    /// A secondary job always starts from a recorded copy. The original camera
    /// is never used as the archive source, even when the card is still mounted.
    @discardableResult
    func queueBackup(_ roll: DayRoll, to destination: BackupLocation, from path: String? = nil,
                     displayedSource: BackupLocation? = nil) -> String? {
        guard let run = roll.runID, roll.hasCopy else { return "Choose a verified roll." }
        guard !shootBook.data.backups.contains(where: {
            $0.context.parentRun == run && $0.destination == destination && $0.state != .cancelled
        }) else { return "A backup of this roll is already listed for that folder." }
        if let problem = backupParentProblem(run) { return problem }
        // The recent job list is bounded. A retained roll can outlive its
        // job. The engine still requires that run's original receipt and
        // compares every file with it before accepting an archive.
        let job = jobs.first(where: { $0.runID == run })
        guard let original = job?.sourcePath ?? roll.sourcePath, !original.isEmpty,
              !pathsOverlap(destination.path, original) else {
            return "Choose a folder on a different drive from the original source."
        }
        if let problem = backupTargetProblem(destination, day: roll.day, roll: roll) { return problem }
        let sources = backupSources(roll, to: destination)
        guard let selected = BackupSource.choose(sources, to: destination, from: path) else {
            return sources.isEmpty ? unavailableBackupSource(roll, to: destination)
                : "The chosen folder is not an available verified copy of this roll. Check the source and archive connections."
        }
        if let displayedSource, selected.source.location != displayedSource {
            return "The available copies changed. Check the source shown in From before queuing this backup."
        }
        let context = ShootContext(project: roll.project, day: roll.day, rules: ClearanceRules(), parentRun: run)
        let request = BackupRequest(context: context, label: roll.label, source: selected.source.location,
                                    sourceChoice: selected.choice, destination: destination, scope: roll.scope)
        if let problem = backupTargetProblem(destination, day: roll.day, roll: roll, output: request.base) {
            return problem
        }
        guard shootBook.save({ $0.backups.insert(request, at: 0) }) else {
            return shootBook.error ?? "Could not save the backup request."
        }
        scheduleBackupDispatch()
        return nil
    }

    /// One confirmed difference in a backup is enough to withdraw clearance
    /// from every job that counts on it, as Verify Old Copies does.
    func recordDamagedArchiveSource(_ job: Job) {
        let clips = job.damagedArchiveClips
        guard !clips.isEmpty, let plan = job.launchPlanSnapshot else { return }
        job.archiveDamageRecorded = true
        recordLaterVerification(folder: job.sourcePath,
                                summary: .init(passed: 0, failed: clips, missing: [], new: [],
                                               unverifiable: [], chainProblems: [], seconds: 0),
                                volumeUUID: plan.sourceVolumeUUID)
        // Job History is bounded, so the roll can outlive its job.
        guard var roll = shootBook.data.rolls.first(where: { $0.runID == plan.shoot?.parentRun && $0.hasCopy })
        else { return }
        roll.stage = .attention
        roll.releaseRecorded = false
        roll.log.append(.init(text: "An archive copy found damage in \(job.sourcePath). Keep the card."))
        shootBook.withdraw(to: roll)
    }

    func recordBackupState(_ job: Job) {
        guard let context = job.launchPlanSnapshot?.shoot else { return }
        if context.parentRun != nil {
            shootBook.finishBackup(job)
            return
        }
        guard job.phase == .done, job.fullyVerified, !job.verifiedNeedsAttention,
              let destination = shootBook.settings(context.project).secondary,
              let row = shootBook.data.rolls.first(where: { $0.runID == job.runID && $0.hasCopy }) else { return }
        if let reason = queueBackup(row, to: destination) {
            job.warn("Secondary backup was not queued. \(reason)")
        }
    }

    func scheduleBackupDispatch() {
        guard shootBook.data.backups.contains(where: { $0.state == .waiting }) else { return }
        Task { @MainActor [weak self] in self?.dispatchNextBackup() }
    }

    func backupPlan(_ request: BackupRequest) -> LaunchPlan? {
        let src = request.source.path, root = request.destination.path
        guard request.context.valid, let parent = request.context.parentRun, backupParentProblem(parent) == nil,
              request.source.connected, request.destination.connected,
              !pathsOverlap(src, root),
              backupTargetProblem(request.destination, day: request.context.day, output: request.base) == nil,
              let srcID = Self.fileID(src), let destID = Self.fileID(root) else { return nil }
        let args = ["-m", "dumptruck.cli", "offload", src, request.base,
                    "--label", request.label, "--json"] + request.context.arguments
                    + ["--reverify-existing", "--no-report"]
        let plan = LaunchPlan(src: src, rawRoots: [root], dests: [request.base], args: args,
                              cardLabel: request.label, mirroredFolder: "", organizationFolder: request.folder,
                              enginePython: enginePython, engineRoot: engineRoot,
                              srcVolumeUUID: Self.volumeUUID(src), rootVolumeUUIDs: [Self.volumeUUID(root)],
                              srcFileID: srcID, rootFileIDs: [destID], shoot: request.context)
        guard LaunchPlanValidation.isStructurallySafe(journalPlan(plan)) else { return nil }
        return plan
    }

    func dispatchNextBackup(drives: [String: BackupDrive]? = nil) {
        guard !isDispatchPaused, journalError == nil, shootBook.error == nil,
              orphanRecoveryBlockedReason == nil, engineConfigurationError == nil,
              mediaTasks.isEmpty, !shootBook.data.backups.contains(where: { $0.state == .running }) else { return }
        let waiting = shootBook.data.backups.reversed().filter { $0.state == .waiting }
        guard !waiting.isEmpty, let busy = busyBackupPaths() else { return }
        let staged = (sourcePath.map { [$0] } ?? []) + batchStagingModel.candidates.map(\.path)
        if !busy.isEmpty && drives == nil {
            let paths = waiting.filter { $0.source.connected && $0.destination.connected }.compactMap(\.drivePaths)
            guard !paths.isEmpty else { return }
            checkBackupDrives(busy.union(paths.joined()))
            return
        }
        for request in waiting {
            guard let plan = backupPlan(request) else { continue }
            if staged.contains(where: {
                pathsOverlap($0, plan.src) || pathsOverlap($0, plan.rawRoots[0])
            }) { continue }
            if !busy.isEmpty {
                guard let drives, let paths = request.drivePaths,
                      BackupDrive.separate(drives, busy: Array(busy), source: plan.src, target: plan.rawRoots[0],
                                           archiveLanes: Array(paths.subtracting([plan.src])),
                                           identity: Self.fileID) else { continue }
            }
            let candidate = BatchSourceCandidate(path: plan.src)
            candidate.customLabel = request.label
            guard shootBook.changeBackup(request.id, {
                $0.state = .running
                $0.message = "Queued"
                $0.concurrent = !busy.isEmpty
            })
            else { return }
            switch queueBatch(plans: [(candidate, plan)], backupDrives: drives) {
            case .success(let created):
                if let job = created.first {
                    shootBook.changeBackup(request.id) {
                        $0.jobID = job.id
                        if $0.state == .running { $0.message = request.roll }
                    }
                }
            case .failure(let error):
                shootBook.changeBackup(request.id) { $0.state = .failed; $0.message = error.description }
            }
            return
        }
    }

    /// Why a waiting backup has not started, the first thing to fix first.
    func backupWaitReason(_ item: BackupRequest) -> String {
        guard item.source.connected, item.destination.connected else { return item.waitReason }
        if isDispatchPaused { return "Queue on hold. Release it in the main window." }
        if let run = item.context.parentRun, let problem = backupParentProblem(run) { return problem }
        if let problem = backupTargetProblem(item.destination, day: item.context.day, output: item.base) { return problem }
        if let issue = journalError ?? shootBook.error ?? orphanRecoveryBlockedReason ?? engineConfigurationError { return issue }
        if !mediaTasks.isEmpty { return "Waiting for media checks to finish." }
        let staged = (sourcePath.map { [$0] } ?? []) + batchStagingModel.candidates.map(\.path)
        if forDisplay({ staged.contains(where: {
            pathsOverlap($0, item.source.path) || pathsOverlap($0, item.destination.path)
        }) }) { return "This drive is staged in the main window. Remove it there to start this backup." }
        if jobs.contains(where: \.isRunning) {
            if UserDefaults.standard.string(forKey: Pref.queueMode) == "single" {
                return "One at a time. Waiting for other transfers to finish."
            }
            if backupDriveCheck.running { return "Checking which drives the other transfers use." }
            return "Waiting for separate drives or for other transfers to finish."
        }
        return item.waitReason
    }

    func retryBackup(_ submitted: BackupRequest) {
        guard let item = shootBook.data.backups.first(where: { $0.id == submitted.id }),
              item.state == .failed || item.state == .cancelled else { return }
        // Keep any partial copy intact and give the next attempt its own folder.
        shootBook.changeBackup(item.id) {
            $0.id = UUID()
            $0.jobID = nil
            $0.concurrent = nil
            $0.state = .waiting
            $0.message = ""
        }
        scheduleBackupDispatch()
    }

    func cancelBackup(_ submitted: BackupRequest) {
        // A request can start or finish while a confirmation sheet is open.
        guard let item = shootBook.data.backups.first(where: { $0.id == submitted.id }) else { return }
        if item.state == .running, let job = jobs.first(where: { $0.id == item.jobID && $0.isRunning }) {
            stop(job: job)
        } else if item.state == .waiting {
            shootBook.changeBackup(item.id) { $0.state = .cancelled; $0.message = "Cancelled before copying." }
        } else if item.state == .failed {
            // Gives up on this copy, so Roll call stops counting it.
            shootBook.changeBackup(item.id) { $0.state = .cancelled }
        }
    }
}
