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
        try require(model.approve(.qc, for: held, reviewer: " ") != nil, "empty approval was accepted")
        let first = model.approve(.qc, for: held, reviewer: "Picture lead")
        try require(first == nil && !held.safeToWipe, first ?? "one approval released a two-approval card")
        try require(model.approve(.qc, for: held, reviewer: "Duplicate") != nil, "duplicate approval")
        let second = model.approve(.editorial, for: held, reviewer: "Editor")
        try require(second == nil && held.safeToWipe, second ?? "second approval was lost")
        let row = book.data.rolls.first { $0.runID == held.runID }
        try require(row?.approvals.count == 2 && row?.department == "Camera A", "did not match roll call")
        let handoff = book.csv(book.data.rolls)
        try require(handoff.contains("Picture lead") && handoff.contains("Whole card") && handoff.contains(held.runID.uuidString)
                    && handoff.contains(roots[0] + "/A001"), "CSV lost approval or receipt details")
        model.recordLaterVerification(folder: roots[0] + "/A001",
                                      summary: .init(passed: 0, failed: ["clip.mov"], missing: [], new: [],
                                                     unverifiable: [], chainProblems: [], seconds: 1))
        try require(!held.safeToWipe && held.hasCustodyFailure && book.data.rolls.first?.stage == .attention,
                    "damage failed to withdraw clearance")
        try require(model.approve(.qc, for: held, reviewer: "Retry") != nil, "could approve withdrawn run")
        model.clearSource()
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
        try require(model.backupPlan(request)?.args.contains("--secondary-of=\(held.runID.uuidString)") == true,
                    "archive plan lost its original receipt")
        try fm.moveItem(at: drives[2], to: root.appendingPathComponent("Offline"))
        try fm.createDirectory(at: drives[2], withIntermediateDirectories: true)
        try require(model.backupPlan(request) == nil, "an unrelated archive with the same name was used")

        if let home = ProcessInfo.processInfo.environment["DUMPTRUCK_HOME"],
           !home.isEmpty, fm.isExecutableFile(atPath: model.enginePython) {
            try await integration(model: model, root: root, drives: drives)
        }
    }
}

extension ShootDayCheck {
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
        try await wait("sound copy") { !sound.isRunning }
        try require(sound.fullyVerified && !sound.safeToWipe,
                    "folder verdict · \(sound.messages.map(\.text)) \(model.journalError ?? "")")
        try require(!book.data.backups.isEmpty, "verified roll did not enter the backup queue · \(sound.messages.map(\.text)) · \(sound.wipeBlockers)")
        try await wait("archive copy") { book.data.backups[0].state != .waiting && book.data.backups[0].state != .running }
        let backup = book.data.backups[0]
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
        if let location = clips.detail?.copies.first {
            try require(location.playbackURL(bytes: Int64(wav.count), book: book) != nil,
                        "the original clip was refused for playback")
            clips.scan(model, location: location, wholeRoll: true)
            try await wait("sound QC") {
                !clips.qcTask.running && !clips.searchTask.running && !clips.detailsTask.running
            }
            try require(clips.qcTask.error == nil && clips.detail?.clip.status == "Passed",
                        "sound check · \(clips.qcTask.error ?? clips.detail?.findings.joined() ?? "")")
            clips.scan(model, location: location, wholeRoll: true, quick: true)
            try await wait("quick check") {
                !clips.qcTask.running && !clips.searchTask.running && !clips.detailsTask.running
            }
            try require(clips.outcome.contains("1 not ProRes, skipped") && clips.detail?.clip.status == "Passed",
                        "quick check replaced a full result · \(clips.qcTask.error ?? clips.outcome)")
            try require(!location.secondary, "search selected the archive instead of the primary")
            try Data("short".utf8).write(to: URL(fileURLWithPath: location.path))
            try require(location.playbackURL(bytes: Int64(wav.count), book: book) == nil,
                        "playback accepted the wrong file size")
            clips.scan(model, location: location, wholeRoll: false)
            try await wait("clip mismatch") {
                !clips.qcTask.running && !clips.searchTask.running && !clips.detailsTask.running
            }
            try require(sound.hasCustodyFailure && clips.detail?.clip.status == "Check"
                        && book.data.rolls.first { $0.runID == sound.runID }?.stage == .attention,
                        "receipt mismatch did not flag the original transfer")
        }
        let reopened = ShootBook(url: book.url)
        try require(reopened.data.backups.first?.state == .done && reopened.data.rolls.count == 3,
                    "archive became a new camera card")
    }
}
