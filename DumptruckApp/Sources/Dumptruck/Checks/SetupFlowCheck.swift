import Foundation

/// Setup-flow annoyances (Joshua, 2026-09-28):
/// - a typed card name survives the card read landing and a Re-read Card,
///   and only the name field's own write path marks it as typed;
/// - a newly staged card opens the bench;
/// - setup refusals clear when their cause is fixed;
/// - ordinary next steps are told apart from real problems, and Start
///   waits out the card read instead of asking for a name;
/// - two cards that both mount as "NO NAME" read apart;
/// - the overlap refusal describes both directions;
/// - Start Offload runs a staged batch when no single card is staged.
enum SetupFlowCheck {

    @inline(__always)
    static func require(_ condition: @autoclosure () -> Bool, _ message: String) {
        guard condition() else { fatalError(message) }
    }

    @MainActor
    static func run() async throws {
        // 1. Which name wins when an inspection lands. Pure.
        require(AppModel.labelAfterInspection(current: "MINE", editedByUser: true,
                                              retryLabel: nil, suggested: "A001") == "MINE",
                "a typed name must survive the card read")
        require(AppModel.labelAfterInspection(current: "", editedByUser: true,
                                              retryLabel: nil, suggested: "A001") == "A001",
                "an emptied field takes the suggestion")
        require(AppModel.labelAfterInspection(current: "OLD", editedByUser: false,
                                              retryLabel: nil, suggested: "A001") == "A001",
                "an untyped field takes the suggestion")
        require(AppModel.labelAfterInspection(current: "MINE", editedByUser: true,
                                              retryLabel: "RETRY", suggested: "A001") == "MINE",
                "a name typed after a retry was staged wins")
        require(AppModel.labelAfterInspection(current: "RETRY", editedByUser: false,
                                              retryLabel: "RETRY", suggested: "A001") == "RETRY",
                "a staged retry keeps its frozen key")

        // A drive macOS blocks reads as a fix, not a raw errno. Pure.
        let denied = "source traversal failed at /Volumes/A001: [Errno 1] Operation not permitted: '/Volumes/A001'"
        require(AppModel.permissionMessage(denied)?.contains("Removable Volumes") == true,
                "a denied drive names the setting that fixes it")
        require(AppModel.permissionMessage(denied)?.contains("the drive A001.") == true,
                "a denied drive says which drive")
        let deniedDest = "copy failed: [Errno 1] Operation not permitted: '/Volumes/SHUTTLE B/A001/C0001.MP4'"
        let destText = AppModel.permissionMessage(deniedDest) ?? ""
        require(destText.contains("the drive SHUTTLE B.") && !destText.contains("source"),
                "a denied backup drive is named without calling it the source")
        let apostrophe = "[Errno 1] Operation not permitted: \"/Volumes/Joe's SSD/A001/C0001.MP4\""
        require(AppModel.permissionMessage(apostrophe)?.contains("the drive Joe's SSD.") == true,
                "a drive name with an apostrophe is named in full")
        require(AppModel.permissionMessage("[Errno 1] Operation not permitted: '/Users/x/Desktop'") == nil,
                "a denial outside /Volumes keeps the engine's words")
        require(AppModel.permissionMessage("source is not a readable directory: /Volumes/A001") == nil,
                "an unmounted card keeps its own message")

        // 5. Next steps are quiet; problems keep the warning color. Pure.
        for step in [AppModel.pickSourceReason, AppModel.noDestinationReason,
                     AppModel.readingCardReason, AppModel.nameCardReason] {
            require(AppModel.isNextStepReason(step), "\(step) is a next step")
        }
        for problem in [AppModel.sourceChangedReason, AppModel.runningTransferReason,
                        AppModel.sourceOverlapReason,
                        "Job history unavailable. Fix it before starting a transfer."] {
            require(!AppModel.isNextStepReason(problem), "\(problem) is a problem")
        }

        // 8. The overlap refusal covers a destination that CONTAINS the source.
        require(AppModel.sourceOverlapReason.contains("one is inside the other"),
                "overlap wording must cover both directions")
        require(!AppModel.sourceOverlapReason.contains("destination inside the source"),
                "the one-directional wording is gone")

        let fm = FileManager.default
        let root = fm.temporaryDirectory
            .appendingPathComponent("dumptruck-setup-flow-check-\(UUID().uuidString)")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let card = root.appendingPathComponent("CARD_ONE").path
        let card2 = root.appendingPathComponent("CARD_TWO").path
        let dest = root.appendingPathComponent("DEST").path
        for path in [card, card2, dest] {
            try fm.createDirectory(atPath: path, withIntermediateDirectories: true)
        }
        try Data("clip".utf8).write(to: URL(fileURLWithPath: card + "/clip.mov"))
        try Data("clip".utf8).write(to: URL(fileURLWithPath: card2 + "/clip.mov"))

        let journal = JobJournal(url: root.appendingPathComponent("jobs.json"), historyLimit: 10)
        let model = AppModel(journal: journal)
        defer { model.terminateAllEngines() }

        // The engine may be real (a quick inspect of a tiny folder) or absent
        // (an immediate failure); either way the read settles.
        func settle(_ what: String) async throws {
            for _ in 0..<300 where model.inspecting {
                try await Task.sleep(nanoseconds: 100_000_000)
            }
            require(!model.inspecting, "the card read must settle (\(what))")
        }

        // A Save Preset refusal is shown in the sheet only. Copying it into
        // the main banner left a stale strip behind after Cancel.
        require(model.destinationAnchorsWithoutExtraFolders.isEmpty,
                "a new model starts with no destinations")
        model.lastSetupError = nil
        let presetRefusal = model.saveCurrentIngestPreset(named: "Check")
        require(presetRefusal != nil, "saving a preset with no destination is refused")
        require(model.lastSetupError == nil,
                "a Save Preset refusal must not reach the main banner")

        // A preset whose drive holds a card waiting in the batch is refused at
        // Apply, as picking that drive by hand is. Nothing is staged.
        let batchCard = dest + "/BATCH_CARD"
        try fm.createDirectory(atPath: batchCard, withIntermediateDirectories: true)
        model.batchStagingModel.candidates = [BatchSourceCandidate(path: batchCard)]
        let overlapPreset = IngestPreset(
            id: UUID(), name: "Overlap", destinationAnchors: [dest],
            mirroredDestinationFolder: "",
            settings: IngestPresetSettings(
                folderTemplate: "{Project}/Raws", projectName: "SHOW",
                verifyMode: "full", sourceReread: false, reverifyExisting: false,
                extraHashes: "", makeReports: true, thumbnails: true,
                slateFirst: false, openReportWhenDone: false, queueMode: "off"),
            createdAt: Date(), updatedAt: Date())
        let overlapRefusal = model.applyIngestPreset(overlapPreset)
        require(overlapRefusal?.contains("overlaps the batch card") == true,
                "a preset over a batch card must be refused, got \(String(describing: overlapRefusal))")
        require(model.destinationPaths.isEmpty, "a refused preset stages nothing")
        model.batchStagingModel.candidates = []
        try fm.removeItem(atPath: batchCard)
        model.lastSetupError = nil

        // An applied preset says in the banner that it swapped the project
        // and turned on Fast. The settings it writes are put back after.
        let presetKeys = [Pref.folderTemplate, Pref.projectName, Pref.verifyMode,
                          Pref.sourceReread, Pref.reverifyExisting, Pref.extraHashes,
                          Pref.makeReports, Pref.thumbnails, Pref.slateFirst,
                          Pref.openReportWhenDone, Pref.queueMode]
        let savedPrefs = presetKeys.map { UserDefaults.standard.object(forKey: $0) }
        UserDefaults.standard.set("OTHER_SHOW", forKey: Pref.projectName)
        UserDefaults.standard.set("full", forKey: Pref.verifyMode)
        var fastPreset = overlapPreset
        fastPreset.settings.verifyMode = "fast"
        require(model.applyIngestPreset(fastPreset) == nil, "the preset applies once the batch is empty")
        let applyNote = model.lastSetupError ?? ""
        require(applyNote.contains("project is now \"SHOW\"") && applyNote.contains("Fast"),
                "applying a preset must say what it changed, got \(applyNote)")
        model.unassignDestination(dest)
        for (key, value) in zip(presetKeys, savedPrefs) {
            if let value { UserDefaults.standard.set(value, forKey: key) }
            else { UserDefaults.standard.removeObject(forKey: key) }
        }
        require(model.destinationPaths.isEmpty, "the applied preset's drive is cleared again")
        model.lastSetupError = nil

        // 3. A newly staged card opens the bench, whatever state it was in.
        model.benchCollapsed = true
        require(model.assign(card, as: .source), "stage the card")
        require(!model.benchCollapsed, "staging a card must open the bench")

        // 5. While the card is read, Start says so rather than the name-the-card reason.
        //    No await since staging, so the read cannot have landed yet.
        require(model.inspecting, "staging starts the card read")
        require(model.assignDroppedDestinations([dest]), "stage a destination")
        let reading = model.startBlockedReason
        require(reading != nil, "Start must be blocked while the card is read")
        if model.engineConfigurationError == nil {
            require(reading == AppModel.readingCardReason,
                    "the gate must say the card is being read, got \(String(describing: reading))")
        }

        // 4. The explanation reaches the strip; typing the name clears it.
        model.startOrExplain()
        require(model.lastSetupError == reading, "a blocked Start explains itself")
        require(model.jobs.isEmpty, "a blocked Start creates no job")
        model.operatorEditedLabel("MY_CARD")
        require(model.labelEditedByUser && model.label == "MY_CARD", "the field write marks the name as typed")
        require(model.lastSetupError == nil, "editing the name clears the stale explanation")

        // 1. The typed name survives the read landing.
        try await settle("first read")
        require(model.label == "MY_CARD", "the card read must not replace a typed name, got \(model.label)")

        // 6. Re-read Card: same card, new session and read, name kept.
        let session = model.sourceAssignmentID
        model.rereadStagedSource()
        require(model.sourcePath == card, "Re-read keeps the same card staged")
        require(model.sourceAssignmentID != session, "Re-read mints a new session")
        require(model.label == "MY_CARD" && model.labelEditedByUser, "Re-read keeps the typed name")
        try await settle("re-read")
        require(model.label == "MY_CARD", "the re-read must not replace a typed name, got \(model.label)")

        // 7. A card that changes after it was read re-reads itself, and Start
        //    then goes ahead. It used to stay blocked on "re-read it before
        //    starting" until the operator pressed Re-read Card, though the
        //    fresh read had already landed (Joshua, 2026-11-09).
        if model.engineConfigurationError == nil, model.inspectionError == nil,
           model.sourceMutationMonitoringActive {
            require(model.startBlockedReason == nil,
                    "a read card with a name and a destination can start, got "
                    + String(describing: model.startBlockedReason))
            try Data("new clip".utf8).write(to: URL(fileURLWithPath: card + "/clip2.mov"))
            for _ in 0..<200 where !model.sourceChangedSinceVerification {
                try await Task.sleep(nanoseconds: 50_000_000)
            }
            require(model.sourceChangedSinceVerification, "the watcher sees the new clip")
            let pending = model.startBlockedReason
            require(pending == AppModel.readingCardReason,
                    "while the changed card is re-read Start waits on the read, got "
                    + String(describing: pending))
            for _ in 0..<300 where model.startBlockedReason == AppModel.readingCardReason {
                try await Task.sleep(nanoseconds: 100_000_000)
            }
            require(model.startBlockedReason == nil,
                    "once the changed card is re-read Start goes ahead, got "
                    + String(describing: model.startBlockedReason))
            require(model.inspection?.files == 2, "the re-read counted the new clip")
            require(model.label == "MY_CARD", "the automatic re-read keeps the typed name")
            // A Start refused after its gate keeps the refusal on the bench
            // instead of Ready, until the bench changes.
            let movedDest = dest + "-moved"
            try fm.moveItem(atPath: dest, toPath: movedDest)
            model.start()
            require(model.jobs.isEmpty, "a Start with a missing destination created a job")
            require(model.postGateStartRefusal != nil && model.postGateStartRefusal == model.lastSetupError,
                    "a post-gate Start refusal did not reach the bench: "
                    + String(describing: model.postGateStartRefusal))
            model.operatorEditedLabel("OTHER_CARD")
            require(model.postGateStartRefusal == nil, "a changed bench kept the old Start refusal")
            model.operatorEditedLabel("MY_CARD")
            try fm.moveItem(atPath: movedDest, toPath: dest)
            print("SetupFlowCheck: changed-card Start gate exercised against a real card read")
        } else {
            print("SetupFlowCheck: changed-card Start gate NOT exercised (no engine or no watcher)")
        }

        // 8. Characters a folder name cannot hold become a dash as they are
        //    typed, instead of blocking Start afterwards.
        model.operatorEditedLabel("11/09:26\\A")
        require(model.label == "11-09-26-A", "typed separators become dashes, got \(model.label)")
        require(CardLabelRules.validate(model.label) == nil, "the cleaned name is usable")
        require(CardLabelRules.cleaned("Day 2 – B cam") == "Day 2 – B cam", "ordinary names are untouched")
        require(CardLabelRules.cleaned("Cam \"B\"?") == "Cam -B--" && CardLabelRules.cleaned("A*<>|") == "A----",
                "characters exFAT drives refuse become dashes too")
        require(CardLabelRules.cleaned("reel-01.v2") == "reel-01.v2", "dots stay as typed")
        model.operatorEditedLabel("MY_CARD")

        // 4. Removing a destination clears a refusal it caused.
        model.lastSetupError = "stale refusal"
        model.unassignDestination(dest)
        require(model.lastSetupError == nil, "unassigning a destination clears the stale refusal")

        // A folder inside or around a staged destination is refused with a
        // reason, not silently ignored while reporting success.
        let dayTwo = dest + "/Day2"
        try fm.createDirectory(atPath: dayTwo, withIntermediateDirectories: true)
        require(model.assign(dest, as: .destination), "stage the parent folder")
        let parentOnly = model.destinationPaths
        require(!model.useChosenFolder(dayTwo, inside: nil, as: .destination),
                "a folder inside a staged destination reported success")
        require(model.destinationPaths == parentOnly, "an overlapping folder changed the destinations")
        require(model.lastSetupError?.contains("overlaps a destination already staged") == true,
                "an overlapping folder had no reason: \(String(describing: model.lastSetupError))")
        for staged in model.destinationPaths { model.unassignDestination(staged) }
        require(model.assign(dayTwo, as: .destination), "stage the child folder")
        let childOnly = model.destinationPaths
        require(!model.useChosenFolder(dest, inside: nil, as: .destination),
                "a folder around a staged destination reported success")
        require(model.destinationPaths == childOnly, "an enclosing folder changed the destinations")
        require(model.lastSetupError?.contains("overlaps a destination already staged") == true,
                "an enclosing folder had no reason")
        // The refusal also shows beside the control that caused it, and only there.
        model.lastSetupError = nil
        model.anchoringSetupRefusal(at: .destinationsRail) {
            _ = model.useChosenFolder(dest, inside: nil, as: .destination)
        }
        require(model.setupRefusal(at: .destinationsRail)?.contains("overlaps a destination") == true,
                "a refused folder pick left no reason on the destinations rail")
        require(model.setupRefusal(at: .sourcesRail) == nil && model.setupRefusal(at: .presets) == nil,
                "a refusal showed beside a control that did not cause it")
        model.anchoringSetupRefusal(at: .sourcesRail) {}
        require(model.setupRefusal(at: .destinationsRail) != nil,
                "an action that wrote nothing moved the anchored refusal")
        // The same refusal from another control moves to that control.
        model.anchoringSetupRefusal(at: .shelfTile(dest)) {
            _ = model.useChosenFolder(dest, inside: nil, as: .destination)
        }
        require(model.setupRefusal(at: .shelfTile(dest)) != nil
                    && model.setupRefusal(at: .destinationsRail) == nil,
                "a repeated refusal stayed beside the control that raised it first")
        model.lastSetupError = "another refusal"
        require(model.setupRefusal(at: .destinationsRail) == nil,
                "a new message kept the old control's anchor")
        model.lastSetupError = nil
        for staged in model.destinationPaths { model.unassignDestination(staged) }

        // A folder on the drive that holds the source is refused when it is
        // picked, naming the drive, not later at Start.
        let volumesBeforeDriveCheck = model.volumes
        model.volumes = [Volume(path: root.path, name: "SRC_DRIVE", isEjectable: true,
                                isExternal: true, totalBytes: nil, freeBytes: nil)]
        let driveReason = AppModel.sourceDriveReason(model.endpointDisplayName(root.path))
        require(!model.assign(dest, as: .destination) && model.lastSetupError == driveReason,
                "a folder on the source's drive was accepted: \(String(describing: model.lastSetupError))")
        require(!model.assignDroppedDestinations([dest]) && model.lastSetupError == driveReason,
                "a dropped folder on the source's drive was accepted")
        require(model.destinationPaths.isEmpty, "a refused folder on the source's drive was staged")
        // A folder refused for a symlink leaves no shelf tile behind.
        let realFolder = root.appendingPathComponent("REAL").path
        let linkFolder = root.appendingPathComponent("LINK").path
        try fm.createDirectory(atPath: realFolder, withIntermediateDirectories: true)
        try fm.createSymbolicLink(atPath: linkFolder, withDestinationPath: realFolder)
        require(!model.assign(linkFolder, as: .destination)
                    && model.lastSetupError?.contains("symlink") == true,
                "a symlinked destination folder was accepted: \(String(describing: model.lastSetupError))")
        require(!model.folderEndpoints.contains { $0.path.hasSuffix("/LINK") },
                "a refused symlinked folder got a shelf tile")
        // Folders that cannot share one path are refused before the source
        // among them is taken off the rail.
        let kept = model.sourcePath
        require(kept != nil && !model.assignDroppedDestinations([kept!, realFolder]) && model.sourcePath == kept
                    && model.lastSetupError?.contains("different paths") == true,
                "a refused drop removed the staged source: \(String(describing: model.lastSetupError))")
        model.volumes = volumesBeforeDriveCheck
        model.lastSetupError = nil

        // A destination that goes missing leaves the plan with a reason, and
        // adding a destination again clears it.
        let gone = root.appendingPathComponent("GONE_DRIVE").path
        try fm.createDirectory(atPath: gone, withIntermediateDirectories: true)
        require(model.assignDroppedDestinations([dest, gone]), "stage two destinations")
        try fm.removeItem(atPath: gone)
        model.refreshVolumes()
        require(model.destinationPaths.count == 1, "the missing destination stayed staged")
        require(model.destinationsRemovedNotice?.contains("GONE_DRIVE") == true,
                "a missing destination left without a reason: \(String(describing: model.destinationsRemovedNotice))")
        try fm.createDirectory(atPath: gone, withIntermediateDirectories: true)
        require(model.assignDroppedDestinations([gone]), "add the destination again")
        require(model.destinationsRemovedNotice == nil, "adding a destination kept the went-offline notice")
        for staged in model.destinationPaths { model.unassignDestination(staged) }

        // 1. A different card starts fresh, and a programmatic write (preset,
        //    retry) is not an operator edit, so the read may replace it.
        require(model.assign(card2, as: .source), "stage a different card")
        require(!model.labelEditedByUser, "a different card must not inherit the typed flag")
        require(model.label.isEmpty, "a different card must not inherit the typed name, got \(model.label)")
        model.label = "PRESET_NAME"
        require(!model.labelEditedByUser, "a programmatic label write is not an operator edit")
        try await settle("second card")
        require(model.label != "PRESET_NAME", "an untyped name follows the card read")

        // 4. Clearing the bench clears its refusals and the typed flag.
        model.operatorEditedLabel("TYPED")
        model.lastSetupError = "stale refusal"
        model.clearSource()
        require(model.lastSetupError == nil, "clearing the bench clears the stale refusal")
        require(!model.labelEditedByUser && model.label.isEmpty, "clearing the bench forgets the typed name")

        // K189: Continue needs the card's own folder on the drive, not just
        //       a drive by that name. Another SHUTTLE has no A001 folder.
        let savedContinueTemplate = UserDefaults.standard.object(forKey: Pref.folderTemplate)
        UserDefaults.standard.set("", forKey: Pref.folderTemplate)
        for path in model.destinationPaths { model.unassignDestination(path) }
        let shuttle = root.appendingPathComponent("SHUTTLE").path
        try fm.createDirectory(atPath: shuttle, withIntermediateDirectories: true)
        let savedContinueVolumes = model.volumes
        model.volumes = [Volume(path: shuttle, name: "SHUTTLE", isEjectable: true, isExternal: true,
                                isLocal: true, totalBytes: nil, freeBytes: nil)]
        model.inspection = CardInspection(known: true, previousDestinations: [shuttle + "/A001"])
        model.label = "A001"
        require(model.continuationProposal != nil, "a known card proposes its earlier drive")
        model.continueKnownCard()
        require(model.destinationPaths.isEmpty
                    && model.continuationRefusal?.contains("no A001 folder") == true,
                "a same-name drive without the card's folder is not staged: "
                    + "\(model.destinationPaths) \(model.continuationRefusal ?? "nil")")
        try fm.createDirectory(atPath: shuttle + "/A001", withIntermediateDirectories: true)
        model.continueKnownCard()
        require(model.continuationRefusal == nil && model.destinationPaths.count == 1,
                "the drive holding the card's folder stages: \(model.destinationPaths)")
        for path in model.destinationPaths { model.unassignDestination(path) }
        model.inspection = nil
        model.label = ""
        model.lastSetupError = nil
        model.volumes = savedContinueVolumes
        if let savedContinueTemplate { UserDefaults.standard.set(savedContinueTemplate, forKey: Pref.folderTemplate) }
        else { UserDefaults.standard.removeObject(forKey: Pref.folderTemplate) }

        // A second source drop promotes both cards into a pending batch.
        // Every card must leave the shelf, even though only one is focused.
        require(model.sourceCandidatesSnapshot.contains { $0.path == card2 },
                "an unassigned card is available on the shelf")
        require(model.stageDroppedSources([card, card2]) == .batch([card, card2]),
                "a group source drop stages both cards as a batch")
        for path in [card, card2] {
            require(!model.sourceCandidatesSnapshot.contains { $0.path == path },
                    "a pending batch card must leave source candidates")
            require(!model.destinationCandidatesSnapshot.contains { $0.path == path },
                    "a pending batch card must leave destination candidates")
            require(model.assignmentBlockedReason(path, as: .destination) == AppModel.sourceOverlapReason,
                    "a pending batch source cannot also become a destination")
        }
        let removed = model.batchStagingModel.candidates.first { $0.path == card2 }!
        model.batchStagingModel.removeCandidate(id: removed.id, appModel: model)
        require(model.sourceCandidatesSnapshot.contains { $0.path == card2 },
                "removing a batch card restores it to the shelf")
        require(!model.sourceCandidatesSnapshot.contains { $0.path == card },
                "removing one batch card keeps the other staged")
        model.batchStagingModel.cancelStaging()
        require(model.sourceCandidatesSnapshot.contains { $0.path == card },
                "canceling the batch restores its remaining card")

        // 9. With only a batch staged, Start Offload starts the batch. It
        //    used to say "Pick a source disk or folder first." over three
        //    Ready cards (Joshua, 2026-10-12).
        if model.sourcePath != nil { model.clearSource() }
        model.batchStagingModel.candidates = [BatchSourceCandidate(path: card),
                                              BatchSourceCandidate(path: card2)]
        require(model.startRunsBatch, "a staged batch with no single card is what Start runs")
        require(model.toolbarStartBlockedReason != AppModel.pickSourceReason,
                "Start must not ask for a source while a batch is staged")
        if model.engineConfigurationError == nil {
            require(model.toolbarStartBlockedReason == AppModel.noDestinationReason,
                    "a batch without destinations asks for one, got "
                    + String(describing: model.toolbarStartBlockedReason))
            model.startOrExplain()
            require(model.lastSetupError == AppModel.noDestinationReason,
                    "a blocked batch Start explains itself")
        }
        require(model.jobs.isEmpty, "a blocked batch Start creates no job")

        // 10. The first card dragged over stays on the bench after it joins
        //     the batch. Start Offload still starts the batch, not that one
        //     card (Joshua, 2026-11-10).
        require(model.assign(card, as: .source), "stage the first card on the bench")
        require(model.sourcePath == card, "the first card is on the bench")
        require(model.startRunsBatch, "a card on the bench that is in the batch starts the batch")
        require(!model.stagedCardStartsBesideBatch, "a batch card is not started a second time")
        if model.engineConfigurationError == nil {
            require(model.toolbarStartBlockedReason == AppModel.noDestinationReason,
                    "Start answers for the batch, got "
                    + String(describing: model.toolbarStartBlockedReason))
        }
        model.clearSource()
        model.batchStagingModel.candidates = [BatchSourceCandidate(path: card),
                                              BatchSourceCandidate(path: card2)]

        // 11. A card that is already copying leaves the batch instead of
        //     being queued again and failing.
        let copying = Job(label: "A001", sourcePath: card, destinations: [],
                          sourceAssignmentID: UUID())
        copying.phase = .queued
        model.jobs = [copying]
        model.batchStagingModel.dropCandidatesAlreadyCopying(appModel: model)
        require(model.batchStagingModel.candidates.map(\.path) == [card2],
                "the copying card left the batch and the other stayed")
        model.jobs = []
        model.batchStagingModel.cancelStaging()
        model.lastSetupError = nil
        require(!model.startRunsBatch, "an empty batch leaves Start on the single card")

        let previousBatch = model.batchStagingModel
        model.batchStagingModel = BatchSourceStagingModel()
        model.batchStagingModel.candidates = [BatchSourceCandidate(path: card2)]
        previousBatch.candidates = [BatchSourceCandidate(path: card)]
        require(model.sourceCandidatesSnapshot.contains { $0.path == card },
                "an old batch model cannot change the shelf")
        require(!model.sourceCandidatesSnapshot.contains { $0.path == card2 },
                "a replacement batch model updates the shelf")
        model.batchStagingModel.cancelStaging()

        // 8. A drag between rails changes the card's role; a drag back to
        //    the shelf unstages it (Joshua, 2026-10-05).
        for staged in model.destinationPaths { model.unassignDestination(staged) }
        require(model.assign(card, as: .source), "stage the card for the role move")
        try await settle("role move")
        require(model.assignDroppedDestinations([card]),
                "the staged source dropped on the destinations rail moves there: \(String(describing: model.lastSetupError))")
        require(model.sourcePath == nil && model.destinationPaths == [card],
                "the card left the source slot and is the destination")
        require(model.stageDroppedSources([card]) == .assign(card),
                "the staged destination dropped on the sources rail moves back")
        require(model.sourcePath == card && model.destinationPaths.isEmpty,
                "the card left the destinations and is the source")
        try await settle("role move back")
        require(model.assignDroppedDestinations([dest]), "a real destination still stages")
        require(model.assignmentBlockedReason(card + "/clip.mov", as: .destination) != nil
                    && model.sourcePath == card,
                "only the exact staged path moves; a path inside it is still gated and releases nothing")
        require(model.releaseStaged([card, dest]), "a drop on the shelf unstages both rails")
        require(model.sourcePath == nil && model.destinationPaths.isEmpty,
                "the shelf drop cleared the source and the destination")
        require(model.sourceCandidatesSnapshot.contains { $0.path == card }
                    && model.destinationCandidatesSnapshot.contains { $0.path == dest },
                "both cards are back on the shelf")
        require(!model.releaseStaged([card]), "releasing an unstaged card changes nothing")
        // A card in a running transfer stays on its rail when dragged back
        // to the shelf, and the shelf can name it to say why.
        require(model.assign(card, as: .source), "stage the card a transfer will hold")
        let holding = Job(label: "A001", sourcePath: card, destinations: [],
                          sourceAssignmentID: UUID())
        holding.phase = .queued
        model.jobs = [holding]
        require(model.pathsHeldByRunningTransfer([card]) == [card],
                "the running transfer's card is reported as held")
        require(model.pathsHeldByRunningTransfer([dest]).isEmpty,
                "an idle card is not reported as held")
        require(!model.releaseStaged([card]) && model.sourcePath == card,
                "a held card keeps its role on a shelf drop")
        // The refusal names what the transfer does: it reads a source and
        // writes a destination.
        let writing = Job(label: "A001", sourcePath: card, destinations: [dest],
                          sourceAssignmentID: UUID())
        writing.phase = .queued
        model.jobs = [writing]
        let readReason = model.assignmentBlockedReason(card, as: .destination) ?? ""
        require(readReason.contains("being read") && !readReason.contains("written"),
                "a running source is refused as being read, got \(readReason)")
        require(model.assignmentBlockedReason(dest, as: .source)?.contains("being written") == true,
                "a running destination is refused as being written")
        model.jobs = []
        model.clearSource()
        require(model.stageDroppedSources([card, card2]) == .batch([card, card2]),
                "stage a batch for the role move")
        require(model.assignDroppedDestinations([card2]),
                "a pending batch card dropped on the destinations rail moves there")
        require(model.destinationPaths == [card2]
                    && !model.batchStagingModel.candidates.contains { $0.path == card2 }
                    && model.batchStagingModel.candidates.contains { $0.path == card },
                "the moved card left the batch and the other card stayed")
        model.unassignDestination(card2)
        model.batchStagingModel.cancelStaging()

        // 7. Two cards from one camera both mount as "NO NAME".
        let savedVolumes = model.volumes
        model.volumes = [
            Volume(path: "/Volumes/NO NAME", name: "NO NAME", isEjectable: true,
                   totalBytes: nil, freeBytes: nil),
            Volume(path: "/Volumes/NO NAME 1", name: "NO NAME", isEjectable: true,
                   totalBytes: nil, freeBytes: nil),
            Volume(path: "/Volumes/SHUTTLE", name: "SHUTTLE", isEjectable: true,
                   totalBytes: nil, freeBytes: nil),
        ]
        let first = model.endpointDisplayName("/Volumes/NO NAME")
        let second = model.endpointDisplayName("/Volumes/NO NAME 1")
        require(first != second, "same-named cards must read apart, got \(first) / \(second)")
        require(second == "NO NAME (NO NAME 1)", "the twin names its mount folder, got \(second)")
        require(model.endpointDisplayName("/Volumes/SHUTTLE") == "SHUTTLE",
                "a unique name stays plain")
        model.volumes = savedVolumes

        if model.engineConfigurationError == nil {
            try await checkReviewedJobs(model, card: card, other: card2, destination: dest)
        }
    }

    /// Inspect real temporary folders but stop at the queue. Compare the
    /// reviewed names, paths and retry choice against the actual invocation.
    @MainActor
    private static func checkReviewedJobs(_ model: AppModel, card: String, other: String,
                                          destination: String) async throws {
        let defaults = UserDefaults.standard
        let template = defaults.object(forKey: Pref.folderTemplate)
        let recheck = defaults.object(forKey: Pref.reverifyExisting)
        defaults.set("", forKey: Pref.folderTemplate)
        defaults.set(false, forKey: Pref.reverifyExisting)
        defer {
            defaults.set(template, forKey: Pref.folderTemplate)
            defaults.set(recheck, forKey: Pref.reverifyExisting)
        }
        model.pauseDispatch()
        let batch = model.batchStagingModel
        func settle(_ count: Int) async throws {
            for _ in 0..<300 where model.inspecting || batch.isInspecting {
                try await Task.sleep(nanoseconds: 50_000_000)
            }
            require(!model.inspecting && !batch.isInspecting && batch.readyCount == count,
                    "reviewed cards must be ready: \(batch.candidates.map(\.statusText))")
        }
        require(model.assignDroppedDestinations([destination]), "stage the test destination")
        model.stageDroppedSources([card])
        model.stageDroppedSources([other])
        try await settle(2)
        guard let first = model.promotedSource else { fatalError("missing promoted card") }
        batch.removeCandidate(id: first.id, appModel: model)
        require(model.sourcePath == nil, "a removed card must leave the bench")
        model.startOrExplain()
        require(model.queuedJobs.map(\.sourcePath) == [other], "Start queued the removed card")
        for job in model.queuedJobs { model.removeQueued(job: job) }

        let spaced = card + " "
        try FileManager.default.createDirectory(atPath: spaced, withIntermediateDirectories: true)
        try Data("other clip".utf8).write(to: URL(fileURLWithPath: spaced + "/different.mov"))
        model.stageDroppedSources([spaced])
        model.operatorEditedLabel("EARLIER")
        model.stageDroppedSources([other])
        try await settle(2)
        guard let row = model.promotedSource else { fatalError("the selected sibling was lost") }
        require(row.path == spaced && row.effectiveLabel == "EARLIER", "carry the typed name on promotion")
        batch.updateLabel(id: row.id, newLabel: "NEWER", appModel: model)
        model.startOrExplain()
        let edited = model.queuedJobs.first { $0.sourcePath == spaced }
        require(edited?.label == "NEWER" && edited?.launchPlanSnapshot?.args.contains(spaced) == true,
                "main Start must use the reviewed name and exact sibling path")
        for job in model.queuedJobs { model.removeQueued(job: job) }

        defaults.set("Original", forKey: Pref.folderTemplate)
        guard case .success(let plan) = model.buildPlan(src: card, rawRoots: [destination], cardLabel: "RETRY")
        else { fatalError("build the retry plan") }
        let previous = Job(label: "RETRY", sourcePath: card, destinations: plan.dests)
        previous.phase = .done
        previous.launchPlanSnapshot = model.journalPlan(plan)
        defaults.set("Current", forKey: Pref.folderTemplate)
        require(model.stageRetry(previous), "stage a retry: \(model.lastSetupError ?? "")")
        require(model.stageDroppedSources([other]) == .batch([other]), "keep the retry separate")
        require(model.stageDroppedSources([card]) == nil, "do not add a second copy of the retry")
        try await settle(1)
        require(model.stagedCardStartsBesideBatch, "the retry remains on the bench")
        model.startOrExplain()
        let retried = model.queuedJobs.first { $0.sourcePath == card }
        let added = model.queuedJobs.first { $0.sourcePath == other }
        require(retried?.destinations == plan.dests
                && retried?.launchPlanSnapshot?.args.contains("--reverify-existing") == true,
                "the retry must keep its original folders and recheck earlier copies")
        require(added?.destinations == [destination + "/Current"]
                && added?.launchPlanSnapshot?.args.contains("--reverify-existing") == false,
                "the added card must use current settings")
        for job in model.queuedJobs { model.removeQueued(job: job) }
        model.clearSource()
    }
}
