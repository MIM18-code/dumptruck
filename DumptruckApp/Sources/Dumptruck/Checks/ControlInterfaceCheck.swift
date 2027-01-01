import Foundation

/// The agent control interface: every command reaches the AppModel method a
/// button calls, refusals come back as text, destructive commands need their
/// flag, and the socket plus `dumptruck/ctl.py` carry it end to end.
enum ControlInterfaceCheck {

    @inline(__always)
    static func require(_ condition: @autoclosure () -> Bool, _ message: String) {
        guard condition() else { fatalError("ControlInterfaceCheck: " + message) }
    }

    @MainActor
    private static func checkJobEvents(_ control: AppControl, _ model: AppModel, _ job: Job) async throws {
        func read(_ token: String? = nil) async throws -> [[String: Any]] {
            var request = ["command": "events"]
            request["after"] = token
            let reply = await control.handle(try JSONSerialization.data(withJSONObject: request))
            let object = try JSONSerialization.jsonObject(with: reply) as? [String: Any]
            require(object?["ok"] as? Bool == true, "event request failed")
            return object?["events"] as? [[String: Any]] ?? []
        }
        let start = try await read()
        let jobs = start.first?["jobs"] as? [[String: Any]]
        require(start.count == 1 && start.first?["type"] as? String == "snapshot"
                && jobs?.count == model.jobs.count && jobs?.first?["id"] as? String == job.id.uuidString,
                "snapshot dropped jobs or matched them by label")
        let cursor = start.first?["cursor"] as? String
        require(jobs?.first?["queuePosition"] as? Int == 1 && jobs?.last?["queuePosition"] == nil,
                "queue position missing or assigned to a finished job")
        let idle = try await read(cursor)
        require(idle.isEmpty, "an idle poll repeated the snapshot")
        let tiny = JobEvents(capacity: 2)
        let oldest = (tiny.read(model, after: nil)["events"] as? [[String: Any]])?.first?["cursor"]
        job.phase = .copying
        model.pauseDispatch()
        tiny.sample(model)
        job.phase = .queued
        model.isDispatchPaused = false
        let changes = try await read(cursor)
        require(changes.compactMap { $0["type"] as? String } == ["queue", "job", "queue", "job"],
                "disconnected reader missed a hold or a job change")
        let again = try await read(changes[1]["cursor"] as? String)
        require(again.count == 2 && again.last?["cursor"] as? String == changes.last?["cursor"] as? String,
                "resuming partway through a page replayed a line")
        for state in changes.compactMap({ $0["job"] as? [String: Any] }) {
            require(state["safeToWipe"] == nil && state["verdict"] == nil && state["source"] == nil,
                    "progress feed included a clearance or a source path")
        }
        let expired = tiny.read(model, after: oldest)["events"] as? [[String: Any]]
        require(expired?.first?["reason"] as? String == "expired", "missed an overflow")
        let restart = try await read("\(UUID().uuidString):0")
        require(restart.first?["type"] as? String == "reset"
                && restart.first?["reason"] as? String == "restarted"
                && (restart.first?["jobs"] as? [Any])?.count == model.jobs.count, "restart hid a gap")
        for bad in ["", "bad", "\(UUID().uuidString):-1", "\(UUID().uuidString):1:1"] {
            let failure = await control.perform(["command": "events", "after": bad])
            require(failure["ok"] as? Bool == false, "accepted a malformed cursor")
        }
        let ahead = try await read(String(cursor!.prefix(36)) + ":999999")
        require(ahead.first?["type"] as? String == "reset" && ahead.first?["reason"] as? String == "ahead",
                "a cursor ahead of the app hid jobs")
        let previous = model.jobs.removeLast()
        let removed = try await read(changes.last?["cursor"] as? String)
        require(removed.first?["type"] as? String == "removed"
                && removed.first?["id"] as? String == previous.id.uuidString, "missing history removal")
        model.jobs.append(previous)
        let second = Job(label: job.label, sourcePath: job.sourcePath, destinations: job.destinations)
        second.phase = .queued
        model.jobs.append(second)
        let before = try await read()
        model.jobs.swapAt(0, model.jobs.count - 1)
        let swapped = try await read(before.first?["cursor"] as? String)
        let order = swapped.compactMap { $0["job"] as? [String: Any] }
        require(order.compactMap { $0["id"] as? String } == [second.id.uuidString, job.id.uuidString]
                && order.compactMap { $0["queuePosition"] as? Int } == [1, 2], "queue reorder was silent")
        model.jobs.swapAt(0, model.jobs.count - 1)
        model.jobs.removeLast()
    }

    @MainActor
    static func run() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("dumptruck-control-check-\(UUID().uuidString)")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let card = root.appendingPathComponent("CARD").path
        let dest = root.appendingPathComponent("DEST").path
        let destInner = dest + "/inner"
        try fm.createDirectory(atPath: card + "/DCIM", withIntermediateDirectories: true)
        try fm.createDirectory(atPath: destInner, withIntermediateDirectories: true)
        let cardStd = URL(fileURLWithPath: card).standardizedFileURL.path
        let destStd = URL(fileURLWithPath: dest).standardizedFileURL.path

        let resources = root.appendingPathComponent("My App.app/Contents/Resources")
        let launcher = resources.appendingPathComponent("bin/dumptruck-ctl")
        try fm.createDirectory(at: launcher.deletingLastPathComponent(), withIntermediateDirectories: true)
        require(AppControl.bundledCommand(in: resources) == nil, "advertised a missing control command")
        try Data("#!/bin/sh\n".utf8).write(to: launcher)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: launcher.path)
        require(AppControl.bundledCommand(in: resources) == launcher, "could not find a moved app’s control command")

        let blocked = root.appendingPathComponent("failure.json")
        let failedModel = AppModel(journal: JobJournal(url: blocked, historyLimit: 10))
        let terminal = Job(label: "TERMINAL", sourcePath: card, destinations: [dest])
        terminal.phase = .reports
        failedModel.jobs = [terminal]
        let initial = failedModel.jobEvents.read(failedModel, after: nil)["events"] as? [[String: Any]]
        terminal.phase = .done
        terminal.fullyVerified = true
        // Force the journal's atomic rename to fail only when publishing the terminal state.
        if fm.fileExists(atPath: blocked.path) { try fm.removeItem(at: blocked) }
        try fm.createDirectory(at: blocked, withIntermediateDirectories: false)
        failedModel.commitTerminalRecord(terminal)
        let replay = failedModel.jobEvents.read(failedModel, after: initial?.first?["cursor"] as? String)
        let states = (replay["events"] as? [[String: Any]])?.compactMap { ($0["job"] as? [String: Any])?["phase"] as? String }
        require(failedModel.journalError != nil && states == ["failed"],
                "replayed a success before a failed history write: \(states ?? [])")

        let journal = JobJournal(url: root.appendingPathComponent("jobs.json"), historyLimit: 20)
        let model = AppModel(journal: journal)
        let control = AppControl(model: model)
        func send(_ request: [String: Any]) async -> [String: Any] { await control.perform(request) }

        // Unknown and malformed requests are refused in words.
        var reply = await send(["command": "explode"])
        require(reply["ok"] as? Bool == false, "unknown command was accepted")
        require((reply["error"] as? String)?.contains("Unknown command") == true, "unknown command had no reason")
        let garbage = await control.handle(Data("not json".utf8))
        require(String(decoding: garbage, as: UTF8.self).contains("not a JSON object"),
                "a non-JSON request was not refused in words")

        // Start with nothing staged: the window's own reason, not retryable.
        reply = await send(["command": "start"])
        require(reply["ok"] as? Bool == false, "start with an empty bench was accepted")
        require(reply["error"] as? String == model.startBlockedReason,
                "start refusal was not the bench reason: \(reply)")
        require(reply["retryable"] as? Bool == false, "an empty bench was marked retryable")
        require(model.jobs.isEmpty, "a refused start made a job")

        // Staging goes through assign(_:as:) and its gates.
        reply = await send(["command": "stage-source", "path": root.appendingPathComponent("NOPE").path])
        require(reply["ok"] as? Bool == false, "a missing source was staged")
        require(reply["error"] as? String == "Only an existing folder or mounted volume can be assigned.",
                "missing source refusal was not assignmentBlockedReason: \(reply)")
        reply = await send(["command": "stage-source", "path": "NoSuchVolumeName"])
        require((reply["error"] as? String)?.contains("No mounted volume is named") == true,
                "an unknown volume name was not refused by name")
        reply = await send(["command": "set-label", "label": "A001"])
        require(reply["ok"] as? Bool == false, "set-label with no card staged was accepted")

        reply = await send(["command": "stage-source", "path": card, "label": "A001"])
        require(reply["ok"] as? Bool == true, "stage-source failed: \(reply)")
        require(model.sourcePath == cardStd, "stage-source did not set the staged source")
        require(model.label == "A001" && model.labelEditedByUser,
                "the card name did not go through operatorEditedLabel")
        reply = await send(["command": "start", "expectSession": UUID().uuidString])
        require((reply["error"] as? String)?.contains("staged card changed") == true && model.jobs.isEmpty,
                "a start for another staged card was not refused: \(reply)")
        reply = await send(["command": "set-label", "label": "A 002"])
        require(model.label == CardLabelRules.cleaned("A 002"), "set-label did not clean like the field")

        // Destinations: the source-overlap gate, a silent overlap made loud.
        reply = await send(["command": "stage-destination", "path": card + "/DCIM"])
        require(reply["ok"] as? Bool == false, "a destination inside the source was accepted")
        require(reply["error"] as? String == AppModel.sourceOverlapReason, "overlap refusal changed: \(reply)")
        reply = await send(["command": "stage-destination", "path": dest])
        require(reply["ok"] as? Bool == true, "stage-destination failed: \(reply)")
        require(model.destinationPaths == [destStd], "destination did not land")
        reply = await send(["command": "stage-destination", "path": destInner])
        require(reply["ok"] as? Bool == false, "an overlapping destination reported success")
        require((reply["error"] as? String)?.contains("overlaps a destination") == true,
                "overlapping destination had no reason: \(reply)")
        require(model.destinationPaths == [destStd], "an overlapping destination changed the list")
        reply = await send(["command": "remove-destination", "path": destInner])
        require(reply["ok"] as? Bool == false, "removing a destination that is not staged succeeded")
        reply = await send(["command": "status"])
        let bench = (reply["state"] as? [String: Any])?["bench"] as? [String: Any]
        require(bench?["source"] as? String == cardStd, "status bench lost the source")
        require(bench?["destinations"] as? [String] == [destStd], "status bench lost the destination")
        // Where the card lands: the plan Start would build, card folder last.
        let folders = bench?["cardFolders"] as? [String]
        // Resolved only once the card read settles; a preview says so.
        require(bench?["cardFoldersResolved"] as? Bool == !(bench?["inspecting"] as? Bool ?? true)
                    && (bench?["inspecting"] as? Bool != true
                        || (bench?["cardFoldersNote"] as? String)?.contains("Preview") == true),
                "the landing path did not say whether it is resolved: \(String(describing: bench))")
        require(folders?.count == 1 && folders?[0].hasPrefix(destStd + "/") == true
                    && folders?[0].hasSuffix("/" + model.label) == true,
                "status did not show where the card lands: \(String(describing: bench))")
        require(AppControl.repeatedFolder("/Volumes/X9/Raws/11232026/Raws/Raws/MixPre") == "Raws"
                    && AppControl.repeatedFolder("/Volumes/X9/Raws/11232026/Raws/MixPre") == nil,
                "a doubled folder was not found, or a single one was")

        let template = UserDefaults.standard.string(forKey: Pref.folderTemplate)
        UserDefaults.standard.set("Raws/{JobID}", forKey: Pref.folderTemplate)
        let preview = control.cardFolders(model)
        UserDefaults.standard.set(template, forKey: Pref.folderTemplate)
        require(preview["cardFoldersResolved"] as? Bool == false &&
                (preview["cardFolders"] as? [String])?.first?.contains("/Raws/PREVIEW/") == true &&
                (preview["cardFoldersNote"] as? String)?.contains("job ID") == true,
                "the preview promised a disposable job ID: \(preview)")

        // `start --wait` pins the destinations it first saw, not the label.
        // A bad verify value shows a press got past the pins without starting.
        let session = bench?["session"] as? String ?? ""
        reply = await send(["command": "start", "expectSession": session, "expectDestinations": ["/elsewhere"],
                            "expectMirrorFolder": model.destinationFolderRelativePath])
        require((reply["error"] as? String)?.contains("destinations changed") == true
                    && reply["retryable"] == nil && model.jobs.isEmpty,
                "a start for other destinations was not refused: \(reply)")
        reply = await send(["command": "start", "expectSession": session, "expectDestinations": [destStd],
                            "expectMirrorFolder": model.destinationFolderRelativePath + "/other"])
        require((reply["error"] as? String)?.contains("destinations changed") == true && model.jobs.isEmpty,
                "a start for another mirrored folder was not refused: \(reply)")
        let pinnedLabel = model.label
        model.label = pinnedLabel + "X"
        reply = await send(["command": "start", "expectSession": session, "expectDestinations": [destStd],
                            "expectMirrorFolder": model.destinationFolderRelativePath, "verify": "quick"])
        model.label = pinnedLabel
        require((reply["error"] as? String)?.contains("\"fast\" or \"full\"") == true && model.jobs.isEmpty,
                "a start with the same destinations and a new label was refused: \(reply)")

        // `start --verify` reaches the plan for that press only.
        let savedVerify = UserDefaults.standard.string(forKey: Pref.verifyMode)
        UserDefaults.standard.set("fast", forKey: Pref.verifyMode)
        func planArgs() -> [String] {
            guard case .success(let plan) = model.buildPlan(
                src: cardStd, rawRoots: model.destinationPaths, cardLabel: model.label) else { return [] }
            return plan.args
        }
        let fullArgs = model.withVerifyOverride("full", planArgs)
        require(fullArgs.contains("--json") && !fullArgs.contains("--fast"),
                "a full override still planned a size-only copy")
        UserDefaults.standard.set("full", forKey: Pref.verifyMode)
        require(model.withVerifyOverride("fast", planArgs).contains("--fast"),
                "a fast override did not plan a size-only copy")
        require(!planArgs().contains("--fast") && model.startVerifyOverride == nil,
                "the override outlived its press")
        require(UserDefaults.standard.string(forKey: Pref.verifyMode) == "full",
                "the override changed the saved Verification setting")
        if let savedVerify { UserDefaults.standard.set(savedVerify, forKey: Pref.verifyMode) }
        else { UserDefaults.standard.removeObject(forKey: Pref.verifyMode) }
        reply = await send(["command": "start", "verify": "quick"])
        require((reply["error"] as? String)?.contains("\"fast\" or \"full\"") == true && model.jobs.isEmpty,
                "an unknown verify mode was not refused: \(reply)")

        // A read-only destination is a warning on the bench, as in the rail.
        require(control.bench(model)["warnings"] == nil, "a writable destination raised a warning")
        let writable = model.volumes
        model.volumes = [Volume(path: destStd, name: "LOCKED", isEjectable: true, isExternal: true, isLocal: true,
                                isReadOnly: true, totalBytes: nil, freeBytes: nil)]
        let warned = control.state(model)
        require((warned["bench"] as? [String: Any])?["warnings"] as? [String] == model.destinationWarnings
                    && model.destinationWarnings.first?.contains("is read-only, so the copy will fail there.") == true
                    && (warned["volumes"] as? [[String: Any]])?.first?["readOnly"] as? Bool == true,
                "a read-only destination was not reported: \(warned)")
        model.volumes = [Volume(path: destStd, name: "SMALL", isEjectable: true, isExternal: true, isLocal: true,
                                isReadOnly: false, totalBytes: 10, freeBytes: 1)]
        require((control.bench(model)["warnings"] as? [String] ?? []) == [model.stagedSpaceWarning].compactMap { $0 },
                "the control bench and the window disagree about free space")
        // Quiet once this card is on the drive. Loud again for a failed copy
        // or a small drive that no job covers.
        let read = model.inspection
        var bulky = CardInspection()
        bulky.bytes = 10
        model.inspection = bulky
        require(model.stagedSpaceWarning != nil, "a small drive raised no warning")
        let onDrive = Job(label: model.label, sourcePath: model.sourcePath ?? "",
                          destinations: model.effectiveDestinations([destStd], forSource: model.sourcePath),
                          sourceAssignmentID: model.sourceAssignmentID)
        model.jobs = [onDrive]
        onDrive.phase = .copying
        require(model.stagedSpaceWarning == nil, "a card that is copying was told it may not fit")
        let name = model.label
        model.label = name + "B"
        require(model.stagedSpaceWarning != nil, "a new card name was covered by a copy in the old folder")
        model.label = name
        let layout = UserDefaults.standard.object(forKey: Pref.folderTemplate)
        UserDefaults.standard.set("{JobID}", forKey: Pref.folderTemplate)
        require(model.stagedSpaceWarning != nil, "a new folder layout was covered by a copy in the old one")
        let inFolder = Job(label: model.label, sourcePath: model.sourcePath ?? "",
                           destinations: model.effectiveDestinations([destStd], forSource: model.sourcePath)
                               .map { $0.replacingOccurrences(of: "PREVIEW", with: "1A2B3C4D") },
                           sourceAssignmentID: model.sourceAssignmentID)
        inFolder.phase = .copying
        model.jobs = [inFolder]
        require(inFolder.destinations[0].hasSuffix("1A2B3C4D") && model.stagedSpaceWarning == nil,
                "a job ID in the folder name brought the warning back")
        model.jobs = [onDrive]
        UserDefaults.standard.set(layout, forKey: Pref.folderTemplate)
        onDrive.phase = .done
        onDrive.fullyVerified = true
        require(model.stagedSpaceWarning == nil, "a verified card was told it may not fit")
        onDrive.phase = .failed
        require(model.stagedSpaceWarning != nil, "a failed copy silenced the space warning")
        onDrive.phase = .copying
        let elsewhere = Job(label: model.label, sourcePath: model.sourcePath ?? "", destinations: ["/Volumes/OTHER"],
                            sourceAssignmentID: model.sourceAssignmentID)
        elsewhere.phase = .copying
        model.jobs = [elsewhere]
        require(model.stagedSpaceWarning != nil, "a copy to another drive silenced the warning")
        require((control.launched(model, [onDrive], warning: "It may not fit.")["note"] as? String)?.contains("It may not fit.") == true,
                "Start dropped the space warning")
        model.jobs = []
        model.inspection = read
        model.volumes = writable

        // A mirrored folder typed relative to a drive: by the drive's name,
        // or inside the one staged drive. The shell's directory plays no part.
        let savedVolumes = model.volumes
        model.volumes = savedVolumes + [Volume(path: destStd, name: "DESTDRIVE", isEjectable: true,
                                               isExternal: true, isLocal: true,
                                               totalBytes: nil, freeBytes: nil)]
        reply = await send(["command": "set-mirror-folder", "path": "DESTDRIVE/inner"])
        require(reply["ok"] as? Bool == true && model.destinationFolderRelativePath == "inner",
                "a drive-name mirror path failed: \(reply)")
        require((reply["message"] as? String)?.contains("land in \(destStd)/inner/") == true
                    && ((reply["message"] as? String)?.contains("Preview") == true)
                        == ((reply["bench"] as? [String: Any])?["cardFoldersResolved"] as? Bool != true),
                "the mirror reply did not say where cards land: \(reply)")
        model.clearMirroredDestinationFolder()
        reply = await send(["command": "set-mirror-folder", "path": "inner"])
        require(reply["ok"] as? Bool == true && model.destinationFolderRelativePath == "inner",
                "a mirror path inside the staged drive failed: \(reply)")
        model.clearMirroredDestinationFolder()
        reply = await send(["command": "set-mirror-folder", "path": "NoSuchDrive/Raws"])
        require((reply["error"] as? String)?.contains("is not a full path") == true,
                "an unresolvable relative mirror path was not explained: \(reply)")
        model.volumes = savedVolumes

        reply = await send(["command": "remove-destination", "path": dest])
        require(reply["ok"] as? Bool == true && model.destinationPaths.isEmpty, "remove-destination failed")
        reply = await send(["command": "clear-source"])
        require(reply["ok"] as? Bool == true && model.sourcePath == nil, "clear-source failed")

        // Two mounts with one name: refuse and list both, never pick one.
        let saved = model.volumes
        model.volumes = [
            Volume(path: card, name: "DUP", isEjectable: true, isExternal: true, isLocal: true,
                   totalBytes: nil, freeBytes: nil),
            Volume(path: dest, name: "DUP", isEjectable: true, isExternal: true, isLocal: true,
                   totalBytes: nil, freeBytes: nil),
        ]
        reply = await send(["command": "stage-source", "path": "DUP"])
        require((reply["error"] as? String)?.contains("2 mounted volumes are named") == true
                && model.sourcePath == nil, "a shared volume name was not refused: \(reply)")
        reply = await send(["command": "eject", "volume": "DUP", "force": true])
        require((reply["error"] as? String)?.contains("2 mounted volumes are named") == true,
                "eject by a shared volume name was not refused: \(reply)")
        model.volumes = saved

        // Jobs: stop needs confirm, pause explains, labels never guess.
        func makeJob(_ label: String, _ phase: JobPhase) -> Job {
            let job = Job(label: label, sourcePath: card, destinations: [dest + "/\(label)"])
            job.phase = phase
            return job
        }
        let queued = makeJob("B001", .queued)
        let twinA = makeJob("TWIN", .done)
        let twinB = makeJob("TWIN", .failed)
        model.jobs = [queued, twinA, twinB]
        try await checkJobEvents(control, model, queued)

        reply = await send(["command": "stop", "job": "B001"])
        require(reply["ok"] as? Bool == false && reply["needs"] as? String == "confirm",
                "stop without confirm was not refused: \(reply)")
        require(queued.isRunning, "an unconfirmed stop stopped the job")
        reply = await send(["command": "pause", "job": queued.id.uuidString])
        require((reply["error"] as? String)?.contains("only while bytes are moving") == true,
                "pausing a queued job did not say why: \(reply)")
        reply = await send(["command": "resume", "job": "B001"])
        require(reply["error"] as? String == "B001 is not paused.", "resume of an unpaused job: \(reply)")
        reply = await send(["command": "stage-retry", "job": "TWIN"])
        require((reply["error"] as? String)?.contains("2 jobs are labeled") == true,
                "an ambiguous label was not refused: \(reply)")
        reply = await send(["command": "job", "job": "TWIN"])
        require((reply["job"] as? [String: Any])?["id"] as? String
                    == model.runsNewestFirst({ $0.label == "TWIN" }).first?.id.uuidString,
                "reading an ambiguous label did not return the newest run: \(reply)")
        reply = await send(["command": "job", "job": String(twinB.id.uuidString.prefix(8))])
        require((reply["job"] as? [String: Any])?["id"] as? String == twinB.id.uuidString,
                "an id prefix did not find its job")
        reply = await send(["command": "stop", "job": "B001", "confirm": true])
        require(reply["ok"] as? Bool == true && queued.phase == .failed, "confirmed stop failed: \(reply)")
        let stopped = reply["job"] as? [String: Any]
        require(stopped?["verdictLine"] as? String == VerdictBadge.stoppedLine && stopped?["stopped"] as? Bool == true,
                "a stopped job did not read as its badge: \(String(describing: stopped))")
        reply = await send(["command": "stop", "job": "B001", "confirm": true])
        require((reply["error"] as? String)?.contains("is not running") == true,
                "stopping a stopped job did not say so: \(reply)")
        // A SAFE result no live session vouches for is history, not leave
        // to clear the card.
        twinA.fullyVerified = true
        twinA.safeToWipe = true
        let historical = control.job(model, twinA)
        require(historical["verdict"] as? String == "safe_to_clear" && historical["safeToClear"] as? Bool == false,
                "a SAFE verdict without a current session read as safe to clear: \(historical)")
        require((historical["liveClearanceNote"] as? String)?.contains("Keep the card") == true,
                "a stale result lost the guidance to keep the card")
        twinA.destinationCheckPending = true
        require(control.job(model, twinA)["liveClearanceNote"] as? String == VerdictBadge.checkingLine,
                "a pending result did not tell the operator to wait")
        require(control.job(model, twinA)["clearanceChecking"] as? Bool == true, "wait could not see the copy check")
        twinA.destinationCheckPending = false
        require(control.job(model, twinA)["clearanceChecking"] as? Bool == false, "a finished copy check still held wait")
        require(control.job(model, twinA)["clearanceCheckAbandoned"] as? Bool == false, "a finished copy check read as dropped")
        // A copy that changed after SAFE: the words must stop saying clear (K084).
        twinA.withdrawDestinationAuthority("destination TWIN changed after verification")
        let changed = control.job(model, twinA)
        require(changed["verdict"] as? String == "verified_attention"
                    && changed["verdictLine"] as? String == VerdictBadge.attentionLine
                    && changed["needsAttention"] as? Bool == true,
                "a withdrawn SAFE still read as safe to clear: \(changed)")
        reply = await send(["command": "stage-retry", "job": twinB.id.uuidString])
        require(reply["ok"] as? Bool == false, "retry of a job with no plan was staged")
        require((reply["error"] as? String)?.contains("too old to retry") == true,
                "retry of a job with no plan did not say why: \(reply)")
        require(model.retryRefusals[twinB.id] == nil, "an unoffered retry still reached the model")

        // Eject: the control's gate, the sheet's words, the sheet's buttons.
        let network = Volume(path: card, name: "SHARE", isEjectable: false, isExternal: false,
                             isLocal: false, totalBytes: nil, freeBytes: nil)
        let refusal = control.ejectRefusal(model, network, ["force": true])
        require((refusal?["error"] as? String)?.contains("network volume") == true,
                "a network volume eject was not refused: \(String(describing: refusal))")

        let cardVolume = Volume(path: card, name: "CARD", isEjectable: true, isExternal: true,
                                isLocal: true, totalBytes: nil, freeBytes: nil)
        let copying = makeJob("C001", .copying)
        model.jobs = [copying]
        let running = control.ejectRefusal(model, cardVolume, ["confirm": true])
        require(running?["needs"] as? String == "force", "a mid-copy eject did not need force")
        require((running?["error"] as? String)?.hasPrefix("Eject a card mid-transfer?") == true,
                "the mid-copy refusal was not the sheet's title: \(String(describing: running))")
        require(control.ejectRefusal(model, cardVolume, ["force": true]) == nil,
                "force did not clear the mid-copy gate")
        // A live engine keeps the card open and macOS refuses the eject, so
        // the sheet must not promise that ejecting stops the read, and a
        // refusal names the transfer instead of diskutil's raw text.
        let midCopy = EjectSheetText.plain(.transferRunning(copying, asSource: true), volumeName: "CARD")
        require(!midCopy.contains("Ejecting stops the read") && midCopy.contains("stop the transfer"),
                "the mid-copy sheet still promised an eject that macOS refuses: \(midCopy)")
        let busy = AppModel.ejectFailureText(diskutilOutput: "Volume CARD on disk4s1 failed to unmount: dissented by PID 123",
                                             hold: .transferRunning(copying, asSource: true),
                                             volumeName: "CARD")
        require(busy.contains("Stop the transfer first") && !busy.contains("dissented"),
                "a refused mid-copy eject showed diskutil's text: \(busy)")
        let notStarted = makeJob("Q001", .queued)
        require(AppModel.ejectFailureText(diskutilOutput: "in use by Finder",
                                          hold: .transferRunning(notStarted, asSource: true),
                                          volumeName: "CARD") == "in use by Finder",
                "a refused eject blamed a queued transfer that has opened nothing")
        require(AppModel.ejectFailureText(diskutilOutput: " raw refusal\n", hold: nil, volumeName: "CARD")
                    == "raw refusal",
                "an eject refused for another reason lost diskutil's text")
        let details = control.ejectDetails(model, cardVolume)
        let hold = details["hold"] as? [String: Any]
        require(hold?["kind"] as? String == "transfer_running" && hold?["risky"] as? Bool == true,
                "eject details did not carry the hold: \(details)")

        let kept = makeJob("D001", .done)
        kept.fullyVerified = true
        kept.wipeBlockers = ["copies span only 1 known physical device(s); 2+ required"]
        model.jobs = [kept]
        let keptJob = control.job(model, kept)
        require(keptJob["keepCardNote"] as? String == "Keep the card. Clearing it requires two independent backups."
                    && keptJob["keepReasons"] as? [String] == kept.wipeBlockers.map(Job.plainWipeBlocker),
                "a verified card lost the reason to keep it: \(keptJob)")
        kept.launchPlanSnapshot = JournalLaunchPlan(
            src: "/Volumes/CARD", rawRoots: [], destinations: [], args: [], enginePython: "", engineRoot: "",
            sourceVolumeUUID: nil, rootVolumeUUIDs: [], sourceFileID: nil, rootFileIDs: [], mirroredFolder: "",
            organizationFolder: "", cardLabel: "D001",
            shoot: ShootContext(project: "", day: "2026-12-31", rules: ClearanceRules(), parentRun: UUID()))
        require(control.job(model, kept)["keepReasons"] == nil, "an archive copy listed reasons to keep a card")
        kept.launchPlanSnapshot = nil
        let oneDrive = control.ejectRefusal(model, cardVolume, [:])
        require(oneDrive?["needs"] as? String == "confirm", "a one-drive eject did not ask for confirm")
        require((oneDrive?["error"] as? String)?.contains("keep this card and don't format it") == true,
                "the one-drive refusal lost the sheet's words: \(String(describing: oneDrive))")
        require(control.ejectRefusal(model, cardVolume, ["confirm": true]) == nil,
                "confirm did not clear a warning that cannot damage a copy")

        // The same result, still current for the staged card, ejects on one
        // click. The answer keeps the button's reminder.
        let benchVolumes = model.volumes
        model.jobs = []
        reply = await send(["command": "stage-source", "path": card])
        let current = Job(label: "D002", sourcePath: cardStd, destinations: [dest + "/D002"],
                          sourceAssignmentID: model.sourceAssignmentID)
        current.phase = .done
        current.fullyVerified = true
        current.wipeBlockers = kept.wipeBlockers
        model.jobs = [current]
        model.volumes = [Volume(path: cardStd, name: "CARD", isEjectable: true, isExternal: true,
                                isLocal: true, totalBytes: nil, freeBytes: nil)]
        reply = await send(["command": "eject-check", "volume": "CARD"])
        require(reply["message"] as? String == "CARD ejects on one click. Verified to one drive only. Keep the card.",
                "eject-check dropped the keep-the-card reminder: \(reply)")
        model.jobs = []
        model.volumes = benchVolumes
        reply = await send(["command": "clear-source"])

        // A finished Fast-mode run: COPIED · NOT VERIFIED, nothing failed.
        // No copy is in progress, so confirm is enough, as the README says.
        let fast = makeJob("E001", .done)
        model.jobs = [fast]
        require(control.job(model, fast)["copiedClean"] as? Bool == true,
                "a clean Fast-mode run did not read as copied")
        let unverified = control.ejectRefusal(model, cardVolume, [:])
        require(unverified?["needs"] as? String == "confirm",
                "a finished unverified run's card needed more than confirm: \(String(describing: unverified))")
        require(control.ejectRefusal(model, cardVolume, ["confirm": true]) == nil,
                "confirm did not clear a finished unverified run")
        fast.filesFailed = 1
        require(control.job(model, fast)["copiedClean"] as? Bool == false,
                "a run with a failed file read as a clean copy")
        fast.filesFailed = 0
        for blocker in ["2 source object(s) were not copied", "source tree changed after the initial scan"] {
            fast.wipeBlockers = ["copy is not fully verified", blocker]
            require(control.job(model, fast)["copiedClean"] as? Bool == false,
                    "a run the engine called incomplete read as a clean copy: \(blocker)")
        }
        for blocker in ["full flush-to-media failed on at least one destination file",
                        "camera-written MHL custody was not preserved consistently"] {
            fast.wipeBlockers = ["copy is not fully verified", blocker]
            require(control.job(model, fast)["copiedClean"] as? Bool == false,
                    "a Fast run the window shows amber read as a clean copy: \(blocker)")
        }
        fast.wipeBlockers = ["copy is not fully verified"]
        require(control.job(model, fast)["copiedClean"] as? Bool == true,
                "Fast mode's own blocker stopped a clean copy reading as copied")

        // A verified run the window shows amber is not plain "verified".
        let amber = makeJob("F001", .done)
        amber.fullyVerified = true
        amber.wipeBlockers = ["copies span only 1 known physical device(s); 2+ required"]
        require(control.job(model, amber)["verdict"] as? String == "verified",
                "a routine one-drive verified run lost its verdict")
        amber.wipeBlockers.append("source tree changed after the initial scan")
        require(control.job(model, amber)["verdict"] as? String == "verified_attention"
                    && control.job(model, amber)["needsAttention"] as? Bool == true,
                "an amber verified run read as plain verified")

        // Eject unmounts only this volume when a sibling shares its disk.
        require(AppModel.wholeDisk(of: "disk7s2") == "disk7" && AppModel.wholeDisk(of: "disk12") == "disk12"
                    && AppModel.wholeDisk(of: "/dev/disk3s1s1") == "disk3",
                "whole-disk names were not derived from partition names")
        require(AppModel.physicalDisks(fromDiskutilInfo: [
                    "ParentWholeDisk": "disk12",
                    "APFSPhysicalStores": [["APFSPhysicalStore": "disk7s2"],
                                           ["APFSPhysicalStore": "disk8s2"]]]) == ["disk7", "disk8"],
                "an APFS volume did not resolve to all its physical stores' disks")
        require(AppModel.physicalDisks(fromDiskutilInfo: ["ParentWholeDisk": "disk5"]) == ["disk5"],
                "an HFS or exFAT partition did not resolve to its parent disk")
        let diskInfo: [String: [String: Any]] = [
            "/Volumes/A": ["ParentWholeDisk": "disk13"],
            "/Volumes/B": ["ParentWholeDisk": "disk13"],
            "/Volumes/APFS": ["ParentWholeDisk": "disk20",
                              "APFSPhysicalStores": [["APFSPhysicalStore": "disk9s2"],
                                                     ["APFSPhysicalStore": "disk13s3"]]],
            "/Volumes/OTHER": ["ParentWholeDisk": "disk14"]]
        let lookup: (String) -> [String: Any]? = { diskInfo[$0] ?? ($0 == "/" ? ["ParentWholeDisk": "disk3",
            "APFSPhysicalStores": [["APFSPhysicalStore": "disk0s2"]]] : nil) }
        require(AppModel.ejectVerb(for: "/Volumes/A", otherMountedPaths: ["/Volumes/B", "/Volumes/OTHER"],
                                   info: lookup) == "unmount",
                "a partition with a mounted sibling was ejected whole")
        require(AppModel.ejectVerb(for: "/Volumes/A", otherMountedPaths: ["/Volumes/APFS"],
                                   info: lookup) == "unmount",
                "a sibling on a later APFS physical store was missed")
        require(AppModel.ejectVerb(for: "/Volumes/A", otherMountedPaths: ["/Volumes/OTHER"],
                                   info: lookup) == "eject",
                "the last volume on its disk did not eject the disk")
        require(AppModel.ejectVerb(for: "/Volumes/GONE", otherMountedPaths: ["/Volumes/B"],
                                   info: lookup) == "eject",
                "an unidentified volume did not fall back to a normal eject")
        let bootedExternally: (String) -> [String: Any]? = { path in
            path == "/" || path == "/Volumes/MEDIA" ? ["ParentWholeDisk": "disk5"] : nil }
        require(AppModel.ejectVerb(for: "/Volumes/MEDIA", otherMountedPaths: [],
                                   info: bootedExternally) == "unmount",
                "a volume on the startup disk's device was ejected disk-wide")
        require(!AppModel.diskMounts(excluding: "/nonexistent").contains { $0.on == "/" },
                "the startup disk was offered as an eject sibling")
        // A volume refresh asks DiskArbitration once per mount. Dropping the
        // entry, as mount and unmount events do, makes a card replugged at
        // the same path and device name get its own appearance time.
        var appearanceCache: [String: (source: String, appeared: Date?)] = [:]
        var probes = 0
        var probeAnswer = Date(timeIntervalSince1970: 10_000)
        let probe: (String) -> Date? = { _ in probes += 1; return probeAnswer }
        let firstSeen = Volume.cachedAppearanceDate(path: card, source: "/dev/disk9s1",
                                                    cache: &appearanceCache, probe: probe)
        let againSeen = Volume.cachedAppearanceDate(path: card, source: "/dev/disk9s1",
                                                    cache: &appearanceCache, probe: probe)
        require(probes == 1 && firstSeen == againSeen,
                "a refresh asked DiskArbitration again for a mount it had already read")
        appearanceCache.removeValue(forKey: card)
        probeAnswer = Date(timeIntervalSince1970: 20_000)
        let replugSeen = Volume.cachedAppearanceDate(path: card, source: "/dev/disk9s1",
                                                     cache: &appearanceCache, probe: probe)
        require(probes == 2 && replugSeen == probeAnswer,
                "a replugged card inherited the old card's appearance time")
        _ = Volume.cachedAppearanceDate(path: card, source: "/dev/disk10s1",
                                        cache: &appearanceCache, probe: probe)
        require(probes == 3, "a different device at the same path reused the cached time")
        // A queued eject rechecks the mount and any new transfer first.
        var queuedCard = Volume(path: card, name: "CARD", isEjectable: true, isExternal: true,
                                isLocal: true, totalBytes: nil, freeBytes: nil)
        queuedCard.appearedAt = Date(timeIntervalSince1970: 1_000)
        let queuedSavedVolumes = model.volumes
        let queuedSavedJobs = model.jobs
        model.volumes = [queuedCard]
        model.jobs = []
        let identity = AppModel.mountIdentity(queuedCard)
        require(model.queuedEjectRefusal(queuedCard, identity: identity, approval: .oneClick) == nil,
                "an unchanged idle card was refused at queued eject")
        let cleared = makeJob("CLEARED", .done)
        cleared.fullyVerified = true
        cleared.safeToWipe = true
        require(cleared.verdict == .safeToWipe, "a clear card without a media warning lost auto-eject")
        let empty = makeJob("EMPTY", .copying)
        require(AppModel.apply(event: ["event": "source_warning", "empty_clip_count": 1,
                                       "message": "Empty clip"], to: empty), "empty clip event refused")
        require(AppModel.apply(event: ["event": "job_done", "fully_verified": true,
                                       "empty_clip_count": 0], to: empty), "completion refused")
        require(empty.verdict == .running && !empty.safeToWipe, "job_done released a card before the reports")
        // Simulate the verified exit after the reports and final attestation.
        empty.phase = .done
        empty.safeToWipe = true
        let summary = control.job(model, empty)
        require(empty.safeToWipe && empty.fullyVerified && empty.verdict == .verifiedKeepCard,
                "the media alert changed the copy proof or allowed auto-eject")
        require(summary["verdict"] as? String == "verified_attention" && summary["safeToClear"] as? Bool == false
                && !WebhookPayload.from(job: empty).safeToWipe, "an agent got clearance for an empty clip")
        require(summary["emptyClipCount"] as? Int == 1 && summary["needsAttention"] as? Bool == true
                && (summary["mediaWarning"] as? String)?.contains("1 empty clip") == true
                && empty.spokenResult.contains("1 empty clip"), "the operator and the agent need the media warning")
        let emptyRecord = JobJournalRecord(job: empty, plan: nil)
        require(emptyRecord.emptyClipCount == 1 && emptyRecord.safeToWipe && HistoryExport.needsAttention(emptyRecord)
                && HistoryExport.verdictLine(for: emptyRecord) == empty.verdictLine
                && !JobHistoryStatusFilter.safeToWipe.matches(record: emptyRecord)
                && JobHistoryStatusFilter.failedOrUnverified.matches(job: empty), "history lost the media alert")
        empty.safeToWipe = false
        empty.fullyVerified = false
        require(!AppControl.copiedClean(empty), "accept-copied hid an empty clip")
        for bad in [true, -1, 2.5, "1"] as [Any] {
            require(!AppModel.apply(event: ["event": "job_done", "empty_clip_count": bad], to: empty),
                    "malformed empty clip count was accepted")
        }
        // A terminal hold cannot accompany a positive clearance elsewhere in the same event.
        func acceptsClearance(_ reported: Any?, emptyClips: Int) -> Bool {
            let job = makeJob("PROTOCOL", .copying)
            require(job.acceptAttestation(safe: true, blockers: []), "test attestation failed")
            var event: [String: Any] = ["event": "offload_complete", "ok": true, "fully_verified": true,
                                        "safe_to_wipe_source": true, "empty_clip_count": emptyClips]
            event["safe_to_clear"] = reported
            let accepted = AppModel.apply(event: event, to: job)
            require(accepted == job.sawOffloadComplete, "a refused terminal result was partly applied")
            return accepted
        }
        require(!acceptsClearance(false, emptyClips: 0) && !acceptsClearance(true, emptyClips: 1),
                "contradictory terminal card clearance was accepted")
        require(!acceptsClearance(1, emptyClips: 0) && !acceptsClearance("false", emptyClips: 1),
                "a non-Boolean card clearance was accepted")
        require(acceptsClearance(true, emptyClips: 0) && acceptsClearance(false, emptyClips: 1)
                && acceptsClearance(nil, emptyClips: 0), "valid or older protocol 3 completion was refused")
        let automatic = AppModel.EjectApproval.currentSource(cleared.id)
        require(model.queuedEjectRefusal(queuedCard, identity: identity, approval: automatic) != nil,
                "an idle volume without the approved job qualified for automatic eject")
        model.jobs = [cleared]
        cleared.withdrawDestinationAuthority("a verified file disappeared")
        require(model.queuedEjectRefusal(queuedCard, identity: identity, approval: automatic) != nil
                    && model.queuedEjectRefusal(queuedCard, identity: identity, approval: .oneClick) != nil,
                "a withdrawn result still allowed automatic or one-click eject")
        let earlier = AppModel.EjectApproval.confirmed(.destinationCheckPending(cleared))
        require(model.queuedEjectRefusal(queuedCard, identity: identity, approval: earlier) != nil,
                "a confirmation to eject while checking covered a later withdrawal")
        model.jobs = []
        var swapped = queuedCard
        swapped.appearedAt = Date(timeIntervalSince1970: 2_000)
        model.volumes = [swapped]
        require(model.queuedEjectRefusal(queuedCard, identity: identity, approval: .oneClick) != nil,
                "a card replaced while the eject waited was ejected")
        model.volumes = [queuedCard]
        require(model.queuedEjectRefusal(queuedCard, identity: identity + "-other", approval: .oneClick) != nil,
                "a different mount at the same path and time was ejected")
        let started = makeJob("Q001", .copying)
        model.jobs = [started]
        require(model.queuedEjectRefusal(queuedCard, identity: identity, approval: .oneClick) != nil,
                "a transfer that started while the eject waited was ejected without force")
        let forced = AppModel.EjectApproval.confirmed(.transferRunning(started, asSource: true))
        require(model.queuedEjectRefusal(queuedCard, identity: identity, approval: forced) == nil,
                "a forced eject of the transfer it was approved for was refused")
        let another = AppModel.EjectApproval.confirmed(.transferRunning(makeJob("OTHER", .copying), asSource: true))
        require(model.queuedEjectRefusal(queuedCard, identity: identity, approval: another) != nil,
                "force approved for one transfer covered a different one")
        // Sleep during a copy adds one warning and leaves the verdict alone.
        let warningsBeforeSleep = started.warningCount
        let verdictBeforeSleep = started.verdict
        model.noteSystemWillSleep()
        model.noteSystemDidWake()
        require(started.warningCount == warningsBeforeSleep + 1,
                "a copy running through system sleep did not say the Mac slept")
        require(started.verdict == verdictBeforeSleep, "system sleep changed a copy's verdict")
        model.noteSystemDidWake()
        require(started.warningCount == warningsBeforeSleep + 1, "one sleep was reported twice")
        // A refused eject leaves its reason for that volume's eject control,
        // only while that mount is still there.
        var ghost = Volume(path: card + "/GHOST", name: "GHOST", isEjectable: true, isExternal: true,
                           isLocal: true, totalBytes: nil, freeBytes: nil)
        ghost.appearedAt = Date(timeIntervalSince1970: 5_000)
        var replaced = ghost
        replaced.appearedAt = Date(timeIntervalSince1970: 6_000)
        func ejectAndWait(_ volume: Volume, from control: UUID? = nil,
                          thenStart job: Job? = nil) async throws {
            model.eject(volume, from: control)
            // A transfer that starts after the request, before it runs.
            if let job { model.jobs = [job] }
            let deadline = Date().addingTimeInterval(15)
            while model.ejectingVolumePaths.contains(volume.path), Date() < deadline {
                try await Task.sleep(nanoseconds: 100_000_000)
            }
        }
        model.jobs = []
        model.volumes = [ghost]
        try await ejectAndWait(replaced)   // the request names a mount that is not this one
        require(model.ejectRefusal(for: replaced) == nil && model.ejectRefusal(for: ghost) == nil,
                "a refusal was stored for a mount that is not there")
        require(model.lastEjectError?.contains("changed before it could be ejected") == true,
                "the banner lost the refusal for a missing mount")
        model.volumes = [ghost]
        model.jobs = []
        let railControl = UUID(), shelfControl = UUID()
        try await ejectAndWait(ghost, from: shelfControl, thenStart: makeJob("Q002", .copying))
        require(model.ejectRefusal(for: ghost)?.contains("transfer started") == true,
                "a refused eject left no reason for its control: \(model.ejectRefusals)")
        require(model.ejectRefusal(for: replaced) == nil,
                "another mount at the same path inherited the eject reason")
        // A diskutil failure names the program holding the card, not a PID.
        require(AppModel.ejectFailureReason("Volume CARD on disk4s1 failed to unmount: dissented by PID 412 (/usr/sbin/mds)")
                    .hasPrefix("Spotlight"), "an mds holder was not called Spotlight")
        let finderHold = AppModel.ejectFailureReason("""
            Unmount was dissented by PID 77 (/System/Library/CoreServices/Finder.app/Contents/MacOS/Finder)
            Dissenter parent PPID 1 (/sbin/launchd)
            """)
        require(finderHold.contains("Finder") && !finderHold.contains("launchd"),
                "the holder was not named, or launchd was named instead: \(finderHold)")
        require(AppModel.ejectFailureReason("").contains("no reason"), "empty output had no fallback")
        // The real Spotlight refusal is longer than 200 characters; the name
        // of what holds the drive sits at the front and must still be read.
        let longHold = AppModel.ejectFailureText(diskutilOutput: """
            Volume CARD_A001_2026 on disk4s1 failed to unmount: dissented by PID 4821 (/System/Library/Frameworks/CoreServices.framework/Versions/A/Frameworks/Metadata.framework/Versions/A/Support/mdworker_shared)
            Dissenter parent PPID 1 (/sbin/launchd)
            """, hold: nil, volumeName: "CARD_A001_2026")
        require(longHold.contains("Spotlight") && !longHold.contains("launchd"),
                "a long Spotlight refusal lost its reason: \(longHold)")
        require(AppModel.ejectFailureReason("first\nUnrelated error").hasSuffix("Unrelated error")
                    && !AppModel.ejectFailureReason("first\nUnrelated error").contains("first"),
                "an unrelated failure did not keep its last line")
        // Only the control that asked shows the reason.
        require(model.showsEjectRefusal(ghost, control: shelfControl)
                    && !model.showsEjectRefusal(ghost, control: railControl),
                "the reason showed on a control that did not ask for the eject")
        // A cancelled force sheet hands nothing to a later eject.
        model.armForceEject(ghost, control: railControl)
        require(model.takeForceEjectInitiator(ghost) == railControl,
                "the force sheet lost the control that opened it")
        require(model.takeForceEjectInitiator(ghost) == nil,
                "a force-sheet initiator was handed out twice")
        // An eject with no button (the CLI) shows the reason on none.
        model.jobs = []
        try await ejectAndWait(ghost, thenStart: makeJob("Q003", .copying))
        require(model.ejectRefusal(for: ghost) != nil
                    && !model.showsEjectRefusal(ghost, control: shelfControl)
                    && !model.showsEjectRefusal(ghost, control: railControl),
                "a CLI eject's reason showed on a button")
        model.dismissEjectRefusal(ghost)
        require(model.ejectRefusal(for: ghost) == nil, "dismissing the eject reason did not clear it")
        // A card row's Eject Source that is refused at the click says why on
        // that row, and the eject-all button can list it by its control.
        model.jobs = []
        let receiptControl = UUID()
        let notSafe = Job(label: "Q004", sourcePath: ghost.path, destinations: [])
        model.ejectSource(of: notSafe, from: receiptControl)
        require(model.showsEjectRefusal(ghost, control: receiptControl)
                    && !model.showsEjectRefusal(ghost, control: railControl),
                "a refused Eject Source left no reason on its row")
        require(model.ejectRefusals(initiatedBy: receiptControl).map(\.volume.name) == ["GHOST"]
                    && model.ejectRefusals(initiatedBy: railControl).isEmpty,
                "the per-control refusal list named the wrong cards")
        model.dismissEjectRefusal(ghost)
        model.volumes = queuedSavedVolumes
        model.jobs = queuedSavedJobs

        // A job whose crashed engine could not be ruled out may still write.
        let orphan = makeJob("G001", .failed)
        require(!AppModel.mayStillBeWriting(orphan), "a finished job read as writing")
        orphan.unresolvedRecoveryPhase = "copying"
        require(AppModel.mayStillBeWriting(orphan),
                "an unresolved crash recovery did not hold eject")
        // Even when the card was plugged in again after the job began.
        var replugged = Volume(path: card, name: "CARD", isEjectable: true, isExternal: true,
                               isLocal: true, totalBytes: nil, freeBytes: nil)
        replugged.appearedAt = Date().addingTimeInterval(3_600)
        model.jobs = [orphan]
        let orphanEject = control.ejectRefusal(model, replugged, ["confirm": true])
        require(orphanEject?["needs"] as? String == "force",
                "an unresolved crash recovery's card ejected without force: \(String(describing: orphanEject))")
        model.jobs = [fast]

        try await socketRoundTrip(control: control, model: model, root: root)
        model.jobs = []
    }

    /// The socket and the CLI, end to end, on a scratch socket.
    @MainActor
    private static func socketRoundTrip(control: AppControl, model: AppModel, root: URL) async throws {
        let fm = FileManager.default
        let socketPath = "/tmp/dtctl-check-\(UUID().uuidString.prefix(8)).sock"
        defer { unlink(socketPath) }
        let server = ControlSocketServer(path: socketPath) { data in await control.handle(data) }
        try server.start()
        var info = stat()
        require(lstat(socketPath, &info) == 0 && (info.st_mode & 0o777) == 0o600,
                "the socket file is not mode 0600")
        do {
            let rival = ControlSocketServer(path: socketPath) { _ in Data() }
            try rival.start()
            rival.stop()
            require(false, "a second server took a live socket")
        } catch ControlSocketServer.StartError.inUse {}

        let engineRoot = URL(fileURLWithPath: fm.currentDirectoryPath).deletingLastPathComponent().path
        require(fm.fileExists(atPath: engineRoot + "/dumptruck/ctl.py"),
                "dumptruck/ctl.py not found beside DumptruckApp (run from DumptruckApp/)")
        func ctl(_ args: [String]) async -> (status: Int32, out: String, err: String) {
            await runProcess("/usr/bin/env", ["python3", "-m", "dumptruck.ctl", "--socket", socketPath] + args,
                             cwd: engineRoot)
        }
        var result = await ctl(["--json", "status"])
        require(result.status == 0, "ctl status exited \(result.status): \(result.err)")
        let parsed = try JSONSerialization.jsonObject(with: Data(result.out.utf8)) as? [String: Any]
        let app = (parsed?["state"] as? [String: Any])?["app"] as? [String: Any]
        require(app?["protocol"] as? Int == AppControl.protocolVersion, "ctl status lost the protocol")
        // Restart the CLI between reads. Polling must work without a persistent client connection.
        let snapshotReply = await ctl(["events"])
        require(snapshotReply.status == 0, "events failed on the control socket: \(snapshotReply.err)")
        let snapshot = try JSONSerialization.jsonObject(with: Data(snapshotReply.out.utf8)) as? [String: Any]
        guard let first = snapshot?["cursor"] as? String, let job = model.jobs.first,
              let rows = snapshot?["jobs"] as? [[String: Any]],
              rows.first?["runID"] as? String == job.runID.uuidString else {
            throw ProductionError("events lost the active run or cursor on the control socket")
        }
        job.filesFailed = 1
        let deltaReply = await ctl(["events", "--after", first])
        require(deltaReply.status == 0, "events --after failed: \(deltaReply.err)")
        let delta = try JSONSerialization.jsonObject(with: Data(deltaReply.out.utf8)) as? [String: Any]
        guard let second = delta?["cursor"] as? String, second != first,
              delta?["type"] as? String == "job", let row = delta?["job"] as? [String: Any],
              row["id"] as? String == job.id.uuidString, row["filesFailed"] as? Int == 1 else {
            throw ProductionError("a fresh client missed the job change after its saved cursor")
        }
        let idle = await ctl(["events", "--after", second])
        require(idle.status == 0 && idle.out.isEmpty, "a resumed client received a duplicate event")
        job.filesFailed = 0
        result = await ctl(["stage", root.appendingPathComponent("NOPE").path])
        require(result.status == 1, "a refused ctl command exited \(result.status)")
        require(result.err.contains("refused: Only an existing folder"), "ctl did not print the reason: \(result.err)")
        result = await ctl(["stop", "nobody"])
        require(result.status == 1 && result.err.contains("No job has the id"), "ctl stop of nobody: \(result.err)")
        // wait on a clean Fast-mode run: its own exit code, or 0 when asked.
        require(model.jobs.first?.label == "E001", "the Fast-mode job is not staged for wait")
        result = await ctl(["wait", "E001"])
        require(result.status == 5 && result.out.contains("COPIED · NOT VERIFIED"),
                "wait on a clean Fast-mode run exited \(result.status): \(result.out) \(result.err)")
        result = await ctl(["wait", "E001", "--accept-copied"])
        require(result.status == 0, "wait --accept-copied exited \(result.status): \(result.err)")
        model.jobs.first?.filesFailed = 2
        result = await ctl(["wait", "E001", "--accept-copied"])
        require(result.status == 1, "wait --accept-copied passed a run with failed files")
        model.jobs.first?.filesFailed = 0

        // A request with no newline is answered only after a clean EOF; one
        // that stalls until the read timeout is refused, never run.
        let unterminated = """
            import socket, sys
            s = socket.socket(socket.AF_UNIX); s.connect(sys.argv[1]); s.sendall(b'{"command":"status"}')
            if sys.argv[2] == "eof": s.shutdown(socket.SHUT_WR)
            print(s.makefile().readline())
            """
        result = await runProcess("/usr/bin/env", ["python3", "-c", unterminated, socketPath, "eof"],
                                  cwd: engineRoot)
        require(result.out.contains(#""ok":true"#),
                "a request ended by EOF lost its answer: \(result.out) \(result.err)")
        result = await runProcess("/usr/bin/env", ["python3", "-c", unterminated, socketPath, "stall"],
                                  cwd: engineRoot)
        require(result.out.contains("never ended with a newline") && result.out.contains(#""ok":false"#),
                "a stalled request without a newline was run: \(result.out) \(result.err)")

        server.stop()
        require(lstat(socketPath, &info) != 0, "stop left the socket file")
        result = await ctl(["status"])
        require(result.status == 3 && result.err.contains("not answering"),
                "ctl against no app exited \(result.status): \(result.err)")

        // A crashed run's socket is replaced; a plain file is never removed.
        let stale = socket(AF_UNIX, SOCK_STREAM, 0)
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: Array(socketPath.utf8)) }
        _ = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(stale, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        close(stale)
        let again = ControlSocketServer(path: socketPath) { data in await control.handle(data) }
        try again.start()
        again.stop()
        try Data("keep me".utf8).write(to: URL(fileURLWithPath: socketPath))
        do {
            let rival = ControlSocketServer(path: socketPath) { _ in Data() }
            try rival.start()
            rival.stop()
            require(false, "a server replaced a plain file")
        } catch ControlSocketServer.StartError.notASocket {}
        require(fm.contents(atPath: socketPath) == Data("keep me".utf8), "a plain file was touched")
    }

    /// Runs a process without blocking the main actor, which the socket's
    /// handler needs while the CLI waits for its reply.
    private static func runProcess(_ executable: String, _ arguments: [String],
                                   cwd: String) async -> (status: Int32, out: String, err: String) {
        await withCheckedContinuation { continuation in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: executable)
            process.arguments = arguments
            process.currentDirectoryURL = URL(fileURLWithPath: cwd)
            var env = ProcessInfo.processInfo.environment
            env["PYTHONDONTWRITEBYTECODE"] = "1"
            process.environment = env
            let out = Pipe()
            let err = Pipe()
            process.standardOutput = out
            process.standardError = err
            process.terminationHandler = { proc in
                let o = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                let e = String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                continuation.resume(returning: (proc.terminationStatus, o, e))
            }
            do {
                try process.run()
                try? out.fileHandleForWriting.close()
                try? err.fileHandleForWriting.close()
            } catch {
                continuation.resume(returning: (-1, "", "\(error)"))
            }
        }
    }
}
