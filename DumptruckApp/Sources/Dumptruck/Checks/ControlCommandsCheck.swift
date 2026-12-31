import Foundation

/// The commands added so `dumptruck-ctl` covers every action in the app:
/// the batch, presets, settings, the queue, history and the roll call here;
/// sign-off, clips and media checks from ShootDayCheck, which has real copies.
@MainActor
enum ControlCommandsCheck {
    private static func require(_ condition: @autoclosure () -> Bool, _ message: String) {
        guard condition() else { fatalError("ControlCommandsCheck: " + message) }
    }

    /// Sends a command that must work.
    @discardableResult
    static func done(_ control: AppControl, _ request: [String: Any]) async -> [String: Any] {
        let reply = await control.perform(request)
        require(reply["ok"] as? Bool == true, "\(request) was refused: \(reply["error"] ?? reply)")
        require(JSONSerialization.isValidJSONObject(reply), "the reply to \(request) is not JSON")
        return reply
    }

    /// Sends a command that must be refused, with these words in the reason.
    @discardableResult
    static func no(_ control: AppControl, _ words: String, _ request: [String: Any]) async -> [String: Any] {
        let reply = await control.perform(request), error = reply["error"] as? String
        require(reply["ok"] as? Bool == false && error != nil && (words.isEmpty || error!.contains(words)),
                "\(request) was not refused with \"\(words)\": \(reply)")
        return reply
    }

    /// Starts a check and polls it to its end, the way `dumptruck-ctl` does.
    static func finish(_ control: AppControl, _ request: [String: Any]) async throws -> [String: Any] {
        var task = await done(control, request)["task"] as? [String: Any] ?? [:]
        let name = task["name"] ?? "", id = task["id"] ?? ""
        require((id as? String)?.isEmpty == false, "a started check has no id: \(task)")
        // A delayed stop for the previous check must leave this one alone.
        await no(control, "result is gone", ["command": "stop-task", "name": name, "id": UUID().uuidString])
        for _ in 0..<600 where task["running"] as? Bool == true {
            try await Task.sleep(nanoseconds: 100_000_000)
            task = await done(control, ["command": "task", "name": name, "id": id])["task"] as? [String: Any] ?? [:]
        }
        require(task["running"] as? Bool == false, "\(request) did not finish: \(task)")
        return task
    }

    /// Runs `body` while the Shoot Day file cannot be replaced.
    private static func locked(_ book: ShootBook, _ body: () async -> Void) async {
        let fm = FileManager.default
        try! fm.setAttributes([.immutable: true], ofItemAtPath: book.url.path)
        await body()
        try! fm.setAttributes([.immutable: false], ofItemAtPath: book.url.path)
        require(book.save { _ in }, "the Shoot Day file did not become writable again")
    }

    static func run() async throws {
        let fm = FileManager.default, defaults = UserDefaults.standard
        let root = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("control-commands-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: root) }
        let keys = Pref.all + [Pref.simpleView, Pref.checkForUpdates]
        let old = keys.map { defaults.object(forKey: $0) }
        defer { for (key, value) in zip(keys, old) { defaults.set(value, forKey: key) } }
        for key in keys { defaults.removeObject(forKey: key) }
        func folder(_ name: String) throws -> String {
            let path = root.appendingPathComponent(name).path
            try fm.createDirectory(atPath: path, withIntermediateDirectories: true)
            return path
        }
        let cards = [try folder("CARD1"), try folder("CARD2")], drive = try folder("DRIVE"), archive = try folder("ARCHIVE")
        let model = AppModel(journal: JobJournal(url: root.appendingPathComponent("home/jobs.json"), historyLimit: 20))
        let checker = ExistingVerificationModel()
        let control = AppControl(model: model, verification: { checker })

        // Recreating the inspector for another row must leave unfinished edits
        // with the right clip or roll. An external save may change either field.
        let library = model.shootBook.library
        var clipDraft = NoteDraft("Original", false)
        clipDraft.notes = "Take two"
        library.drafts["A"] = clipDraft
        require(library.drafts["B"] == nil, "editing one clip changed another")
        clipDraft = library.drafts.removeValue(forKey: "A")!
        clipDraft.update("Original", true)
        require(clipDraft.notes == "Take two" && clipDraft.option && !clipDraft.conflict, "a flag erased a draft")
        clipDraft.update("Another note", true)
        require(clipDraft.notes == "Take two" && clipDraft.conflict, "a competing note went unnoticed")
        clipDraft.notes = "Original"
        require(clipDraft.changed && clipDraft.conflict, "the previous value was mistaken for the latest save")
        clipDraft.update("Original", true)
        require(!clipDraft.changed && !clipDraft.conflict, "a successful save still looks unsaved")
        let draftID = UUID()
        var rollDraft = NoteDraft("Sound", "B")
        rollDraft.option = "A"
        model.shootBook.drafts[draftID] = rollDraft
        rollDraft = model.shootBook.drafts.removeValue(forKey: draftID)!
        rollDraft.update("Sound roll", "C")
        require(rollDraft.notes == "Sound roll" && rollDraft.option == "A" && rollDraft.conflict,
                "changing units erased a roll draft or hid a conflict")

        // The app's own list names every command it answers.
        let unknown = await no(control, "Unknown command", ["command": "explode"])["error"] as? String ?? ""
        require(AppControl.handlers.keys.allSatisfy(unknown.contains) && AppControl.handlers.count
                    == AppControl.setupCommands.count + AppControl.shootDayCommands.count + 20,
                "a command is missing from the list, or two share a name: \(unknown)")

        let caps = await done(control, ["command": "capabilities"])
        require(caps["commands"] as? [String] == AppControl.handlers.keys.sorted(), "capabilities omits a command")
        require(Set(caps["features"] as? [String] ?? []).isSuperset(of: ["clipScope", "stopTaskByID", "pendingApprovals", "backupSource"]),
                "the client cannot tell if the app honors its limits")

        // Settings: read, change, refuse a bad value, and keep the window's rules.
        let all = await done(control, ["command": "settings"])["settings"] as? [[String: Any]] ?? []
        require(all.contains { $0["name"] as? String == "verify" && $0["value"] as? String == "full" }, "settings lost verify")
        func set(_ name: String, _ value: String) -> [String: Any] { ["command": "settings", "name": name, "value": value] }
        await done(control, set("level", "maximum"))
        require(defaults.bool(forKey: Pref.sourceReread) && defaults.bool(forKey: Pref.reverifyExisting)
                    && defaults.string(forKey: Pref.extraHashes) == VerificationLevel.maximumValues.extraHashes,
                "level did not set the Maximum bundle")
        await done(control, set("level", "standard"))
        await no(control, "full or fast", set("verify", "quick"))
        await done(control, set("extra-checksums", "sha256,md5"))
        require(defaults.string(forKey: Pref.extraHashes) == "md5,sha256", "extra checksums were not stored in order")
        await no(control, "extra-checksums is none", set("extra-checksums", "crc"))
        await done(control, set("extra-checksums", "none"))
        await done(control, set("reports", "off"))
        await no(control, "Turn on reports first", set("open-report", "on"))
        await done(control, set("reports", "on"))
        await no(control, "no setting named", set("nonsense", "on"))
        await no(control, "no folder at", set("engine", root.path + "/nope"))
        let template = defaults.string(forKey: Pref.folderTemplate)
        await no(control, "contain . or ..", set("folder-template", "../{Project}"))
        require(defaults.string(forKey: Pref.folderTemplate) == template, "a refused template was saved")
        await done(control, set("project", "Night / shoot"))
        let project = defaults.string(forKey: Pref.projectName) ?? ""
        require(project == CardLabelRules.cleanedProject("Night / shoot")
                    && defaults.string(forKey: Pref.projectRecents)?.hasPrefix(project) == true,
                "the project name was not cleaned and remembered like the field")

        // Webhook URL: the secret stays with the server it was entered for.
        defaults.set("https://one.example/hook", forKey: Pref.webhookURL)
        defaults.set("", forKey: Pref.webhookSecretOrigin)
        SettingActions.setWebhookURL(" https://two.example/hook ", secret: "token")
        require(defaults.string(forKey: Pref.webhookURL) == "https://two.example/hook"
                    && defaults.string(forKey: Pref.webhookSecretOrigin) == WebhookEndpointValidator.origin(of: "https://one.example/hook"),
                "a new webhook URL took over the old server's secret")

        // Project rules: all or nothing.
        await no(control, "is not a date", ["command": "project", "copies": 3, "day": "2026-13-40"])
        require(model.shootBook.settings(project).rules.copies == 2, "a refused change saved part of itself")
        await no(control, "fps is clip", ["command": "project", "fps": "26"])
        await no(control, "archive folder", ["command": "project", "archive": root.path + "/nope"])
        let rules = await done(control, ["command": "project", "copies": 3, "qc": true, "fps": "23.976",
                                         "day": "2026-09-14", "archive": archive])["project"] as? [String: Any]
        let saved = model.shootBook.settings(project)
        require(saved.rules == ClearanceRules(copies: 3, requireQC: true) && saved.expectedFPS == 23.976
                    && saved.secondary?.path == archive && rules?["day"] as? String == "2026-09-14",
                "project rules were not saved: \(String(describing: rules))")
        await done(control, ["command": "project", "archive": "off", "fps": "clip", "day": "today", "copies": 2])
        require(model.shootBook.settings(project) == ProjectSettings(rules: ClearanceRules(copies: 2, requireQC: true)),
                "project rules were not cleared")

        await locked(model.shootBook) {
            await no(control, "could not be saved", ["command": "project", "name": "Other", "copies": 3])
        }
        require(defaults.string(forKey: Pref.projectName) == project, "a project change that was not saved switched projects")
        await no(control, "webhook is off", ["command": "test-webhook"])

        // Roll call, by the same rules as the buttons, logged as the command line.
        let book = model.shootBook
        let added = await done(control, ["command": "expect-rolls", "names": ["A001", "A002", "a001"], "unit": "Camera B"])
        require((added["note"] as? String)?.hasPrefix("1 ") == true && book.data.rolls.map(\.label) == ["A001", "A002"],
                "expected rolls were not added once each: \(added)")
        await no(control, "isn’t already listed", ["command": "expect-rolls", "names": ["A001"]])
        await no(control, "can’t contain /", ["command": "expect-rolls", "names": ["A003/A004"]])
        await no(control, "recipient", ["command": "hand-off", "roll": "A001", "to": " "])
        await no(control, "Only a verified roll", ["command": "hand-off", "roll": "A001", "to": "Editor"])
        await no(control, "not cleared for reuse", ["command": "return-card", "roll": "A001", "to": "Loader"])
        await done(control, ["command": "mark-received", "roll": "a001"])
        let received = book.data.rolls[0]
        require(received.stage == .received && received.log.last?.by == commandLineOperator(),
                "a roll marked from the command line is not logged that way")
        await no(control, "Only an expected roll", ["command": "remove-expected", "roll": "A001"])
        await done(control, ["command": "roll-details", "roll": "A001", "notes": "Lens flare"])
        require(book.data.rolls[0].notes == "Lens flare" && book.data.rolls[0].department == "Camera B",
                "saving notes changed the unit")
        let entries = book.data.rolls[0].log.count
        await no(control, "Nothing changed", ["command": "roll-details", "roll": "A001"])
        await no(control, "Nothing changed", ["command": "roll-details", "roll": "A001", "unit": "Camera B", "notes": "Lens flare"])
        require(book.data.rolls[0].log.count == entries, "an edit that changed nothing was logged")
        await done(control, ["command": "remove-expected", "roll": "A002"])
        var other = DayRoll(project: project, day: "2026-01-02", department: "Sound", label: "S001")
        other.stage = .received
        var twin = other
        twin.id = UUID()
        twin.day = "2026-01-03"
        book.save { $0.rolls += [other, twin] }
        await no(control, "Name one by id", ["command": "roll", "roll": "S001"])
        let byDay = await done(control, ["command": "roll", "roll": "S001", "day": "2026-01-03"])["roll"] as? [String: Any]
        require(byDay?["id"] as? String == twin.id.uuidString, "a roll was not found by its day")
        let shown = await done(control, ["command": "rolls", "day": "all"])["rolls"] as? [[String: Any]]
        require(shown?.count == 3, "rolls --day all missed a day")
        let csv = root.appendingPathComponent("rolls.csv").path
        await done(control, ["command": "rolls", "day": "all", "csv": csv])
        await no(control, "already exists", ["command": "rolls", "day": "all", "csv": csv])
        await done(control, ["command": "rolls", "day": "all", "csv": csv, "overwrite": true])
        require(fm.contents(atPath: csv) == Data(book.csv(book.data.rolls).utf8), "the roll CSV differs from the window's")
        await no(control, "Choose an archive folder", ["command": "add-backup", "roll": "A001"])
        await no(control, "No archive copy to cancel", ["command": "cancel-backup", "backup": "A001", "confirm": true])

        // The batch: staged without destinations, so nothing is read or started.
        await no(control, "There is no folder", ["command": "batch", "action": "add", "paths": [root.path + "/nope"]])
        await done(control, ["command": "batch", "action": "add", "paths": cards])
        require(model.batchStagingModel.candidates.map(\.path) == cards && !model.batchStagingShown,
                "the batch was not filled quietly")
        await no(control, "already in this batch", ["command": "batch", "action": "add", "paths": [cards[0]]])
        let ids = model.batchStagingModel.candidates.map(\.id.uuidString)
        await no(control, "cards in the batch changed", ["command": "start", "expectSession": "", "expectBatch": [ids[0]]])
        await no(control, AppModel.noDestinationReason, ["command": "start", "expectSession": "", "expectBatch": ids])
        await done(control, ["command": "batch", "action": "label", "card": cards[1], "label": "B 002"])
        require(model.batchStagingModel.candidates[1].customLabel == CardLabelRules.cleaned("B 002"),
                "a batch label was not cleaned like the field")
        await done(control, ["command": "batch", "action": "remove", "card": cards[0]])
        let bench = await done(control, ["command": "status"])["state"] as? [String: Any]
        require(((bench?["bench"] as? [String: Any])?["batch"] as? [[String: Any]])?.count == 1, "status lost the batch")
        await no(control, AppModel.noDestinationReason, ["command": "start", "batch": true])
        await no(control, "swapped", ["command": "start", "batch": true, "expectPins": [cards[1]: "another card"]])
        await no(control, AppModel.noDestinationReason, ["command": "batch", "action": "recheck"])
        await no(control, "Pass confirm", ["command": "batch", "action": "clear"])
        require(model.batchStagingModel.candidates.map(\.effectiveLabel) == [CardLabelRules.cleaned("B 002")],
                "an unconfirmed clear changed the batch")
        await done(control, ["command": "batch", "action": "clear", "confirm": true])
        await no(control, "batch is empty", ["command": "batch", "action": "recheck"])
        await no(control, "batch is empty", ["command": "start", "batch": true])

        // Several at once, like a selection on the shelf.
        await no(control, "goes with one card", ["command": "stage-source", "paths": cards, "label": "A"])
        await done(control, ["command": "stage-source", "paths": cards])
        require(model.batchStagingModel.candidates.map(\.path) == cards, "two sources did not become a batch")
        await done(control, ["command": "batch", "action": "clear", "confirm": true])
        await done(control, ["command": "stage-destination", "paths": [drive, archive]])
        require(model.destinationPaths == [drive, archive], "two destinations were not staged")
        // A refusal keeps everything that was staged.
        await done(control, ["command": "stage-source", "path": cards[0]])
        await no(control, "overlaps", ["command": "stage-destination", "paths": [cards[0], root.path + "/nope"]])
        await no(control, "already a destination", ["command": "stage-source", "paths": [cards[1], drive]])
        await no(control, "existing folder", ["command": "stage-source", "paths": [cards[1], root.path + "/nope"]])
        let inside = try folder("DRIVE/Inside"), apart = try folder("APART"), deeper = try folder("APART/Deeper")
        await no(control, "overlaps a destination", ["command": "stage-destination", "paths": [inside, apart]])
        await no(control, "inside another folder", ["command": "stage-destination", "paths": [apart, deeper]])
        require(model.sourcePath == cards[0] && model.destinationPaths == [drive, archive]
                    && model.batchStagingModel.candidates.isEmpty, "a refused command changed the bench")
        // The same on the rail: the staged source is not taken before the refusal.
        await done(control, ["command": "clear-source"])
        await done(control, ["command": "stage-source", "path": apart])
        require(!model.assignDroppedDestinations([apart, deeper]) && model.sourcePath == apart,
                "a refused drop removed the staged source")
        await done(control, ["command": "clear-source"])
        // A folder and a picked file go to the batch together.
        let sound = root.appendingPathComponent("boom.wav").path
        fm.createFile(atPath: sound, contents: Data("boom".utf8))
        await done(control, ["command": "stage-source", "paths": [cards[1], sound]])
        require(model.batchStagingModel.candidates.count == 2, "a folder and a file were not staged together")
        await done(control, ["command": "batch", "action": "clear", "confirm": true])
        await done(control, ["command": "clear-destinations"])
        await done(control, ["command": "stage-source", "path": cards[0]])
        let held = await no(control, "", ["command": "start"])
        require((held["pins"] as? [String: String])?[cards[0]]?.isEmpty == false, "Start does not pin the staged card: \(held)")
        await done(control, ["command": "clear-source"])

        // Extra folders, last destinations and presets.
        let extra = try folder("DRIVE/Proxies")
        await no(control, "drive as a destination first", ["command": "add-extra-folder", "path": extra])
        await done(control, ["command": "stage-destination", "path": drive])
        await done(control, ["command": "add-extra-folder", "path": extra])
        require(model.exactDestinationRoots == [extra], "the extra folder was not staged")
        await done(control, ["command": "save-preset", "preset": "Night"])
        await no(control, "already exists", ["command": "save-preset", "preset": "night"])
        await done(control, ["command": "save-preset", "preset": "Night", "replace": true])
        await done(control, ["command": "clear-destinations"])
        await done(control, ["command": "use-last-destinations"])
        require(model.destinationPaths == [drive], "the last destinations did not come back")
        await done(control, ["command": "clear-destinations"])
        await no(control, "No preset is named", ["command": "apply-preset", "preset": "Day"])
        await done(control, ["command": "apply-preset", "preset": "night"])
        require(model.destinationPaths.contains(drive), "the preset was not applied")
        await no(control, "Pass confirm", ["command": "delete-preset", "preset": "Night"])
        await done(control, ["command": "delete-preset", "preset": "Night", "confirm": true])
        require(!IngestPresetStore.shared.hasPreset(named: "Night"), "the preset was not deleted")
        await no(control, "no earlier folders", ["command": "continue-card"])
        await no(control, "is not a file", ["command": "stage-files", "paths": [drive]])
        let clip = root.appendingPathComponent("C001.mov").path
        fm.createFile(atPath: clip, contents: Data("clip".utf8))
        await done(control, ["command": "stage-files", "paths": [clip], "add": true])
        require(model.sourcePath != nil, "an added file was not staged")
        await done(control, ["command": "clear-source"])

        await no(control, "Job history is fine", ["command": "new-history", "confirm": true])
        await done(control, ["command": "recovery-check"])

        // History and reports.
        let first = Job(label: "A001", sourcePath: cards[0], destinations: [drive])
        let second = Job(label: "A002", sourcePath: cards[1], destinations: [drive])
        for job in [first, second] { job.phase = .failed }
        model.jobs = [first, second]
        let found = await done(control, ["command": "history", "search": "A002", "status": "attention"])["jobs"] as? [[String: Any]]
        require(found?.map { $0["label"] as? String } == ["A002"], "history search missed a job: \(String(describing: found))")
        await no(control, "status is all", ["command": "history", "status": "lost"])
        await no(control, "YYYY-MM-DD", ["command": "history", "from": "yesterday"])
        let past = await done(control, ["command": "history", "to": "2020-01-01"])["jobs"] as? [[String: Any]]
        require(past?.isEmpty == true, "history ignored its last day")
        let list = root.appendingPathComponent("history.csv").path
        await done(control, ["command": "history", "csv": list])
        await no(control, "already exists", ["command": "history", "csv": list])
        await no(control, "existing folder", ["command": "wrap-report", "jobs": ["A001"], "folder": root.path + "/nope"])
        await no(control, "No receipt on record", ["command": "wrap-report", "jobs": ["A001"], "folder": root.path])
        await no(control, "No offloaded card", ["command": "eject-dumped"])

        // Sign-off, checks and updates say why they cannot run.
        await no(control, "qc or editorial", ["command": "approve", "job": "A001", "kind": "all", "reviewer": "Ann"])
        await no(control, "name of the person", ["command": "approve", "job": "A001", "kind": "qc", "reviewer": " "])
        await no(control, "isn’t pending", ["command": "approve", "job": "A001", "kind": "qc", "reviewer": "Ann", "confirm": true])
        await no(control, "Only a fully verified card", ["command": "review", "job": "A001"])
        await no(control, "not in the last drive check", ["command": "repair-roll", "path": drive, "from": archive, "confirm": true])
        await no(control, "no folder at", ["command": "verify-copy", "path": root.path + "/nope"])
        await no(control, "is not running", ["command": "stop-task", "name": "drive"])
        await no(control, "Give the check name", ["command": "task", "id": "stale"])
        await no(control, "result is gone", ["command": "stop-task", "name": "drive", "id": ""])
        let tasks = await done(control, ["command": "task"])["tasks"] as? [[String: Any]]
        require(tasks?.count == AppControl.taskNames.count && tasks?.allSatisfy { $0["running"] as? Bool == false } == true,
                "task did not list every check")
        await no(control, "No newer version", ["command": "update", "action": "download"])
        // A public build takes only a download with a checksum, as in its window.
        model.availableUpdate = AvailableUpdate(version: "99.0", name: "Dumptruck 99.0",
                                                pageURL: URL(fileURLWithPath: "/"), downloadURL: nil)
        await no(control, "Only a private build", ["command": "update", "action": "download", "image": clip])
        await no(control, "with a checksum", ["command": "update", "action": "download"])
        require(model.updatePhase == .idle, "a refused update started")
        model.availableUpdate = nil
        // A job that failed as it started is not reported as started.
        first.error("No drive.")
        let text = root.appendingPathComponent("messages.txt").path
        await done(control, ["command": "export-messages", "job": "A001", "file": text])
        await no(control, "already exists", ["command": "export-messages", "job": "A001", "file": text])
        // Another export can put the file there after the first look.
        let clash = await JobMessage.export([], to: URL(fileURLWithPath: text), overwrite: false)
        require(clash != nil && fm.contents(atPath: text) == Data("[error] No drive.\n".utf8), "the exported messages are wrong")
        await done(control, ["command": "export-messages", "job": "A001", "file": text, "overwrite": true])
        let dead = control.launched(model, [first])
        require(dead["ok"] as? Bool == false && (dead["error"] as? String)?.contains("A001 did not start. No drive.") == true,
                "a failed launch was reported as started: \(dead)")
        await no(control, "Download the update first", ["command": "update", "action": "install", "confirm": true])

        // The queue. These jobs have no launch plan, so this goes last: the
        // journal refuses to save them queued, and the app then holds new work.
        await done(control, ["command": "queue", "action": "hold"])
        require(model.isDispatchPaused, "the queue was not held")
        // Start with a held queue says so. Nothing is copying.
        first.phase = .queued
        let waiting = control.launched(model, [first])
        let queuedJob = (waiting["jobs"] as? [[String: Any]])?.first
        require(queuedJob?["cardFolders"] as? [String] == model.verdictLaneRoots(first),
                "Start did not return the job's actual folders")
        require(waiting["ok"] as? Bool == true && waiting["held"] as? Bool == true
                    && waiting["queued"] as? [String] == [first.id.uuidString]
                    && waiting["message"] as? String
                        == "Queued A001. The queue is on hold; dumptruck-ctl queue release starts it.",
                "a queued card was reported as started: \(waiting)")
        first.phase = .failed
        await done(control, ["command": "queue", "action": "release"])
        require(!model.isDispatchPaused, "the queue was not released")
        first.phase = .copying
        second.phase = .queued
        let mixed = control.launched(model, [first, second], into: " into its earlier folders")
        require(mixed["message"] as? String == "Started A001 into its earlier folders. "
                    + "Queued A002 into its earlier folders. It starts when the running transfer finishes.",
                "a started and a queued card were not told apart: \(mixed)")
        for job in [first, second] { job.phase = .queued }
        await no(control, "already first", ["command": "queue", "action": "earlier", "job": "A001"])
        await no(control, "was not saved", ["command": "queue", "action": "later", "job": "A001"])
        require(model.queuedJobs.map(\.label) == ["A002", "A001"], "the queue order did not change")
        await no(control, "was not saved", ["command": "queue", "action": "remove", "job": "A002"])
        require(model.queuedJobs.map(\.label) == ["A001"] && !model.jobs.contains { $0 === second },
                "Remove filed a record for a transfer that never started")
        for job in [first, second] { job.phase = .failed }
        await no(control, "No transfer can be paused", ["command": "pause", "all": true])
        await no(control, "No transfer is paused", ["command": "resume", "all": true])
        await no(control, "is not waiting", ["command": "queue", "action": "later", "job": "A001"])
    }

    // MARK: - From ShootDayCheck, with real copies

    /// A sign-off made from the command line is confirmed, named and logged,
    /// and goes through the same last check as the button.
    static func signOff(_ model: AppModel, _ job: Job) async {
        let control = AppControl(model: model)
        var request: [String: Any] = ["command": "approve", "job": job.id.uuidString, "kind": "editorial", "reviewer": "Editor"]
        await no(control, "needs no check", ["command": "review", "job": job.id.uuidString])
        // The newest offload of a roll is the only one that can be signed off.
        let roll = model.shootBook.data.rolls.first { $0.runID == job.runID }
        func awaitingSignOff() async -> Bool {
            let rows = await done(control, ["command": "rolls", "project": roll!.project, "day": roll!.day,
                                            "pendingApprovals": true])["rolls"] as? [[String: Any]]
            return rows?.contains { $0["id"] as? String == roll!.id.uuidString &&
                $0["pendingApprovals"] as? [String] == ["editorial"] } == true
        }
        let pending = await awaitingSignOff()
        require(pending && !roll!.needsAttention, "a verified roll waiting for sign-off was hidden or marked damaged")
        model.shootBook.editRoll(roll!.id) { $0.runID = UUID() }
        await no(control, "offloaded again", request.merging(["confirm": true]) { $1 })
        require(job.approvals.count == 1 && !job.safeToWipe, "a replaced offload was signed off")
        model.shootBook.editRoll(roll!.id) { $0.runID = job.runID }
        let asked = await no(control, "Editor approved this card", request)
        require(asked["needs"] as? String == "confirm" && job.approvals.count == 1 && !job.safeToWipe,
                "an unconfirmed sign-off was recorded")
        request["confirm"] = true
        // A withdrawn release is gone from the roll even when it cannot be saved.
        var released = roll!
        released.releaseRecorded = true
        model.shootBook.editRoll(roll!.id) { $0 = released }
        await locked(model.shootBook) {
            model.shootBook.withdraw(to: roll!)
            require(model.shootBook.data.rolls.first { $0.id == roll!.id } == roll, "a withdrawn release stayed on the roll")
        }
        // Without a saved record the card is not released.
        await locked(model.shootBook) {
            await no(control, "could not be saved", request)
        }
        require(job.approvals.count == 1 && !job.safeToWipe && job.pendingApprovals == [.editorial],
                "a sign-off that was not recorded released the card")
        let reply = await done(control, request)["job"] as? [String: Any]
        let stillPending = await awaitingSignOff()
        require(!stillPending, "the approval list still shows a signed-off roll")
        let entry = model.shootBook.data.rolls.first { $0.runID == job.runID }?.log.last
        require(reply?["safeToClear"] as? Bool == true && job.approvals.last?.reviewer == "Editor"
                    && job.approvals.last?.recordedBy == commandLineOperator() && entry?.by == commandLineOperator(),
                "the sign-off is not logged as made from the command line: \(String(describing: entry))")
    }

    /// Clips, the drive check and a repair, on a roll whose first copy is damaged.
    static func media(_ model: AppModel, damaged drive: URL, archive: URL) async throws {
        let checker = ExistingVerificationModel()
        let control = AppControl(model: model, verification: { checker })
        let library = model.shootBook.library
        func settle() async throws {
            repeat { try await Task.sleep(nanoseconds: 50_000_000) }
            while library.searchTask.running || library.detailsTask.running
        }
        let clips = await done(control, ["command": "clips", "query": "boom"])["clips"] as? [String: Any]
        require(clips?["total"] as? Int ?? 0 >= 1, "clips found nothing: \(String(describing: clips))")
        let named: [String: Any] = ["clip": "Boom.wav", "roll": "S001"]
        let row = (clips?["rows"] as? [[String: Any]])?.first {
            $0["label"] as? String == "S001" && $0["secondary"] as? Bool == false
        }
        guard let id = row?["id"] as? String, let project = row?["project"] as? String, let day = row?["day"] as? String,
              let receipt = model.shootBook.data.rolls.first(where: { $0.runID?.uuidString.lowercased() == (row?["run"] as? String) })
        else { fatalError("ControlCommandsCheck: no S001 receipt") }
        let other = "Another production"
        let hidden = await done(control, ["command": "clips", "project": other])["clips"] as? [String: Any]
        require(hidden?["total"] as? Int == 0, "clips ignored the project")
        let shown = await done(control, ["command": "clips", "project": project, "day": day, "query": "boom"])["clips"] as? [String: Any]
        require((shown?["rows"] as? [[String: Any]])?.contains { $0["id"] as? String == id } == true,
                "the right project and day hid the clip")
        await no(control, "YYYY-MM-DD", ["command": "clips", "day": "tomorrow"])
        await no(control, "requested", ["command": "roll-details", "roll": receipt.id.uuidString, "project": other, "notes": "Wrong roll"])
        await no(control, "requested", ["command": "clip", "clip": id, "day": "1900-01-01"])
        await no(control, "requested", ["command": "clip-note", "project": other, "clip": id, "notes": "Wrong clip"])
        await no(control, "No clip is named", ["command": "clip-note", "clip": "Boom.wav", "day": "1900-01-01", "flag": false])
        await no(control, "No clip is named", ["command": "check-clips", "clip": "Boom.wav", "project": other])
        await no(control, "requested", ["command": "check-clips", "clip": id, "project": other, "card": true])
        let intact = await done(control, ["command": "clip", "clip": id, "day": day, "project": project])["clip"] as? [String: Any]
        require(intact?["notes"] as? String == "Boom track" && (intact?["clip"] as? [String: Any])?["flagged"] as? Bool == true,
                "an out-of-scope command changed the notes or flag")
        // The clip on screen stays there when a command takes it off the list.
        await done(control, named.merging(["command": "clip-note", "flag": true]) { $1 })
        try await settle()
        library.filter = .flagged
        library.search(model, run: nil)
        try await settle()
        let selected = library.selected
        require(selected != nil && library.detail?.clip.id == selected, "the flagged clip is not on screen")
        let noted = await done(control, named.merging(["command": "clip-note", "flag": false]) { $1 })["clip"] as? [String: Any]
        require(noted?["notes"] as? String == "Boom track" && (noted?["clip"] as? [String: Any])?["flagged"] as? Bool == false,
                "changing the flag lost the notes: \(String(describing: noted))")
        try await settle()
        require(library.page?.rows.contains { $0.id == selected } == false && library.selected == selected
                    && library.detail?.clip.id == selected, "a command moved the window's clip list")
        library.filter = .all
        library.search(model, run: nil)
        try await settle()
        await no(control, "Give notes", named.merging(["command": "clip-note"]) { $1 })
        // A roll with no clips yet never falls back to another roll's clip.
        await done(control, ["command": "expect-rolls", "names": ["X009"]])
        await no(control, "has not been offloaded", ["command": "clip-note", "clip": "Boom.wav", "roll": "X009", "flag": true])
        await no(control, "has not been offloaded", ["command": "clip-note", "clip": selected ?? "", "roll": "X009", "flag": true])
        await done(control, ["command": "remove-expected", "roll": "X009"])
        await no(control, "No clip is named", ["command": "clip", "clip": "Bang.wav"])
        await no(control, "no damaged frames", named.merging(["command": "check-clips", "card": true]) { $1 })
        await no(control, "not mounted", named.merging(["command": "check-clips", "copy": "/nope"]) { $1 })
        let roll = try await finish(control, ["command": "check-clips", "roll": "S001"])
        require(roll["clean"] as? Bool == false && (roll["result"] as? String)?.isEmpty == false,
                "a damaged roll passed its check: \(roll)")

        await no(control, "not mounted", ["command": "check-clips", "roll": "S001", "copy": "/nope"])
        let folder = drive.appendingPathComponent("S001").path
        _ = try await finish(control, ["command": "check-clips", "roll": "S001", "quick": true, "copy": folder])
        // A roll is checked by its folder, also when one of its clips is gone.
        let first = URL(fileURLWithPath: folder + "/Boom.wav"), aside = drive.appendingPathComponent("aside")
        let holds = try FileManager.default.subpathsOfDirectory(atPath: folder).filter { !$0.hasPrefix(".") && $0.hasSuffix(".wav") }
        try FileManager.default.moveItem(at: first, to: aside)
        let short = try await finish(control, ["command": "check-clips", "roll": "S001", "copy": folder])
        require(short["clean"] as? Bool != true, "a roll with a missing clip passed (\(holds)): \(short)")
        try FileManager.default.moveItem(at: aside, to: first)
        let good = archive.appendingPathComponent("Boom.wav")
        var check = try await finish(control, ["command": "check-drive", "path": folder])
        require(check["clean"] as? Bool == false && ((check["rolls"] as? [[String: Any]])?.first)?["canRepair"] as? Bool == true,
                "a damaged roll was not offered for repair: \(check)")
        let rowCheck = (check["rolls"] as? [[String: Any]])?.first
        require(rowCheck?["issueCount"] as? Int == 1 && rowCheck?["issuesTruncated"] as? Bool == false,
                "the issue count was missing or wrong")
        await no(control, "result is gone", ["command": "task", "name": "drive", "id": UUID().uuidString])
        let repair: [String: Any] = ["command": "repair-roll", "path": "S001", "from": archive.path]
        await no(control, "Restore 1 file", repair)
        await no(control, "Restore 1 file", repair.merging(["path": folder + "/"]) { $1 })
        check = try await finish(control, repair.merging(["confirm": true]) { $1 })
        require(check["clean"] as? Bool == true
                    && FileManager.default.contentsEqual(atPath: folder + "/Boom.wav", andPath: good.path),
                "the roll was not repaired: \(check)")
        model.shootBook.audit.select(archive.path)
        await no(control, "result is gone", ["command": "task", "name": "drive", "id": check["id"] ?? ""])
        let drives = await done(control, ["command": "task", "name": "drive"])["task"] as? [String: Any]
        require(drives?["clean"] as? Bool != true, "a folder not checked yet has the last folder's result")
        let verified = try await finish(control, ["command": "verify-copy", "path": folder])
        require(verified["clean"] as? Bool == true, "a repaired copy failed verification: \(verified)")
        await no(control, "already listed", ["command": "add-backup", "roll": "S001"])
    }
}
