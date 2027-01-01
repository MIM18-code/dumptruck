import AppKit
import SwiftUI

@MainActor
enum ShootDayCheck {
    private static func require(_ condition: @autoclosure () -> Bool, _ message: String) throws {
        if !condition() { throw ProductionError("ShootDayCheck · \(message)") }
    }

    private static func wait(_ message: String, until condition: () -> Bool) async throws {
        for _ in 0..<400 {
            if condition() { return }
            try await Task.sleep(nanoseconds: 75_000_000)
        }
        throw ProductionError("ShootDayCheck timed out waiting for \(message)")
    }

    static func run() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let defaults = UserDefaults.standard
        let keys = [Pref.folderTemplate, Pref.projectName, Pref.notifyOnCompletion, Pref.makeReports,
                    Pref.soundEffects, Pref.webhookEnabled, Pref.autoEjectWhenSafe, Pref.openReportWhenDone,
                    Pref.verifyMode, Pref.reverifyExisting]
        let old = keys.map { defaults.object(forKey: $0) }
        defer { for (key, value) in zip(keys, old) { defaults.set(value, forKey: key) } }
        for key in keys { defaults.set(false, forKey: key) }
        defaults.set("full", forKey: Pref.verifyMode)
        defaults.set("On location", forKey: Pref.projectName)
        defaults.set("", forKey: Pref.folderTemplate)
        let card = root.appendingPathComponent("CARD")
        let drives = ["West", "East", "Vault"].map { root.appendingPathComponent($0) }
        for dir in [card] + drives { try fm.createDirectory(at: dir, withIntermediateDirectories: true) }
        let contents = Data("clip".utf8)
        try contents.write(to: card.appendingPathComponent("clip.mov"))
        for drive in drives.prefix(2) {
            let roll = drive.appendingPathComponent("A001")
            try fm.createDirectory(at: roll, withIntermediateDirectories: true)
            try contents.write(to: roll.appendingPathComponent("clip.mov"))
        }
        let soundFolder = root.appendingPathComponent("Sound")
        try fm.createDirectory(at: soundFolder, withIntermediateDirectories: true)
        let wav = Data(base64Encoded: "UklGRqQ+AABXQVZFZm10IBAAAAABAAEAQB8AAIA+AAACABAAZGF0YYA+AAA=")!
            + Data(repeating: 0, count: 16000)
        try wav.write(to: soundFolder.appendingPathComponent("Boom.wav"))
        let model = AppModel(journal: JobJournal(url: root.appendingPathComponent("history/jobs.json"), historyLimit: 20))
        let book = model.shootBook
        let project = "On location"
        book.update(project) { profile in
            profile.rules = ClearanceRules(copies: 2, requireQC: true, requireEditorial: true)
            profile.dayOverride = "2026-09-14"
        }
        let day = book.context(project: project)
        try require(book.expect("A001, A002, A001", department: "Camera A", context: day) == 2, "duplicate rolls")
        try require(book.expect("S001", department: "Sound", context: day) == 1, "sound roll")
        let copy = ShootBook(url: book.url)
        try require(copy.context(project: project) == day && copy.data.rolls.allSatisfy(\.missing),
                    "did not preserve expected cards and day rules across restart")
        let brokenURL = root.appendingPathComponent("broken/ledger.json")
        try fm.createDirectory(at: brokenURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("partial".utf8).write(to: brokenURL)
        let broken = ShootBook(url: brokenURL)
        let fallback = broken.context(project: project)
        try require(fallback.rulesUnavailable == true && fallback.rules.approvals.count == 2,
                    "missing rules must hold release")
        try require(!broken.save { $0.rolls = [] }, "unreadable roster was replaced")

        let roots = drives.prefix(2).map(\.path)
        let plan = try model.buildPlan(src: card.path, rawRoots: roots, cardLabel: "A001").get()
        let frozen = model.journalPlan(plan)
        try require(LaunchPlanValidation.isStructurallySafe(frozen), "generated an invalid project plan")
        book.update(project) { $0.rules = ClearanceRules() }
        try require(frozen.shoot == day && frozen.args.contains("--hold-for-qc"), "a queued rule changed")
        // Finish inspection before simulating a completed job. The first
        // stream can still receive creation events from fixture setup.
        try require(model.assign(card.path, as: .source), "source could not be staged")
        try await wait("source inspection") { !model.inspecting }
        if model.sourceChangedSinceVerification {
            model.setSource(card.path)
            try await wait("source reinspection") { !model.inspecting }
        }
        let held = Job(label: "A001", sourcePath: card.path, destinations: roots,
                       sourceAssignmentID: model.sourceAssignmentID)
        held.launchPlanSnapshot = frozen
        held.filesTotal = 1
        held.filesCopied = 1
        held.bytesTotal = 4
        held.bytesFinished = 4
        held.laneRoots = roots.map { $0 + "/A001" }
        held.verifiedFileHashes = ["clip.mov": 0x05932ea46db59068]
        held.phase = .done
        held.fullyVerified = true
        held.finishedDate = Date()
        let attestation: [String: Any] = [
            "event": "attestation", "safe_to_wipe_source": false,
            "safe_to_wipe_blockers": day.rules.approvals.map(\.blocker),
            "source_scope": "whole_volume", "distinct_physical_devices": 2,
            "required_copies": 2, "requires_qc": true, "requires_editorial": true,
            "eligible_for_approval": true,
            "source_disk_identified": true, "source_fd_nocache": true,
            "write_fd_nocache": true, "verify_fd_nocache": true, "destination_readback": true,
        ]
        try require(AppModel.apply(event: attestation, to: held) && held.awaitingApproval, "did not enter review")
        model.jobs = [held]
        book.record(held)
        try require(model.armDestinationAuthority(for: held), "cannot watch held copies")
        try await wait("initial verification") {
            held.destinationAuthorityWithdrawn != nil || model.sourceChangedSinceVerification
                || !held.destinationCheckPending
        }
        try require(model.destinationWatchersReady(for: held),
                    "initial verification · \(held.destinationAuthorityWithdrawn ?? "watch stopped") · source changed \(model.sourceChangedSinceVerification) · session \(model.sourceAssignmentID == held.sourceAssignmentID)")
        let refused1 = await model.approve(.qc, for: held, reviewer: " ")
        try require(refused1 != nil, "empty approval was accepted")
        let first = await model.approve(.qc, for: held, reviewer: "Picture lead")
        try require(first == nil && !held.safeToWipe, first ?? "one approval released a two-approval card")
        let refused2 = await model.approve(.qc, for: held, reviewer: "Duplicate")
        try require(refused2 != nil, "duplicate approval")
        let second = await model.approve(.editorial, for: held, reviewer: "Editor")
        try require(second == nil && held.safeToWipe, second ?? "second approval was lost")
        let row = book.data.rolls.first { $0.runID == held.runID }
        try require(row?.approvals.count == 2 && row?.department == "Camera A", "did not match roll call")
        let handoff = book.csv(book.data.rolls)
        try require(handoff.contains("Picture lead") && handoff.contains("Whole card") && handoff.contains(held.runID.uuidString)
                    && handoff.contains(roots[0] + "/A001"), "CSV lost approval or receipt details")
        guard let target = BackupLocation(path: drives[2].path), let origin = BackupLocation(path: roots[0] + "/A001")
        else { throw ProductionError("No backup locations for check") }
        var secondary = day
        secondary.parentRun = held.runID
        let request = BackupRequest(context: secondary, label: "A001", source: origin, destination: target)
        copy.update(project) { $0.secondary = target }
        try require(copy.expectsBackupVolume(target.path), "configured archive became a camera card")
        copy.update(project) { $0.secondary = nil }
        copy.save { $0.backups = [request] }
        try require(copy.expectsBackupVolume(roots[0]) && copy.expectsBackupVolume(target.path)
                    && !copy.expectsBackupVolume(roots[1]), "automatic card detection blocked a waiting backup")
        copy.changeBackup(request.id) { $0.state = .cancelled }
        try require(!copy.expectsBackupVolume(roots[0]), "a cancelled request still claimed its source")
        // Wrap view: every unfinished archive copy counts against its roll.
        func left(_ state: BackupRequest.State, old: Bool = false) -> [BackupRequest] {
            var item = request
            item.id = UUID()
            item.state = state
            item.message = "Drive was full"
            if old { item.context.parentRun = UUID() }
            book.save { $0.backups.insert(item, at: 0) }
            defer { book.save { $0.backups.removeAll { $0.id == item.id } } }
            let roll = book.data.rolls.first { $0.runID == held.runID }!
            let csv = book.csv([roll])
            return csv.contains("\(state.rawValue): \(item.roll)") ? book.unfinishedBackups(roll) : []
        }
        try require([.waiting, .running, .failed].allSatisfy { left($0).count == 1 },
                    "an unfinished archive copy is missing from Roll call or its CSV")
        try require(left(.done).isEmpty && left(.cancelled).isEmpty, "a finished or cancelled archive still counts")
        try require(book.data.rolls.filter { $0.runID != held.runID }.allSatisfy { book.unfinishedBackups($0).isEmpty },
                    "an archive counted against another roll")
        try require(left(.failed, old: true).count == 1, "a failed archive of an earlier offload was dropped")
        var settled = request
        settled.id = UUID()
        settled.state = .done
        book.save { $0.backups = [settled] }
        try require(left(.failed, old: true).isEmpty && left(.waiting, old: true).count == 1,
                    "a verified archive did not settle the earlier failure")
        var gaveUp = request
        gaveUp.id = UUID()
        gaveUp.state = .failed
        book.save { $0.backups = [gaveUp] }
        model.cancelBackup(gaveUp)
        try require(book.data.backups.first?.state == .cancelled, "a failed archive could not be cancelled")
        book.save { $0.backups = [] }
        try require(model.backupPlan(request)?.args.contains("--secondary-of=\(held.runID.uuidString)") == true,
                    "archive plan lost its original receipt")
        if let row {
            try await checkBackupSources(model, roll: row, target: target)
        } else { throw ProductionError("Missing roll to test source choice") }
        // An archive that finds its source damaged has checked that backup.
        let archived = Job(label: "A001", sourcePath: roots[0] + "/A001", destinations: [request.base])
        archived.launchPlanSnapshot = held.launchPlanSnapshot
        archived.launchPlanSnapshot?.shoot = request.context
        archived.phase = .failed
        archived.error("not enough space on the drive holding \(request.base): this card needs about 6 GB, and 1 GB is free.")
        // A newer job that counts on the same folder.
        let again = Job(label: "A001", sourcePath: held.sourcePath, destinations: held.destinations)
        again.phase = .done
        again.laneRoots = held.laneRoots
        model.jobs.append(again)
        let wasSafe = held.safeToWipe
        model.recordDamagedArchiveSource(archived)
        try require(wasSafe && held.safeToWipe && !held.hasCustodyFailure, "a full archive drive withdrew the card's clearance")
        // A drive of the same name that was in place for another job.
        let elsewhere = Job(label: "A001", sourcePath: held.sourcePath, destinations: held.destinations)
        elsewhere.phase = .done
        elsewhere.laneRoots = held.laneRoots
        if let plan = held.launchPlanSnapshot {
            elsewhere.launchPlanSnapshot = JournalLaunchPlan(
                src: plan.src, rawRoots: plan.rawRoots, destinations: plan.destinations, args: plan.args,
                enginePython: plan.enginePython, engineRoot: plan.engineRoot, sourceVolumeUUID: plan.sourceVolumeUUID,
                rootVolumeUUIDs: plan.rootVolumeUUIDs.map { _ in "another drive" }, sourceFileID: plan.sourceFileID,
                rootFileIDs: plan.rootFileIDs, mirroredFolder: plan.mirroredFolder,
                organizationFolder: plan.organizationFolder, cardLabel: plan.cardLabel)
        }
        try require(!AppModel.isOnAnotherVolume(held.laneRoots[0], of: elsewhere, than: nil)
                    && AppModel.isOnAnotherVolume(held.laneRoots[0], of: elsewhere, than: "this drive")
                    && !AppModel.isOnAnotherVolume(held.laneRoots[0], of: elsewhere, than: "another drive"),
                    "drives with one name were not told apart")
        // The archive is still copying its other clips.
        archived.phase = .copying
        archived.error("clip.mov does not match the incoming ASC MHL (xxh64). Keep the original and recover this file from another copy.")
        model.recordDamagedArchiveSource(archived)
        try require(archived.isRunning && archived.archiveDamageRecorded
                    && !held.safeToWipe && held.hasCustodyFailure && again.hasCustodyFailure,
                    "a damaged backup left its card safe to clear while the archive ran")
        archived.phase = .failed
        archived.error("two.mov does not match the incoming ASC MHL (xxh64). Keep the original and recover this file from another copy.")
        model.recordDamagedArchiveSource(archived)
        let damage = held.wipeBlockers.filter { $0.hasPrefix("a later verification found damage") }
        try require(damage.count == 1 && damage[0].contains("2"), "one damaged folder was listed twice · \(damage)")
        // One bad clip in a spot check adds to a fuller result.
        model.recordLaterVerification(folder: roots[0] + "/A001",
                                      summary: .init(passed: 0, failed: ["clip.mov"], missing: [], new: [],
                                                     unverifiable: [], chainProblems: [], seconds: 1))
        try require(held.wipeBlockers.contains(damage[0]), "a spot check erased a fuller damage report")
        // A clean check of another drive at the same path clears nothing.
        func clean(_ volume: String?) {
            model.recordLaterVerification(folder: roots[0] + "/A001",
                                          summary: .init(passed: 1, failed: [], missing: [], new: [],
                                                         unverifiable: [], chainProblems: [], seconds: 1, fNocache: true),
                                          volumeUUID: volume)
        }
        clean("another drive")
        try require(held.hasCustodyFailure, "a clean check of another drive cleared this one's damage")
        clean(nil)
        try require(!held.hasCustodyFailure && !held.safeToWipe, "a clean check of the same drive did not settle its damage")
        // Job History is bounded. The roll still has to hear about it.
        let live = model.jobs, rolls = book.data.rolls
        guard let roll = rolls.first(where: { $0.runID == held.runID }) else { throw ProductionError("No roll") }
        model.jobs = []
        book.editRoll(roll.id) { $0.stage = .verified; $0.releaseRecorded = true }
        model.recordDamagedArchiveSource(archived)
        let told = book.data.rolls.first { $0.id == roll.id }
        try require(told?.stage == .attention && told?.releaseRecorded == false
                    && told?.log.last?.text.contains("found damage") == true,
                    "a roll without its job stayed cleared over a damaged backup")
        book.save { $0.rolls = rolls }
        model.jobs = live
        model.jobs.removeAll { $0.id == again.id }
        model.recordLaterVerification(folder: roots[0] + "/A001",
                                      summary: .init(passed: 0, failed: ["clip.mov"], missing: [], new: [],
                                                     unverifiable: [], chainProblems: [], seconds: 1))
        try require(!held.safeToWipe && held.hasCustodyFailure && book.data.rolls.first?.stage == .attention,
                    "damage failed to withdraw clearance")
        let refused3 = await model.approve(.qc, for: held, reviewer: "Retry")
        try require(refused3 != nil, "could approve withdrawn run")
        model.clearSource()
        try require(model.backupPlan(request) == nil, "a queued backup still ran after the source lost verification")
        try fm.moveItem(at: drives[2], to: root.appendingPathComponent("Offline"))
        try fm.createDirectory(at: drives[2], withIntermediateDirectories: true)
        try require(!request.destination.connected && model.backupPlan(request) == nil,
                    "an unrelated archive with the same name was used")

        if let home = ProcessInfo.processInfo.environment["DUMPTRUCK_HOME"],
           !home.isEmpty, fm.isExecutableFile(atPath: model.enginePython) {
            try await integration(model: model, root: root, drives: drives)
            try await resumedReview(root: root)
        }
    }
}

extension ShootDayCheck {
    private static func checkBackupDrives() throws {
        var lookups = BackupDriveLookups()
        try require(lookups.begin(["one"]), "first device lookup did not start")
        try require(!lookups.begin(["one"]) && lookups.finish().isEmpty,
                    "repeating one busy drive would spin the lookup")
        try require(lookups.begin(["one"]) && !lookups.begin(["one", "two"])
                    && !lookups.begin(["three"]) && lookups.finish() == ["one", "two", "three"],
                    "a card arriving during the probe was dropped")
        var drives: [String: BackupDrive] = [
            "card": .init(fileID: "1", disks: ["disk1"]),
            "busy": .init(fileID: "2", disks: ["disk2", "disk3"]),
            "verified": .init(fileID: "4", disks: ["disk4"]),
            "archive": .init(fileID: "5", disks: ["disk5"]),
        ]
        let pins = drives.mapValues(\.fileID)
        func separate() -> Bool {
            BackupDrive.separate(drives, busy: ["card", "busy"], source: "verified", target: "archive") { pins[$0] }
        }
        try require(separate(), "independent archive waited behind unrelated cards")
        for disk in ["disk1", "disk2", "disk3", "disk4"] {
            drives["archive"] = .init(fileID: "5", disks: [disk])
            try require(!separate(), "shared physical drive allowed concurrent archive")
        }
        drives["archive"] = .init(fileID: "swapped", disks: ["disk5"])
        try require(!separate(), "an old probe survived a remount")
        drives["archive"] = .init(fileID: "5", disks: ["disk5"])
        drives["busy"] = nil
        try require(!separate(), "missing drive information allowed concurrent archive")
    }

    private static func checkBackupSources(_ model: AppModel, roll: DayRoll, target: BackupLocation) async throws {
        let book = model.shootBook
        try checkBackupDrives()
        let saved = book.settings(roll.project).secondary
        let held = model.isDispatchPaused
        model.pauseDispatch()
        defer {
            book.save { $0.backups.removeAll() }
            book.update(roll.project) { $0.secondary = saved }
            model.isDispatchPaused = held
        }
        let paths = roll.copyFolders
        let original = model.backupSources(roll, to: target)
        try require(original.count == 2 && BackupSource.choose(original, to: target)?.source.location.path == paths[0],
                    "an older roll without readback lost its stable order")
        var info = [String: ArchiveReading]()
        for (i, source) in original.enumerated() {
            let folder = String(source.location.fileID.split(separator: ":").last!)
            let device = String(source.location.fileID.split(separator: ":").first!)
            info[paths[i]] = ArchiveReading(deviceID: device, folderID: folder,
                                            medium: i == 1 ? "ssd" : "rotational", readBps: nil)
        }
        let prior = Job(label: roll.label, sourcePath: "/card", destinations: paths)
        prior.laneRoots = paths
        let maps: [[String: ArchiveReading]?] = [nil, [:], [paths[1]: info[paths[1]]!], info]
        for map in maps {
            prior.archiveSources = map
            let encoded = try JSONEncoder().encode(JobJournalRecord(job: prior, plan: nil))
            let record = try JSONDecoder().decode(JobJournalRecord.self, from: encoded)
            try require(record.archiveSources == map, "journal changed which backups can be reused")
        }
        var trial = roll
        trial.archiveSources = ArchiveReading.readings([String: [String: Any]](), roots: paths)
        try require(model.backupSources(trial, to: target).isEmpty, "an empty verification set offered every drive")
        try require(model.unavailableBackupSource(trial, to: target).contains("fully verified"),
                    "a history-only continuation asked for a reconnect")
        trial.archiveSources = [paths[0]: info[paths[0]]!]
        try require(model.backupSources(trial, to: target).map { $0.location.path } == [paths[0]],
                    "a history-trusted SSD displaced the drive verified during this run")
        trial.archiveSources = info
        let nested = original[1].location
        try require(model.backupSources(trial, to: nested).isEmpty
                    && model.queueBackup(trial, to: nested, from: paths[0]) != nil && book.data.backups.isEmpty,
                    "the archive picker allowed a write into a different verified copy")
        let sibling = BackupLocation(path: roll.destinations[1])!
        try require(!model.backupSources(trial, to: sibling).isEmpty, "a sibling archive was treated as nested")
        let sources = model.backupSources(trial, to: target)
        let recommended = BackupSource.choose(sources, to: target)
        try require(recommended?.choice.method == "ssd" && recommended?.source.location.path == paths[1],
                    "missed the verified SSD")
        try require(recommended?.choice.description == "Preferred SSD", "the reason repeated the drive type")
        try require(BackupSource.folderLabel("/Volumes/East/Show/Camera A/A001") == "East/…/Camera A/A001"
                    && BackupSource.folderLabel("/Volumes/West/A001") == "West/A001"
                    && BackupSource.folderLabel("/private/tmp/scratch/East/A001") == "East/A001",
                    "the picker clipped the drive or the roll name")
        func menuSource(_ path: String) -> BackupSource {
            var location = original[0].location
            location.path = path
            return BackupSource(location: location, reading: nil)
        }
        let west = menuSource("/Volumes/West/First/Camera A/A001")
        let east = menuSource("/Volumes/East/First/Camera A/A001")
        let second = menuSource("/Volumes/West/Second/Camera A/A001")
        let choices = [west, east, second]
        try require(east.menuTitle(in: choices) == "East/…/Camera A/A001", "the source menu hid the roll")
        try require(west.menuTitle(in: choices) == west.location.path
                    && second.menuTitle(in: choices) == second.location.path,
                    "two copies with the same short name need their full paths")
        let refused = model.queueBackup(trial, to: target, displayedSource: original[0].location)
        try require(refused != nil && book.data.backups.isEmpty, "Auto silently switched the source shown to the operator")
        var changed = trial
        changed.volumeIDs = nil
        changed.archiveSources?[paths[1]]?.deviceID = "0"
        try require(model.backupSources(changed, to: target).count == 1,
                    "a device with the same folder ID was accepted without the original UUID")
        changed = trial
        changed.archiveSources?[paths[1]]?.folderID = "0"
        try require(model.backupSources(changed, to: target).count == 1,
                    "replacement with the same path was offered as the verified folder")
        changed = trial
        changed.volumeIDs = [paths[1]: UUID().uuidString]
        try require(model.backupSources(changed, to: target).count == 1,
                    "replacement with the same folder id on another volume was offered")
        trial.archiveSources?[paths[0]]?.readBps = 150_000_000
        trial.archiveSources?[paths[1]]?.readBps = 40_000_000
        let measured = BackupSource.choose(model.backupSources(trial, to: target), to: target)
        try require(measured?.choice.method == "readback" && measured?.source.location.path == paths[0],
                    "a slow SSD won over much faster measured readback")
        trial.archiveSources?[paths[1]]?.readBps = 148_000_000
        try require(BackupSource.choose(model.backupSources(trial, to: target), to: target)?.source.location.path == paths[1],
                    "small differences changed the stable recommendation")

        book.update(roll.project) { $0.secondary = target }
        try require(book.editRoll(roll.id) { $0.archiveSources = info }, "readback not saved")
        let control = AppControl(model: model)
        let reply = await ControlCommandsCheck.done(control, ["command": "backup-sources", "roll": roll.id.uuidString])
        let rows = reply["backupSources"] as? [[String: Any]]
        try require(rows?.last?["recommended"] as? Bool == true && rows?.last?["path"] as? String == paths[1],
                    "agent and picker disagreed on the recommended copy")
        for invalid in [roll.sourcePath ?? "", target.path, "/missing", ""] {
            let refusal = await control.perform(["command": "add-backup", "roll": roll.id.uuidString, "from": invalid])
            try require(refusal["ok"] as? Bool == false && book.data.backups.isEmpty, "unverified source fell back silently")
        }
        let queued = await ControlCommandsCheck.done(control, ["command": "add-backup", "roll": roll.id.uuidString,
                                                                "from": paths[0]])
        let entry = (queued["backups"] as? [[String: Any]])?.first
        try require(entry?["sourceChoice"] as? String == "manual" && entry?["source"] as? String == paths[0]
                    && entry?["waitReason"] != nil, "explicit choice was lost while held")
        guard let request = book.data.backups.first else { throw ProductionError("No request to retry") }
        var legacy = request
        legacy.destination = nested
        try require(model.backupPlan(legacy) == nil, "a saved archive could write over another original")
        book.changeBackup(request.id) { $0.state = .done }
        model.cancelBackup(request)
        try require(book.data.backups[0].state == .done, "a stale Cancel rewrote a finished copy")
        book.changeBackup(request.id) { $0.state = .waiting }
        model.cancelBackup(request)
        model.retryBackup(book.data.backups[0])
        try require(book.data.backups[0].source == request.source && book.data.backups[0].sourceChoice == request.sourceChoice,
                    "retry switched the selected folder")
    }

    /// Exercise the real dispatcher and archive copy with a simulated second
    /// transfer. Only the physical-store map is injected for the test folders.
    private static func dispatchBesideAnotherTransfer(_ model: AppModel, root: URL, drive: URL) throws {
        let defaults = UserDefaults.standard
        let mode = defaults.object(forKey: Pref.queueMode)
        defer { defaults.set(mode, forKey: Pref.queueMode) }
        let src = root.appendingPathComponent("Another card").path
        let lane = drive.appendingPathComponent("B002").path
        for path in [src, lane] {
            try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        }
        let plan = try model.buildPlan(src: src, rawRoots: [drive.path], cardLabel: "B002").get()
        let other = Job(label: "B002", sourcePath: src, destinations: plan.dests)
        other.phase = .copying
        other.launchPlanSnapshot = model.journalPlan(plan)
        other.laneRoots = [lane]
        model.jobs.append(other)
        defer { model.jobs.removeAll { $0.id == other.id } }
        let book = model.shootBook
        let request = book.data.backups[0]
        let from = request.source.path, to = request.destination.path
        var disks = [String: BackupDrive]()
        for (path, disk) in [(src, "disk1"), (drive.path, "disk2"), (lane, "disk2"), (from, "disk3"), (to, "disk4")] {
            guard let id = AppModel.fileID(path) else { throw ProductionError("Missing backup check folder") }
            disks[path] = BackupDrive(fileID: id, disks: [disk])
        }
        func mustWait(_ why: String, _ map: [String: BackupDrive]) throws {
            model.dispatchNextBackup(drives: map)
            try require(book.data.backups[0].state == .waiting, "archive started despite \(why)")
        }
        defaults.set("off", forKey: Pref.queueMode)
        try mustWait("queue hold", disks)
        defaults.set("single", forKey: Pref.queueMode)
        model.resumeDispatch()
        try mustWait("one at a time", disks)
        defaults.set("off", forKey: Pref.queueMode)
        let staged = model.journalPlan(plan)
        other.launchPlanSnapshot = JournalLaunchPlan(
            src: staged.src, rawRoots: staged.rawRoots, destinations: staged.destinations,
            args: staged.args + ["--selection"], enginePython: staged.enginePython, engineRoot: staged.engineRoot,
            sourceVolumeUUID: staged.sourceVolumeUUID, rootVolumeUUIDs: staged.rootVolumeUUIDs,
            sourceFileID: staged.sourceFileID, rootFileIDs: staged.rootFileIDs,
            mirroredFolder: staged.mirroredFolder, organizationFolder: staged.organizationFolder, cardLabel: staged.cardLabel)
        try mustWait("a selection manifest with its actual source on another disk", disks)
        other.launchPlanSnapshot = staged
        var shared = disks
        shared[to] = BackupDrive(fileID: request.destination.fileID, disks: ["disk2", "disk4"])
        try mustWait("a shared physical drive", shared)
        var stale = disks
        stale[from] = BackupDrive(fileID: "replaced", disks: ["disk3"])
        try mustWait("a stale drive lookup", stale)
        other.laneRoots.append(root.path)
        try mustWait("an additional active destination", disks)
        other.laneRoots.removeLast()
        let fm = FileManager.default
        let day = (request.base as NSString).deletingLastPathComponent
        let createdDay = !fm.fileExists(atPath: day)
        try fm.createDirectory(atPath: request.roll, withIntermediateDirectories: true)
        guard let baseID = AppModel.fileID(request.base), let rollID = AppModel.fileID(request.roll)
        else { throw ProductionError("Missing archive folders") }
        var nested = disks
        try mustWait("a new mount below the output root", nested)
        nested[request.base] = BackupDrive(fileID: baseID, disks: ["disk4"])
        nested[request.roll] = BackupDrive(fileID: rollID, disks: ["disk1"])
        try mustWait("the card folder is mounted on the busy drive", nested)
        nested[request.roll] = BackupDrive(fileID: "replaced", disks: ["disk4"])
        try mustWait("the archive folder was replaced", nested)
        try fm.removeItem(atPath: request.base)
        if createdDay { try fm.removeItem(atPath: day) }
        else if let id = AppModel.fileID(day) { disks[day] = BackupDrive(fileID: id, disks: ["disk4"]) }
        guard let backup = model.backupPlan(request) else { throw ProductionError("Invalid archive plan") }
        let archive = Job(label: request.label, sourcePath: from, destinations: backup.dests)
        archive.launchPlanSnapshot = model.journalPlan(backup)
        archive.phase = .copying
        archive.laneRoots = [to]
        model.jobs.append(archive)
        other.phase = .queued
        // The card may be the only copy of its footage. It starts even on the
        // drives the archive is using, and even while the archive is paused.
        try require(model.activeArchive === archive && model.canLaunchBesideArchive(other, drives: shared),
                    "a camera card waited for an archive on the same drive")
        // Only the archive is running for these: the waiting card would refuse its own drive.
        model.jobs.removeAll { $0.id == other.id }
        archive.laneRoots = [request.roll]
        for path in [request.source.path, request.destination.path] {
            try require(model.assignmentBlockedReason(path, as: .source) != nil, "an archive's drive was offered as a card")
        }
        try require(model.assignmentBlockedReason(to, as: .destination) == nil
                    && model.assignmentBlockedReason((from as NSString).deletingLastPathComponent, as: .destination) == nil,
                    "a drive an archive is using was refused as a card destination")
        try require(model.assignmentBlockedReason(from, as: .destination) != nil
                    && model.assignmentBlockedReason(request.base, as: .destination) != nil,
                    "a card could be copied into the archive's own folder")
        archive.laneRoots = [to]
        model.jobs.append(other)
        archive.markPaused()
        try require(model.canLaunchBesideArchive(other, drives: nil), "a camera card waited for a paused archive")
        model.resume(job: archive)
        let second = Job(label: request.label, sourcePath: from, destinations: backup.dests)
        second.launchPlanSnapshot = archive.launchPlanSnapshot
        second.phase = .queued
        try require(!model.canLaunchBesideArchive(second, drives: disks), "two archives ran at once")
        model.jobs.removeAll { $0.id == archive.id }
        other.phase = .copying
        model.dispatchNextBackup(drives: disks)
        try require(book.data.backups[0].state == .running && book.data.backups[0].concurrent == true,
                    "a verified backup on separate drives did not start")
    }

    private static func integration(model: AppModel, root: URL, drives: [URL]) async throws {
        let source = root.appendingPathComponent("Sound")
        let wav = try Data(contentsOf: source.appendingPathComponent("Boom.wav"))
        let book = model.shootBook
        book.update("On location") { $0.secondary = BackupLocation(path: drives[2].path) }
        let plan = try model.buildPlan(src: source.path, rawRoots: [drives[0].path], cardLabel: "S001").get()
        try require(plan.args.contains("--reverify-existing"), "automatic backup trusted earlier files without checksums")
        let candidate = BatchSourceCandidate(path: source.path)
        candidate.customLabel = "S001"
        let jobs = try model.queueBatch(plans: [(candidate, plan)]).get()
        guard let sound = jobs.first else { throw ProductionError("No sound job") }
        model.pauseDispatch()
        try await wait("sound copy") { !sound.isRunning }
        try require(sound.fullyVerified && !sound.safeToWipe,
                    "folder verdict · \(sound.messages.map(\.text)) \(model.journalError ?? "")")
        try require(!book.data.backups.isEmpty, "verified roll did not enter the backup queue · \(sound.messages.map(\.text)) · \(sound.wipeBlockers)")
        try dispatchBesideAnotherTransfer(model, root: root, drive: drives[1])
        try await wait("archive copy") { book.data.backups[0].state != .waiting && book.data.backups[0].state != .running }
        let backup = book.data.backups[0]
        try require(backup.sourceChoice?.reading?.folderID == backup.source.fileID.split(separator: ":").last.map(String.init)
                    && backup.sourceChoice?.method == "only", "verification did not record the archive source folder")
        try require(backup.state == .done && book.data.backups.count == 1,
                    "archive job did not finish · \(backup.message) · \(model.jobs.first?.messages.map(\.text) ?? [])")
        let copy = try Data(contentsOf: URL(fileURLWithPath: backup.roll).appendingPathComponent("Boom.wav"))
        try require(copy == wav, "the secondary copy changed")
        try require(book.csv(book.data.rolls).contains(backup.roll), "CSV lost the archive location")
        let partial = book.data.rolls.first { $0.runID == sound.runID }
        try require(partial?.wholeCardVerified == false && partial?.status == "Folder only"
                    && backup.scope == .folder && book.csv(book.data.rolls).contains("Folder only"),
                    "partial folder became a whole roll")
        try require(model.journalError == nil, "invalid archive job history")
        let audit = book.audit
        audit.select(drives[2].path)
        audit.run(model)
        try await wait("drive check") { !audit.task.running }
        try require(audit.rows.count == 1 && audit.rows.first?.summary.isClean == true && audit.task.error == nil,
                    "drive check · \(audit.task.error ?? audit.problems.joined())")
        let clips = book.library
        clips.search(model, run: sound.runID)
        try await wait("clip search") { !clips.searchTask.running && !clips.detailsTask.running }
        try require(clips.detail?.clip.name == "Boom.wav" && clips.detail?.copies.count == 2,
                    "archive missing from catalog · \(clips.searchTask.error ?? clips.detailsTask.error ?? "")")
        clips.show(model, save: (true, "Boom track"))
        try await wait("editorial notes") { !clips.searchTask.running && !clips.detailsTask.running }
        try require(clips.detail?.clip.flagged == true && clips.detail?.notes == "Boom track", "notes were lost")
        if let location = clips.detail?.copies.first, let clip = clips.detail?.clip {
            try require(location.playbackURL(bytes: Int64(wav.count), book: book) != nil,
                        "the original clip was refused for playback")
            clips.scan(model, clip: clip, location: location, wholeRoll: true)
            try await wait("sound QC") {
                !clips.qcTask.running && !clips.searchTask.running && !clips.detailsTask.running
            }
            try require(clips.qcTask.error == nil && clips.detail?.clip.status == "Passed",
                        "sound check · \(clips.qcTask.error ?? clips.detail?.findings.joined() ?? "")")
            clips.scan(model, clip: clip, location: location, wholeRoll: true, quick: true)
            try await wait("quick check") {
                !clips.qcTask.running && !clips.searchTask.running && !clips.detailsTask.running
            }
            try require(clips.outcome.contains("1 not ProRes, skipped") && clips.detail?.clip.status == "Passed",
                        "quick check replaced a full result · \(clips.qcTask.error ?? clips.outcome)")
            try require(!location.secondary, "search selected the archive instead of the primary")
            try Data("short".utf8).write(to: URL(fileURLWithPath: location.path))
            try require(location.playbackURL(bytes: Int64(wav.count), book: book) == nil,
                        "playback accepted the wrong file size")
            clips.scan(model, clip: clip, location: location, wholeRoll: false)
            try await wait("clip mismatch") {
                !clips.qcTask.running && !clips.searchTask.running && !clips.detailsTask.running
            }
            try require(sound.hasCustodyFailure && clips.detail?.clip.status == "Check"
                        && book.data.rolls.first { $0.runID == sound.runID }?.stage == .attention,
                        "receipt mismatch did not flag the original transfer")
            try await ControlCommandsCheck.media(model, damaged: drives[0], archive: URL(fileURLWithPath: backup.roll))
        }
        let reopened = ShootBook(url: book.url)
        try require(reopened.data.backups.first?.state == .done && reopened.data.rolls.count == 3,
                    "archive became a new camera card")
    }
}

extension ShootDayCheck {
    /// The real engine, except that plain folders count as a card and as
    /// separate drives. The shipped engine has no such switch.
    private static func engineWithFolderDrives(in root: URL) throws -> URL {
        let fm = FileManager.default
        let real = URL(fileURLWithPath: EngineRootResolver.resolve())
        let copy = root.appendingPathComponent("engine")
        try fm.createDirectory(at: copy, withIntermediateDirectories: true)
        try fm.copyItem(at: real.appendingPathComponent("dumptruck"), to: copy.appendingPathComponent("dumptruck"))
        try fm.createSymbolicLink(at: copy.appendingPathComponent(".venv"),
                                  withDestinationURL: real.appendingPathComponent(".venv"))
        for (name, code) in [
            ("engine", "_is_volume_root = lambda *_: True"),
            ("qc", "decode = lambda *_, **__: (['Video stream 0 has 1 frame of 9 with damaged picture data.'], [], 9, True)"),
            ("macio", "physical_stores = lambda path, _depth=0: frozenset(p for p in str(path).split('/') if p.startswith('Disk '))"),
        ] {
            let url = copy.appendingPathComponent("dumptruck/\(name).py")
            // Ahead of the entry point, so a module started with -m has it too.
            var parts = try String(contentsOf: url, encoding: .utf8).components(separatedBy: "\nif __name__ ==")
            parts[0] += "\n\n\(code)\n"
            try parts.joined(separator: "\nif __name__ ==").write(to: url, atomically: true, encoding: .utf8)
        }
        return copy
    }

    private static func resumedReview(root: URL) async throws {
        let fm = FileManager.default, defaults = UserDefaults.standard
        let engine = defaults.object(forKey: "engineRoot")
        defer { defaults.set(engine, forKey: "engineRoot") }
        defaults.set(try engineWithFolderDrives(in: root).path, forKey: "engineRoot")
        let card = root.appendingPathComponent("Disk Card")
        let drives = ["Disk West", "Disk East"].map { root.appendingPathComponent($0) }
        for dir in [card] + drives { try fm.createDirectory(at: dir, withIntermediateDirectories: true) }
        let clip = card.appendingPathComponent("clip.mov")
        try Data(repeating: 7, count: 3_000_000).write(to: clip)
        try Data("sidecar".utf8).write(to: card.appendingPathComponent("clip.xml"))
        let copies = drives.map { $0.appendingPathComponent("R001/clip.mov") }

        // A new watch still receives events from files written just before it.
        func settle() async throws { try await Task.sleep(nanoseconds: 1_500_000_000) }
        try await settle()

        var launches = 0
        func relaunch(from old: AppModel?) throws -> AppModel {
            launches += 1
            let home = root.appendingPathComponent("review-\(launches)")
            if launches > 1 {
                try fm.copyItem(at: root.appendingPathComponent("review-\(launches - 1)"), to: home)
            }
            old?.clearSource()
            return AppModel(journal: JobJournal(url: home.appendingPathComponent("jobs.json"), historyLimit: 20))
        }
        func pending(_ model: AppModel, _ run: UUID) throws -> Job {
            guard let job = model.jobs.first(where: { $0.runID == run }) else { throw ProductionError("review job was lost") }
            return job
        }
        func check(_ model: AppModel, _ run: UUID, during: () throws -> Void = {}) async throws -> String? {
            let review = model.shootBook.review
            review.start(try pending(model, run), model: model)
            try during()
            try await wait("review check") { !review.task.running && review.run == nil }
            let job = try pending(model, run)
            try await wait("copy watch") { !job.destinationCheckPending }
            return review.refusals[run]
        }

        var model = try relaunch(from: nil)
        model.shootBook.update("On location") {
            $0.rules = ClearanceRules(copies: 2, requireQC: true, requireEditorial: true)
        }
        let plan = try model.buildPlan(src: card.path, rawRoots: drives.map(\.path), cardLabel: "R001").get()
        let candidate = BatchSourceCandidate(path: card.path)
        candidate.customLabel = "R001"
        guard let live = try model.queueBatch(plans: [(candidate, plan)]).get().first else { throw ProductionError("No review job") }
        let run = live.runID
        try await wait("review offload") { !live.isRunning && !live.destinationCheckPending }
        try require(live.awaitingApproval, "offload did not wait for sign-off · \(live.wipeBlockers) · \(live.messages.map(\.text))")
        let signed = await model.approve(.qc, for: live, reviewer: "Picture lead")
        try require(signed == nil, signed ?? "")

        // A relaunch ends the watch. Nothing can be signed until a new check.
        model = try relaunch(from: model)
        var job = try pending(model, run)
        try require(live.archiveSources != nil && job.archiveSources == live.archiveSources,
                    "a relaunch lost which backups were reread")
        try require(job.restoredFromJournal && job.onlyApprovalsPending && !job.awaitingApproval,
                    "a relaunch kept release authority")
        let refused4 = await model.approve(.editorial, for: job, reviewer: "Editor")
        try require(refused4 != nil && !job.safeToWipe,
                    "a restored review was signed off without a new check")

        // Each of these must refuse before or after reading, and never resume.
        func refuses(_ words: String, _ change: () throws -> Void, undo: () throws -> Void) async throws {
            try change()
            let reason = try await check(model, run)
            let after = try pending(model, run)
            try require(reason?.contains(words) == true, "expected “\(words)” · got \(reason ?? "a resumed review")")
            try require(!after.awaitingApproval && !after.safeToWipe, "a refused check restored authority · \(words)")
            try undo()
            try await settle()
        }
        let away = root.appendingPathComponent("Away")
        try await refuses("Connect the original card", { try fm.moveItem(at: card, to: away) },
                          undo: { try fm.moveItem(at: away, to: card) })
        try await refuses("Connect the drive", { try fm.moveItem(at: drives[1], to: away) },
                          undo: { try fm.moveItem(at: away, to: drives[1]) })
        let extra = card.appendingPathComponent("new take.mov")
        try await refuses("did not copy: new take.mov", { try Data("new".utf8).write(to: extra) },
                          undo: { try fm.removeItem(at: extra) })
        let footage = try Data(contentsOf: clip)
        try await refuses("the card no longer matches", { try Data(repeating: 8, count: footage.count).write(to: clip) },
                          undo: { try footage.write(to: clip) })
        let roll = model.shootBook.data.rolls.first { $0.runID == run }!
        try await refuses("offloaded again", { model.shootBook.editRoll(roll.id) { $0.runID = UUID() } },
                          undo: { model.shootBook.editRoll(roll.id) { $0.runID = run } })

        let newer = Job(label: "R002", sourcePath: card.path, destinations: drives.map(\.path))
        newer.launchPlanSnapshot = job.launchPlanSnapshot
        newer.phase = .done
        newer.startedDate = Date()
        try await refuses("offloaded again as R002", { model.jobs.append(newer) },
                          undo: { model.jobs.removeAll { $0 === newer } })

        // One that never started copied nothing, so it decides nothing.
        newer.startedDate = nil
        model.jobs.append(newer)
        let blocked = model.reviewRefusal(try pending(model, run))
        try require(blocked == nil, "a job that never started blocked the review")
        model.jobs.removeAll { $0 === newer }

        // The app's own watch must catch a change that is put back.
        let blink = try await check(model, run) {
            try Data("brief".utf8).write(to: extra)
            try fm.removeItem(at: extra)
        }
        job = try pending(model, run)
        try require(blink?.contains("card changed during the check") == true && !job.awaitingApproval,
                    "a change during the check was missed · \(blink ?? "")")

        try await settle()

        // The same card and copies: the review continues where it stopped.
        var reason = try await check(model, run)
        job = try pending(model, run)
        try require(reason == nil && job.awaitingApproval && job.pendingApprovals == [.editorial]
                    && model.approvalRefusal(job) == nil, "unchanged card did not resume · \(reason ?? model.approvalRefusal(job) ?? "")")
        try require(model.shootBook.data.rolls.first { $0.runID == run }?.log.last?.text.contains("Every file matched") == true
                    && model.shootBook.data.rolls.count == 1 && model.shootBook.data.backups.isEmpty,
                    "resuming did not stay on the original roll")
        // A change after the check, before the signature.
        // No wait here: the signature must not beat the change event.
        try Data("late".utf8).write(to: extra)
        let refused5 = await model.approve(.editorial, for: job, reviewer: "Editor")
        try require(refused5 != nil && !job.safeToWipe,
                    "a card changed after the check was released")
        try fm.removeItem(at: extra)
        try await settle()

        // A new date alone reaches no watch. The refusal must lead back to a new check.
        reason = try await check(model, run)
        job = try pending(model, run)
        try require(reason == nil && model.approvalRefusal(job) == nil, "card did not resume · \(reason ?? "")")
        try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_000_000)], ofItemAtPath: clip.path)
        let redated = await model.approve(.editorial, for: job, reviewer: "Editor")
        try require(redated != nil && !job.safeToWipe && model.approvalRefusal(job) != nil && model.reviewRefusal(job) == nil,
                    "a refused sign-off left no way to check the card again")

        // A card that changes while the roll's record is being saved.
        try await settle()
        reason = try await check(model, run)
        job = try pending(model, run)
        try require(reason == nil && model.approvalRefusal(job) == nil, "redated card did not resume · \(reason ?? "")")
        let before = model.shootBook.data.rolls.first { $0.runID == run }
        // The save is held long enough for macOS to report the change.
        let saving = model.shootBook.objectWillChange.sink { _ in
            guard !fm.fileExists(atPath: extra.path) else { return }
            try? Data("late".utf8).write(to: extra)
            Thread.sleep(forTimeInterval: 0.5)
        }
        let unsaved = await model.approve(.editorial, for: job, reviewer: "Editor")
        saving.cancel()
        try require(fm.fileExists(atPath: extra.path), "the record was saved without the change")
        try require(unsaved != nil && !job.safeToWipe && job.pendingApprovals == [.editorial],
                    "a card changed during the last save was released")
        try require(model.shootBook.data.rolls.first { $0.runID == run } == before, "a withdrawn sign-off stayed on the roll")
        try fm.removeItem(at: extra)

        // A copy that changes during the last look, just before the release.
        try await settle()
        reason = try await check(model, run)
        job = try pending(model, run)
        try require(reason == nil && model.approvalRefusal(job) == nil, "redated card did not resume · \(reason ?? "")")
        let late = copies[0], proven = try fm.attributesOfItem(atPath: late.path)[.modificationDate]!
        let writer = Task.detached {
            try await Task.sleep(nanoseconds: 420_000_000)
            try Data(repeating: 9, count: footage.count).write(to: late)
        }
        let raced = await model.approve(.editorial, for: job, reviewer: "Editor")
        try await writer.value
        try require(raced != nil && !job.safeToWipe, "a copy changed during the sign-off was released")
        try await wait("change during sign-off") { job.destinationAuthorityWithdrawn != nil }
        try footage.write(to: late)
        try fm.setAttributes([.modificationDate: proven], ofItemAtPath: late.path)

        // The staged card resumes too, on the staged card's own watch.
        try require(model.assign(card.path, as: .source), "review card could not be staged")
        try await wait("review card inspection") { !model.inspecting }
        reason = try await check(model, run)
        job = try pending(model, run)
        try require(reason == nil && model.approvalRefusal(job) == nil, "staged card did not resume · \(reason ?? "")")
        try Data(repeating: 9, count: footage.count).write(to: copies[0])
        let refused6 = await model.approve(.editorial, for: job, reviewer: "Editor")
        try require(refused6 != nil && !job.safeToWipe,
                    "a changed copy was released")
        try await wait("late copy change") { job.destinationAuthorityWithdrawn != nil }

        // The changed copy is found by the next check and marked as damaged.
        reason = try await check(model, run)
        job = try pending(model, run)
        try require(reason?.contains("no longer matches") == true && job.hasCustodyFailure && !job.onlyApprovalsPending
                    && model.shootBook.data.rolls.first?.stage == .attention, "a damaged copy was not flagged · \(reason ?? "")")
        try footage.write(to: copies[0])
        try require(model.reviewRefusal(job) != nil, "recorded damage could be skipped")
        model.recordLaterVerification(folder: drives[0].path + "/R001",
                                      summary: .init(passed: 2, failed: [], missing: [], new: [],
                                                     unverifiable: [], chainProblems: [], seconds: 1, fNocache: false))
        try require(job.hasCustodyFailure && model.reviewRefusal(job) != nil,
                    "a cached recheck brought a damaged copy back into review")
        model.recordLaterVerification(folder: drives[0].path + "/R001",
                                      summary: .init(passed: 2, failed: [], missing: [], new: [],
                                                     unverifiable: [], chainProblems: [], seconds: 1, fNocache: true))

        // The last check and sign-off, both from the command line.
        model = try relaunch(from: model)
        job = try pending(model, run)
        let resumed = try await ControlCommandsCheck.finish(
            AppControl(model: model), ["command": "review", "job": job.id.uuidString])
        job = try pending(model, run)
        try await wait("copy watch") { !job.destinationCheckPending }
        try require(resumed["clean"] as? Bool == true && job.awaitingApproval, "repaired copy did not resume · \(resumed)")
        await ControlCommandsCheck.signOff(model, job)
        try require(job.safeToWipe && model.isCurrentSourceVerdict(job), "the last sign-off did not release the card")
        try require(JobJournalRecord(job: job, plan: job.launchPlanSnapshot).recordedWithdrawal == nil,
                    "history would list a repaired copy as damaged after a relaunch")
        try await rereadClips(model, job, card: card, clip: clip, footage: footage)
        model = try relaunch(from: model)
        job = try pending(model, run)
        try require(model.journalError == nil && job.approvals.count == 2, "sign-offs were lost")
        try require(job.destinationAuthorityWithdrawn?.hasPrefix(Job.readErrorPrefix) == true, "a relaunch forgot the read error")
    }

    /// The card is asked about damaged frames in a copy that matches its checksum.
    private static func rereadClips(_ model: AppModel, _ job: Job, card: URL, clip: URL, footage: Data) async throws {
        let fm = FileManager.default, clips = model.shootBook.library
        func settled(_ what: String) async throws {
            try await wait(what) { !clips.qcTask.running && !clips.searchTask.running && !clips.detailsTask.running }
        }
        func reread() async throws -> String {
            guard let found = clips.detail?.clip else { throw ProductionError("No clip to reread") }
            clips.reread(model, clip: found, wholeRoll: true)
            try await settled("card reread")
            return clips.qcTask.error ?? clips.rereadRefusal?.reason ?? clips.detail?.findings.last ?? ""
        }
        clips.query = "clip.mov"
        clips.search(model, run: job.runID)
        try await settled("damaged clip search")
        guard let copy = clips.detail?.copies.first, let found = clips.detail?.clip else { throw ProductionError("No copy to check") }
        try require(clips.detail?.suspect == false, "an unchecked clip was called damaged")
        clips.scan(model, clip: found, location: copy, wholeRoll: true)
        try await settled("damaged clip check")
        try require(clips.detail?.suspect == true && clips.detail?.suspects == 1,
                    "damaged clip was not offered for a reread · \(clips.detail?.findings ?? [])")

        var answer = try await reread()
        try require(answer.contains("recorded damaged") && job.safeToWipe && model.isCurrentSourceVerdict(job),
                    "damage from the camera changed clearance · \(answer)")

        let away = card.deletingLastPathComponent().appendingPathComponent("Away")
        try fm.moveItem(at: card, to: away)
        answer = try await reread()
        try require(answer.contains("Connect the original card"), "missing card · \(answer)")
        try fm.moveItem(at: away, to: card)

        // The same name and size with other bytes, first with another date.
        let original = card.deletingLastPathComponent().appendingPathComponent("Disk East/R001/clip.mov")
        let date = try fm.attributesOfItem(atPath: original.path)[.modificationDate]!
        try Data(repeating: 5, count: footage.count).write(to: clip)
        try fm.setAttributes([.modificationDate: (date as! Date).addingTimeInterval(400)], ofItemAtPath: clip.path)
        answer = try await reread()
        try require(answer.contains("different file") && job.destinationAuthorityWithdrawn == nil,
                    "another recording was called a read error · \(answer)")
        try fm.setAttributes([.modificationDate: date], ofItemAtPath: clip.path)
        answer = try await reread()
        try require(answer.hasPrefix("Read error") && job.destinationAuthorityWithdrawn?.contains("clip.mov") == true
                    && !model.isCurrentSourceVerdict(job), "a read error left the card cleared · \(answer)")
        try footage.write(to: clip)
        try fm.setAttributes([.modificationDate: date], ofItemAtPath: clip.path)
    }
}
