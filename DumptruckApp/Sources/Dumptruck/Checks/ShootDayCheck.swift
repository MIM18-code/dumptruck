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
        model.recordLaterVerification(folder: roots[0] + "/A001",
                                      summary: .init(passed: 0, failed: ["clip.mov"], missing: [], new: [],
                                                     unverifiable: [], chainProblems: [], seconds: 1))
        try require(!held.safeToWipe && held.hasCustodyFailure && book.data.rolls.first?.stage == .attention,
                    "damage failed to withdraw clearance")
        let refused3 = await model.approve(.qc, for: held, reviewer: "Retry")
        try require(refused3 != nil, "could approve withdrawn run")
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
        try fm.moveItem(at: drives[2], to: root.appendingPathComponent("Offline"))
        try fm.createDirectory(at: drives[2], withIntermediateDirectories: true)
        try require(model.backupPlan(request) == nil, "an unrelated archive with the same name was used")

        if let home = ProcessInfo.processInfo.environment["DUMPTRUCK_HOME"],
           !home.isEmpty, fm.isExecutableFile(atPath: model.enginePython) {
            try await integration(model: model, root: root, drives: drives)
            try await resumedReview(root: root)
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
