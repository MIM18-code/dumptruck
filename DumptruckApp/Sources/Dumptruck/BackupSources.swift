import Foundation

/// Observations from the original full verification. The engine still has to
/// match the original receipt and verify the new copy on every archive run.
struct ArchiveReading: Codable, Hashable {
    var deviceID: String
    var folderID: String
    var medium: String
    var readBps: Int64?

    static func readings(_ value: Any?, roots: [String]) -> [String: ArchiveReading]? {
        // Older engines sent no map. A present but empty map means this
        // run verified no whole destination. Never fall back in that case.
        guard let value else { return nil }
        guard let rows = value as? [String: [String: Any]] else { return [:] }
        var result: [String: ArchiveReading] = [:]
        for root in roots {
            guard let row = rows[root], let folder = row["folderID"] as? String,
                  let device = row["deviceID"] as? String,
                  UInt64(folder) != nil, UInt64(device) != nil else { continue }
            let medium = row["medium"] as? String ?? "unknown"
            let bps = row["readBps"] as? Int64
            result[root] = ArchiveReading(deviceID: device, folderID: folder, medium: medium,
                                          readBps: bps.flatMap { $0 > 0 ? $0 : nil })
        }
        return result
    }

    var readSpeed: String? {
        readBps.map { String(format: "%.1f MiB/s readback", Double($0) / 1_048_576) }
    }

    var description: String {
        var parts = [String]()
        switch medium {
        case "ssd": parts.append("SSD")
        case "rotational": parts.append("Hard drive")
        case "network": parts.append("Network")
        default: break
        }
        if let readSpeed { parts.append(readSpeed) }
        return parts.joined(separator: " · ")
    }
}

struct BackupSource: Hashable {
    let location: BackupLocation
    let reading: ArchiveReading?

    // A Mac pop-up button clips the end of a long path, often the only part that differs.
    static func folderLabel(_ path: String) -> String {
        let parts = (path as NSString).pathComponents
        let folder = parts.suffix(2).joined(separator: "/")
        if parts.starts(with: ["/", "Volumes"]), parts.count > 4 {
            return [parts[2], folder].joined(separator: parts.count == 5 ? "/" : "/…/")
        }
        return parts.count > 2 ? folder : path
    }

    func menuTitle(in sources: [BackupSource]) -> String {
        let label = Self.folderLabel(location.path)
        let ambiguous = sources.contains {
            $0.location.path != location.path && Self.folderLabel($0.location.path) == label
        }
        return [ambiguous ? location.path : label, reading?.description ?? ""]
            .filter { !$0.isEmpty }.joined(separator: " · ")
    }

    struct Choice: Codable, Hashable {
        var method: String
        var reading: ArchiveReading?

        var description: String {
            let reason: String
            switch method {
            case "manual": reason = "Selected manually"
            case "readback": reason = "Fastest measured copy"
            case "ssd": reason = "Preferred SSD"
            case "separate": reason = "Separate volume"
            case "only": reason = "Only available copy"
            default: reason = "First available copy"
            }
            let detail = method == "ssd" ? reading?.readSpeed : reading?.description
            return [reason, detail ?? ""].filter { !$0.isEmpty }.joined(separator: " · ")
        }
    }

    static func choose(_ sources: [BackupSource], to target: BackupLocation, from path: String? = nil)
        -> (source: BackupSource, choice: Choice)? {
        func pick(_ source: BackupSource, _ method: String) -> (BackupSource, Choice) {
            (source, Choice(method: method, reading: source.reading))
        }
        if let path { return sources.first { $0.location.path == path }.map { pick($0, "manual") } }
        guard let first = sources.first else { return nil }
        if sources.count == 1 { return pick(first, "only") }

        // Avoid reading and writing the same volume if another is known.
        // Different volumes are not proof of separate physical drives.
        let other = sources.filter { source in
            guard let sourceID = source.location.volumeUUID, let targetID = target.volumeUUID else { return false }
            return sourceID != targetID
        }
        let candidates = other.isEmpty ? sources : other
        if candidates.count == 1 { return pick(candidates[0], "separate") }
        let preferred = candidates.first(where: { $0.reading?.medium == "ssd" }) ?? candidates[0]
        // A single timed transfer tells us nothing about an unmeasured peer.
        // Ignore small differences and keep a stable choice when rates tie.
        if candidates.allSatisfy({ $0.reading?.readBps != nil }),
           let current = preferred.reading?.readBps,
           let fastest = candidates.max(by: { ($0.reading?.readBps ?? 0) < ($1.reading?.readBps ?? 0) }),
           let best = fastest.reading?.readBps, Double(best) > Double(current) * 1.1 {
            return pick(fastest, "readback")
        }
        return pick(preferred, preferred.reading?.medium == "ssd" ? "ssd" : "first")
    }
}

extension AppModel {
    /// The chosen source can be on A while the archive points inside a
    /// different original on B. Protect the whole roll call, even for
    /// requests saved before the current volumes were mounted.
    func backupTargetProblem(_ target: BackupLocation, day: String, roll: DayRoll? = nil,
                             output: String? = nil) -> String? {
        let dayRoot = (target.path as NSString).appendingPathComponent(day)
        let projected = output ?? dayRoot
        let folder = (projected as NSString).resolvingSymlinksInPath.lowercased()
        let destination = target.path.lowercased()
        var originals = Set(roll?.copyFolders ?? [])
        for row in shootBook.data.rolls where row.hasCopy { originals.formUnion(row.copyFolders) }
        for job in jobs where job.phase == .done && job.fullyVerified { originals.formUnion(job.laneRoots) }
        for request in shootBook.data.backups where request.state == .done { originals.insert(request.roll) }
        for copy in originals {
            let root = copy.lowercased()
            if pathIsAtOrInsideLexically(folder, root: root)
                || pathIsAtOrInsideLexically(destination, root: root)
                || (output != nil && pathIsAtOrInsideLexically(root, root: folder)) {
                return "The archive would overlap a verified copy at \(copy). Choose a different folder."
            }
        }
        return nil
    }

    func unavailableBackupSource(_ roll: DayRoll, to target: BackupLocation) -> String {
        if let run = roll.runID, let problem = backupParentProblem(run) { return problem }
        if let problem = backupTargetProblem(target, day: roll.day, roll: roll) { return problem }
        if roll.archiveSources?.isEmpty == true {
            return "No single copy was fully verified on this run. Recheck existing files on the original transfer before making an archive."
        }
        return "Connect a verified copy and choose a separate archive folder."
    }

    func backupSources(_ roll: DayRoll, to target: BackupLocation) -> [BackupSource] {
        guard let run = roll.runID, roll.hasCopy, backupParentProblem(run) == nil,
              let original = jobs.first(where: { $0.runID == run })?.sourcePath ?? roll.sourcePath,
              !original.isEmpty, !pathsOverlap(target.path, original),
              backupTargetProblem(target, day: roll.day, roll: roll) == nil else { return [] }
        return roll.copyFolders.compactMap { path in
            guard let location = BackupLocation(path: path), !pathsOverlap(path, target.path),
                  !pathsOverlap(path, original) else { return nil }
            if let volumeID = roll.volumeIDs?[path], volumeID != location.volumeUUID { return nil }
            let reading = roll.archiveSources?[path]
            if roll.archiveSources != nil {
                guard let reading, location.fileID.split(separator: ":").last == Substring(reading.folderID),
                      roll.volumeIDs?[path] != nil || location.fileID == reading.deviceID + ":" + reading.folderID
                else { return nil }
            }
            return BackupSource(location: location, reading: reading)
        }
    }

    func backupParentProblem(_ run: UUID) -> String? {
        if let job = jobs.first(where: { $0.runID == run }),
           job.phase != .done || job.hasCustodyFailure || job.verifiedNeedsAttention
           || !job.fullyVerified || job.safeWithdrawnByCopyChange || job.launchPlanSnapshot?.shoot?.parentRun != nil {
            return "This transfer has no current verification record. Verify the copy before queuing a backup."
        }
        if let roll = shootBook.data.rolls.first(where: { $0.runID == run }), !roll.hasCopy {
            return "Recheck the original transfer before making a backup."
        }
        return nil
    }
}
