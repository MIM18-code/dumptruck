import Foundation

/// A drive lookup is valid only while the folders it examined are still
/// mounted with the same device and inode numbers. Never infer independence
/// from paths, volume names, or the UUIDs of two partitions.
struct BackupDrive: Decodable {
    let fileID: String
    let disks: Set<String>

    /// A project, day or card folder can itself be a mount. Pin the
    /// deepest existing directory on each output path again at dispatch.
    static func outputPaths(root: String, base: String, label: String) -> Set<String>? {
        guard !label.isEmpty, label != ".", label != "..", !label.contains("/"),
              DestinationPathCheck.isContained(base, in: root),
              DestinationPathCheck.firstUnsafeComponent(base) == nil else { return nil }
        var paths: Set<String> = [root]
        for target in [base, (base as NSString).appendingPathComponent(label)] {
            var path = target
            while true {
                var info = stat()
                if lstat(path, &info) == 0 {
                    guard info.st_mode & S_IFMT == S_IFDIR else { return nil }
                    paths.insert(path)
                    break
                }
                guard errno == ENOENT, path != root else { return nil }
                let parent = (path as NSString).deletingLastPathComponent
                guard parent != path, DestinationPathCheck.isContained(parent, in: root) else { return nil }
                path = parent
            }
        }
        return paths
    }

    static func separate(_ paths: [String: BackupDrive], busy: [String], source: String, target: String,
                         archiveLanes: [String] = [], identity: (String) -> String?) -> Bool {
        func drives(_ path: String) -> Set<String>? {
            guard let value = paths[path], !value.disks.isEmpty, identity(path) == value.fileID else { return nil }
            return value.disks
        }
        guard let from = drives(source), let to = drives(target), from.isDisjoint(with: to) else { return false }
        var needed = from.union(to)
        for path in archiveLanes {
            guard let lane = drives(path), lane.isDisjoint(with: from) else { return false }
            needed.formUnion(lane)
        }
        return busy.allSatisfy { path in
            guard let active = drives(path) else { return false }
            return needed.isDisjoint(with: active)
        }
    }
}

extension JournalLaunchPlan {
    /// A picked-file manifest lives on the Mac, not on the drive its files
    /// come from. Wait for that job to finish instead of guessing its disks.
    @MainActor var pinnedDrivePaths: Set<String>? {
        guard !args.contains("--selection"), !LooseSourceStaging.isSelectionSet(src),
              !rawRoots.isEmpty, let sourceFileID, AppModel.fileID(src) == sourceFileID,
              rawRoots.count == rootFileIDs.count else { return nil }
        guard rawRoots.count == destinations.count else { return nil }
        var paths: Set<String> = [src]
        for (i, root) in rawRoots.enumerated() {
            guard let id = rootFileIDs[i], AppModel.fileID(root) == id,
                  let outputs = BackupDrive.outputPaths(root: root, base: destinations[i], label: cardLabel)
            else { return nil }
            paths.formUnion(outputs)
        }
        return paths
    }
}

/// One lookup can cover several arrivals. Remember only paths that the
/// running lookup cannot answer, and never retry an unchanged failure.
struct BackupDriveLookups {
    private var inFlight = Set<String>()
    private var added = Set<String>()

    mutating func begin(_ paths: Set<String>) -> Bool {
        guard !paths.isEmpty else { return false }
        guard inFlight.isEmpty else {
            added.formUnion(paths.subtracting(inFlight))
            return false
        }
        inFlight = paths
        return true
    }

    mutating func finish() -> Set<String> {
        defer { inFlight.removeAll(); added.removeAll() }
        return added.isEmpty ? [] : inFlight.union(added)
    }
}

extension AppModel {
    var activeArchive: Job? {
        jobs.first { $0.isRunning && $0.phase != .queued && $0.launchPlanSnapshot?.shoot?.parentRun != nil }
    }

    /// nil blocks concurrent dispatch. Include mounted folders under the
    /// destination roots, and recheck identity after the asynchronous lookup.
    private func activeDrives(_ job: Job) -> Set<String>? {
        guard !job.isPaused, !job.stopRequested, [.copying, .sourceVerify, .reports].contains(job.phase),
              !job.laneRoots.isEmpty, let paths = job.launchPlanSnapshot?.pinnedDrivePaths else { return nil }
        return paths.union(job.laneRoots)
    }

    func busyBackupPaths(excluding archive: Job? = nil) -> Set<String>? {
        let active = jobs.filter { $0.isRunning && $0.id != archive?.id }
        guard !active.isEmpty else { return [] }
        guard UserDefaults.standard.string(forKey: Pref.queueMode) == "off" else { return nil }
        var paths = Set<String>()
        for job in active {
            guard job.launchPlanSnapshot?.shoot?.parentRun == nil, let busy = activeDrives(job) else { return nil }
            paths.formUnion(busy)
        }
        return paths
    }

    /// A camera card never waits for an archive: the card can be the only copy of
    /// its footage, and an archive copies files that are already verified. An
    /// archive waits for cards unless it uses separate drives.
    func canLaunchBesideArchive(_ job: Job, drives: [String: BackupDrive]?) -> Bool {
        guard let plan = job.launchPlanSnapshot, plan.shoot?.parentRun != nil else { return true }
        guard activeArchive == nil, let busy = busyBackupPaths(excluding: job) else { return false }
        guard !busy.isEmpty else { return true }
        guard let drives, let paths = plan.pinnedDrivePaths, let target = plan.rawRoots.first else { return false }
        return BackupDrive.separate(drives, busy: Array(busy), source: plan.src, target: target,
                                    archiveLanes: Array(paths.subtracting([plan.src])), identity: Self.fileID)
    }

    func checkBackupDrives(_ paths: Set<String>) {
        guard backupDriveLookups.begin(paths) else { return }
        var drives: [String: BackupDrive]?
        backupDriveCheck.start(self, module: "backup_drives", arguments: paths.sorted()) { data in
            drives = try JSONDecoder().decode([String: BackupDrive].self, from: data)
        } finished: { [weak self] ok in
            guard let self else { return }
            let followUp = self.backupDriveLookups.finish()
            if ok, let drives {
                self.startNextQueued(drives: drives)
                self.dispatchNextBackup(drives: drives)
            }
            if !followUp.isEmpty { self.checkBackupDrives(followUp) }
        }
    }
}
