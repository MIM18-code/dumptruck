import Foundation

extension BackupRequest {
    var folder: String { "\(context.day)/Backup \(id.uuidString.prefix(8))" }
    var base: String { (destination.path as NSString).appendingPathComponent(folder) }
    var roll: String { (base as NSString).appendingPathComponent(label) }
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
        if !source.connected { return "Reconnect the drive with the source copy." }
        if !destination.connected { return "Reconnect the drive with the original archive folder." }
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
                row.message = job.messages.last(where: { $0.severity == .error })?.text
                    ?? "The archive copy needs checking. Inspect its job history before retrying."
            }
        }
    }
}

extension AppModel {
    /// A secondary job always starts from a recorded copy. The original camera
    /// is never used as the archive source, even when the card is still mounted.
    @discardableResult
    func queueBackup(_ roll: DayRoll, to destination: BackupLocation) -> String? {
        guard let run = roll.runID, roll.hasCopy else { return "Choose a verified roll." }
        guard !shootBook.data.backups.contains(where: {
            $0.context.parentRun == run && $0.destination == destination && $0.state != .cancelled
        }) else { return "A backup of this roll is already listed for that folder." }
        guard let source = roll.copyFolders.compactMap({ BackupLocation(path: $0) })
            .first(where: { !pathsOverlap($0.path, destination.path) }) else {
            return "Connect a verified copy and choose a separate archive folder."
        }
        // The recent job list is bounded. A retained roll can outlive its
        // job. The engine still requires that run's original receipt and
        // compares every file with it before accepting an archive.
        let job = jobs.first(where: { $0.runID == run })
        if let job, job.hasCustodyFailure || job.verifiedNeedsAttention
            || !job.fullyVerified || job.safeWithdrawnByCopyChange {
            return "This transfer has no current verified record. Verify the copy before scheduling a backup."
        }
        guard let original = job?.sourcePath ?? roll.sourcePath, !original.isEmpty,
              !pathsOverlap(destination.path, original) else {
            return "Choose a folder on a different drive from the original source."
        }
        let context = ShootContext(project: roll.project, day: roll.day, rules: ClearanceRules(), parentRun: run)
        let request = BackupRequest(context: context, label: roll.label, source: source,
                                    destination: destination, scope: roll.scope)
        guard shootBook.save({ $0.backups.insert(request, at: 0) }) else {
            return shootBook.error ?? "Could not save the backup request."
        }
        scheduleBackupDispatch()
        return nil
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
        Task { @MainActor [weak self] in self?.dispatchBackupIfIdle() }
    }

    func backupPlan(_ request: BackupRequest) -> LaunchPlan? {
        let src = request.source.path, root = request.destination.path
        guard request.context.valid, request.context.parentRun != nil,
              request.source.connected, request.destination.connected,
              !pathsOverlap(src, root),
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

    func dispatchBackupIfIdle() {
        guard !isDispatchPaused, journalError == nil, shootBook.error == nil,
              orphanRecoveryBlockedReason == nil, engineConfigurationError == nil,
              mediaTasks.isEmpty, !jobs.contains(where: \.isRunning),
              !shootBook.data.backups.contains(where: { $0.state == .running }) else { return }
        let staged = (sourcePath.map { [$0] } ?? []) + batchStagingModel.candidates.map(\.path)
        for request in shootBook.data.backups.reversed() where request.state == .waiting {
            guard let plan = backupPlan(request) else { continue }
            if staged.contains(where: {
                pathsOverlap($0, plan.src) || pathsOverlap($0, plan.rawRoots[0])
            }) { continue }
            let candidate = BatchSourceCandidate(path: plan.src)
            candidate.customLabel = request.label
            guard shootBook.changeBackup(request.id, { $0.state = .running; $0.message = "Queued" })
            else { return }
            switch queueBatch(plans: [(candidate, plan)]) {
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
        let staged = (sourcePath.map { [$0] } ?? []) + batchStagingModel.candidates.map(\.path)
        if forDisplay({ staged.contains(where: {
            pathsOverlap($0, item.source.path) || pathsOverlap($0, item.destination.path)
        }) }) { return "This drive is staged in the main window. Remove it there to start this backup." }
        return item.waitReason
    }

    func retryBackup(_ item: BackupRequest) {
        guard item.state == .failed || item.state == .cancelled else { return }
        // Keep any partial copy intact and give the next attempt its own folder.
        shootBook.changeBackup(item.id) {
            $0.id = UUID()
            $0.jobID = nil
            $0.state = .waiting
            $0.message = ""
        }
        scheduleBackupDispatch()
    }

    func cancelBackup(_ item: BackupRequest) {
        if let job = jobs.first(where: { $0.id == item.jobID && $0.isRunning }) {
            stop(job: job)
        } else if item.state == .waiting {
            shootBook.changeBackup(item.id) { $0.state = .cancelled; $0.message = "Cancelled before copying." }
        } else if item.state == .failed {
            // Gives up on this copy, so Roll call stops counting it.
            shootBook.changeBackup(item.id) { $0.state = .cancelled }
        }
    }
}
