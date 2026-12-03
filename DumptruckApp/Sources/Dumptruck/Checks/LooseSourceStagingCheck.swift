import Foundation

/// Loose files as a source (2026-09-15): staging is a folder of clones on
/// the staging volume, flat, refusing collisions; the model routes a file
/// drop through it, plans it with --loose-files, and retires the set once
/// nothing refers to it.
enum LooseSourceStagingCheck {

    @inline(__always)
    static func require(_ condition: @autoclosure () -> Bool, _ message: String) {
        guard condition() else { fatalError(message) }
    }

    @MainActor
    static func run() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory
            .appendingPathComponent("dumptruck-loose-check-\(UUID().uuidString)")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let stagingRoot = root.appendingPathComponent("loose-sources", isDirectory: true)
        let savedRoot = LooseSourceStaging.root
        LooseSourceStaging.root = stagingRoot
        defer { LooseSourceStaging.root = savedRoot }

        let downloads = root.appendingPathComponent("Downloads").path
        let elsewhere = root.appendingPathComponent("Elsewhere").path
        try fm.createDirectory(atPath: downloads, withIntermediateDirectories: true)
        try fm.createDirectory(atPath: elsewhere, withIntermediateDirectories: true)
        func write(_ path: String, _ bytes: Int) throws {
            let data = Data((0..<bytes).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ 7) })
            try data.write(to: URL(fileURLWithPath: path))
        }
        func listing(_ path: String) -> [String] {
            (try? fm.contentsOfDirectory(atPath: path))?.sorted() ?? ["<unreadable>"]
        }
        let clipA = downloads + "/clip one.mov"
        let clipB = downloads + "/notes.txt"
        try write(clipA, 96 * 1024)
        try write(clipB, 512)
        let oldDate = Date(timeIntervalSince1970: 1_700_000_000)
        try fm.setAttributes([.modificationDate: oldDate], ofItemAtPath: clipA)

        // 1. Two files stage flat as clones with identical bytes and mtime.
        let set = try LooseSourceStaging.stage(files: [clipA, clipB])
        require(LooseSourceStaging.isStagedSet(set), "staged set must sit directly under the root")
        require(LooseSourceStaging.isLoosePath(set + "/clip one.mov"), "children are loose paths")
        require(!LooseSourceStaging.isLoosePath(downloads), "unrelated folders are not loose")
        require(fm.contentsEqual(atPath: clipA, andPath: set + "/clip one.mov"), "clone bytes must match")
        require(fm.contentsEqual(atPath: clipB, andPath: set + "/notes.txt"), "clone bytes must match")
        let clonedDate = (try? fm.attributesOfItem(atPath: set + "/clip one.mov"))?[.modificationDate] as? Date
        require(clonedDate.map { abs($0.timeIntervalSince(oldDate)) < 1 } == true,
                "clone must keep the original's modification time, got \(String(describing: clonedDate))")
        require(listing(set) == ["clip one.mov", "notes.txt"],
                "set holds exactly the dropped names, flat")
        // Originals untouched.
        require(fm.fileExists(atPath: clipA) && fm.fileExists(atPath: clipB), "originals stay put")
        // Named like any source: after the folder the files came from, not
        // "Loose <timestamp>" (tester feedback, 2026-11-03).
        require(LooseSourceStaging.suggestedLabel(for: set) == "Downloads",
                "a dropped set is named after its folder, got \(String(describing: LooseSourceStaging.suggestedLabel(for: set)))")
        require(LooseSourceStaging.suggestedLabel(for: downloads) == nil,
                "a folder that is not a staged set gets no picked-files name")

        // 2. Refusals create nothing.
        let before = listing(stagingRoot.path).count
        let clipA2 = elsewhere + "/CLIP ONE.MOV"
        try write(clipA2, 64)
        require((try? LooseSourceStaging.stage(files: [clipA, clipA2])) == nil,
                "a case-only name collision must be refused")
        require((try? LooseSourceStaging.stage(files: [clipA, downloads + "/missing.mov"])) == nil,
                "a missing file must be refused")
        require((try? LooseSourceStaging.stage(files: [clipA, elsewhere])) == nil,
                "a folder must be refused by the file stager")
        let link = elsewhere + "/link.mov"
        try fm.createSymbolicLink(atPath: link, withDestinationPath: clipA)
        require((try? LooseSourceStaging.stage(files: [link])) == nil, "a symlink must be refused")
        require((try? LooseSourceStaging.stage(files: [])) == nil, "an empty drop must be refused")
        require(listing(stagingRoot.path).count == before,
                "refused drops must leave nothing behind")

        // 3. remove() refuses anything that is not a staged set.
        require(!LooseSourceStaging.remove(downloads), "remove must refuse a folder outside the root")
        require(!LooseSourceStaging.remove(set + "/notes.txt"), "remove must refuse a file inside a set")
        require(!LooseSourceStaging.remove(stagingRoot.path), "remove must refuse the root itself")
        require(fm.fileExists(atPath: downloads) && fm.fileExists(atPath: set + "/notes.txt"),
                "refused removals must not delete")
        require(LooseSourceStaging.remove(set), "remove must delete a staged set")
        require(!fm.fileExists(atPath: set), "set is gone after remove")

        // 4. sweep() keeps live sets and young sets, removes stale ones.
        let stale = try LooseSourceStaging.stage(files: [clipB], now: Date(timeIntervalSinceNow: -100))
        let live = try LooseSourceStaging.stage(files: [clipB], now: Date(timeIntervalSinceNow: -200))
        let young = try LooseSourceStaging.stage(files: [clipB], now: Date(timeIntervalSinceNow: -300))
        let twoDaysAgo = Date(timeIntervalSinceNow: -2 * 86_400)
        try fm.setAttributes([.modificationDate: twoDaysAgo], ofItemAtPath: stale)
        try fm.setAttributes([.modificationDate: twoDaysAgo], ofItemAtPath: live)
        let removed = LooseSourceStaging.sweep(keeping: [live], olderThan: 86_400)
        require(removed == [stale], "sweep must remove only the stale, unreferenced set: \(removed)")
        require(fm.fileExists(atPath: live) && fm.fileExists(atPath: young), "kept and young sets survive")
        _ = LooseSourceStaging.remove(live)
        _ = LooseSourceStaging.remove(young)

        // 5. Model round trip: a file drop stages a set and assigns it.
        let journal = JobJournal(url: root.appendingPathComponent("jobs.json"), historyLimit: 10)
        let model = AppModel(journal: journal)
        let dropped = model.stageDroppedSources([clipA, clipB])
        guard case .assign(let assigned)? = dropped else {
            fatalError("file drop on an empty rail must assign a staged set, got \(String(describing: dropped))")
        }
        require(LooseSourceStaging.isStagedSet(assigned), "assigned path must be a staged set")
        require(model.sourcePath == assigned, "the set must be the staged source")
        require(model.lastSetupError == nil, "a clean file drop sets no error")

        // 6. Plans for a set carry --loose-files, and the journal accepts them.
        let dest = root.appendingPathComponent("DEST").path
        try fm.createDirectory(atPath: dest, withIntermediateDirectories: true)
        let engineRoot = root.appendingPathComponent("engine").path
        try fm.createDirectory(atPath: engineRoot + "/.venv/bin", withIntermediateDirectories: true)
        let plan = JournalLaunchPlan(
            src: assigned, rawRoots: [dest], destinations: [dest + "/SHOW/Raws"],
            args: ["-m", "dumptruck.cli", "offload", assigned, dest + "/SHOW/Raws",
                   "--label", "LOOSE", "--json", "--loose-files"],
            enginePython: engineRoot + "/.venv/bin/python", engineRoot: engineRoot,
            sourceVolumeUUID: "src", rootVolumeUUIDs: ["dst"],
            sourceFileID: "1:2", rootFileIDs: ["3:4"],
            mirroredFolder: "SHOW", organizationFolder: "Raws", cardLabel: "LOOSE")
        require(LaunchPlanValidation.isStructurallySafe(plan), "--loose-files must be a canonical flag")
        switch model.buildPlan(src: assigned, rawRoots: [dest], cardLabel: "LOOSE") {
        case .success(let built):
            require(built.args.contains("--loose-files"), "a staged set must plan with --loose-files: \(built.args)")
        case .failure(let err):
            fatalError("buildPlan for a staged set failed: \(err.message)")
        }
        switch model.buildPlan(src: downloads, rawRoots: [dest], cardLabel: "CARD") {
        case .success(let built):
            require(!built.args.contains("--loose-files"), "a folder source must never plan as loose: \(built.args)")
        case .failure(let err):
            fatalError("buildPlan for a folder failed: \(err.message)")
        }

        // 7. Mixed drop: folders pass through, files become one set in the
        //    first file's slot, and the whole thing batches.
        let mixed = model.stageDroppedSources([elsewhere, clipB, clipA])
        guard case .batch(let batched)? = mixed else {
            fatalError("mixed drop must batch, got \(String(describing: mixed))")
        }
        require(batched.count == 3 && batched[0] == assigned && batched[1] == elsewhere
                && LooseSourceStaging.isStagedSet(batched[2]),
                "mixed drop order must be staged card, folder, new set: \(batched)")
        require(listing(batched[2]) == ["clip one.mov", "notes.txt"],
                "the new set holds both files")
        let secondSet = batched[2]
        require(model.sourcePath == assigned, "promotion leaves the rail alone until the batch queues")

        // 8. Cancelling the sheet and clearing the rail retire unused sets;
        //    a set a job refers to stays.
        model.batchStagingModel.cancelStaging()
        model.batchStagingShown = false
        model.releaseLooseSourceIfUnused(secondSet)
        require(!fm.fileExists(atPath: secondSet), "an unreferenced set is removed on release")
        let job = Job(label: "LOOSE", sourcePath: assigned, destinations: [dest + "/SHOW/Raws"])
        job.phase = .failed
        model.jobs = [job]
        model.clearSource()
        require(model.sourcePath == nil, "rail cleared")
        require(fm.fileExists(atPath: assigned), "a set a job still refers to must survive clearSource")
        model.jobs = []
        model.releaseLooseSourceIfUnused(assigned)
        require(!fm.fileExists(atPath: assigned), "with no job left the set is removed")

        // 9. Files on another drive (a disk image here) stage as a selection
        //    set: a list, no clones, folders kept below the shared one.
        let drive = try mountScratchVolume(at: root.appendingPathComponent("Drive").path,
                                           image: root.appendingPathComponent("drive.dmg").path)
        defer { detachScratchVolume(drive) }
        try fm.createDirectory(atPath: drive + "/DCIM/A001", withIntermediateDirectories: true)
        try fm.createDirectory(atPath: drive + "/DCIM/B001", withIntermediateDirectories: true)
        let pickA = drive + "/DCIM/A001/clip.braw"
        let pickB = drive + "/DCIM/B001/clip.braw"
        try write(pickA, 4096)
        try write(pickB, 2048)
        try write(drive + "/DCIM/A001/unpicked.braw", 1024)
        let picked = try LooseSourceStaging.stage(files: [pickB, pickA])
        require(LooseSourceStaging.isSelectionSet(picked), "drive files must stage as a selection set")
        require(LooseSourceStaging.engineFlags(for: picked) == ["--selection"],
                "a selection set adds --selection")
        require(listing(picked) == [LooseSourceStaging.selectionFolder],
                "a selection set holds the list only, no clones: \(listing(picked))")
        let manifestData = try Data(contentsOf: URL(fileURLWithPath: picked + "/"
            + LooseSourceStaging.selectionFolder + "/" + LooseSourceStaging.selectionManifest))
        let manifest = try JSONSerialization.jsonObject(with: manifestData) as? [String: Any]
        require(manifest?["version"] as? Int == 1
                && manifest?["root"] as? String == drive + "/DCIM"
                && manifest?["files"] as? [String] == ["B001/clip.braw", "A001/clip.braw"],
                "manifest lists the picked files under their shared folder: \(String(describing: manifest))")
        require(fm.contentsEqual(atPath: pickA, andPath: pickA) && fm.fileExists(atPath: pickB),
                "originals stay put")
        require(LooseSourceStaging.suggestedLabel(for: picked) == "DCIM",
                "picked clips are named after their shared drive folder")
        // The set's own creation reaches FSEvents after a watcher arms; the
        // staged-source watcher must not call that a card change.
        final class Fired: @unchecked Sendable { var value = false }
        let fired = Fired()
        let fresh = try LooseSourceStaging.stage(files: [pickA, pickB])
        let watcher = SourceMutationMonitor(path: fresh, filter: .sourceJunk(root: fresh)) {
            fired.value = true
        }
        require(watcher != nil, "a selection set can be watched")
        Thread.sleep(forTimeInterval: 1.5)
        _ = watcher?.stop()
        require(!fired.value, "staging a selection set must not read as a card change")
        _ = LooseSourceStaging.remove(fresh)
        let single = try LooseSourceStaging.stage(files: [pickA])
        require((try? JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: single
            + "/.selection/manifest.json")))) .flatMap { $0 as? [String: Any] }?["root"] as? String
                == drive + "/DCIM/A001", "one picked file is listed under its own folder")
        require(LooseSourceStaging.suggestedLabel(for: single) == "A001",
                "one picked clip is named after its own folder")
        _ = LooseSourceStaging.remove(single)
        let beforeMixed = listing(stagingRoot.path).count
        do {
            _ = try LooseSourceStaging.stage(files: [pickA, clipA])
            fatalError("files on two volumes must be refused")
        } catch let refusal as LooseSourceStaging.Refusal {
            require(refusal.message.contains("more than one drive"), "mixed-drive refusal says why: \(refusal.message)")
        }
        require(listing(stagingRoot.path).count == beforeMixed, "a mixed-drive refusal leaves nothing behind")
        switch model.buildPlan(src: picked, rawRoots: [dest], cardLabel: "PICKED") {
        case .success(let built):
            require(built.args.contains("--loose-files") && built.args.contains("--selection"),
                    "a selection set plans with --loose-files --selection: \(built.args)")
            require(built.args[3] == picked, "the set stays the planned source: \(built.args)")
        case .failure(let err):
            fatalError("buildPlan for a selection set failed: \(err.message)")
        }
        let pickedPlan = JournalLaunchPlan(
            src: picked, rawRoots: [dest], destinations: [dest + "/SHOW/Raws"],
            args: ["-m", "dumptruck.cli", "offload", picked, dest + "/SHOW/Raws",
                   "--label", "PICKED", "--json", "--loose-files", "--selection"],
            enginePython: engineRoot + "/.venv/bin/python", engineRoot: engineRoot,
            sourceVolumeUUID: "src", rootVolumeUUIDs: ["dst"],
            sourceFileID: "1:2", rootFileIDs: ["3:4"],
            mirroredFolder: "SHOW", organizationFolder: "Raws", cardLabel: "PICKED")
        require(LaunchPlanValidation.isStructurallySafe(pickedPlan), "--selection must be a canonical flag")
        // A selection copying from the drive keeps the drive from a one-click
        // eject, though its path is the staging folder (Sol review S1).
        let driveVolume = Volume(path: drive, name: "DTPICK", isEjectable: true,
                                 totalBytes: nil, freeBytes: nil)
        let copying = Job(label: "PICKED", sourcePath: picked, destinations: [dest + "/SHOW/Raws"])
        copying.phase = .copying
        model.jobs = [copying]
        require(!model.canEject(driveVolume), "the drive a selection is copying from must not one-click eject")
        if case .transferRunning(_, let asSource)? = model.ejectHold(driveVolume) {
            require(asSource, "the hold names the drive as the source")
        } else {
            fatalError("the hold must say a transfer is running")
        }
        model.jobs = []

        // 10. Files picked from inside the staged card replace the card
        //     instead of batching beside it, which copied the whole card and
        //     then the picks again (beta tester, 2026-11-03).
        require(model.assign(drive + "/DCIM", as: .source), "the drive folder stages as a source")
        guard case .assign(let narrowedSet)? = model.stageDroppedSources([pickA]) else {
            fatalError("files picked inside the staged card must replace it")
        }
        require(model.sourcePath == narrowedSet && LooseSourceStaging.isSelectionSet(narrowedSet),
                "the picks are the staged source now")
        require(model.batchStagingModel.candidates.isEmpty, "no batch: the card is not copied twice")
        require(LooseSourceStaging.displayName(for: narrowedSet) == "Files picked from A001",
                "a pick is shown by where it came from, never by its staging folder: "
                + "\(String(describing: LooseSourceStaging.displayName(for: narrowedSet)))")
        require(model.endpointDisplayName(narrowedSet) == "Files picked from A001",
                "the rails use the same name")
        require(LooseSourceStaging.displayName(for: drive + "/DCIM") == nil,
                "a real folder keeps its own name")
        // Picking again from the same folder replaces the earlier pick.
        guard case .assign(let repicked)? = model.stageDroppedSources(
            [pickA, drive + "/DCIM/A001/unpicked.braw"]) else {
            fatalError("a second pick from the same folder must replace the first")
        }
        require(model.sourcePath == repicked && !fm.fileExists(atPath: narrowedSet),
                "the replaced pick is released")
        // Files from somewhere else are a second source, as before.
        guard case .batch(let beside)? = model.stageDroppedSources([pickB]) else {
            fatalError("files outside the staged pick must batch beside it")
        }
        require(beside.count == 2 && beside[0] == repicked, "staged pick first, new pick second: \(beside)")
        let besideSet = beside[1]
        model.batchStagingModel.cancelStaging()
        model.releaseLooseSourceIfUnused(besideSet)
        model.clearSource()
        require(!fm.fileExists(atPath: repicked) && !fm.fileExists(atPath: besideSet),
                "cleared picks are released")
        // The Batch Sources window: picks dropped there replace the card
        // they came from, and leave other cards alone (Sol review S2).
        model.stageBatchSources(paths: [drive + "/DCIM", elsewhere], openWindow: false)
        model.removeCandidatesNarrowed(byDropped: [pickA])
        require(model.batchStagingModel.candidates.map(\.path) == [elsewhere],
                "the card the picks came from leaves the batch: "
                + "\(model.batchStagingModel.candidates.map(\.path))")
        model.batchStagingModel.cancelStaging()
        // 10b. Choosing files from a staged source card's menu replaces that
        //      source directly, even when picking from a sibling folder on
        //      the card, and refuses files whose folder is already a
        //      destination without leaving an orphan staging folder behind.
        require(model.assign(drive + "/DCIM/A001", as: .source), "stage subfolder on drive")
        require(model.stagePickedSourceFiles([pickB], replacingCurrentSource: true),
                "picking files from the staged source card replaces it")
        guard let replacedSet = model.sourcePath, LooseSourceStaging.isSelectionSet(replacedSet) else {
            fatalError("replacing source pick must stage a selection set")
        }
        require(model.batchStagingModel.candidates.isEmpty,
                "replacing from the source card must not create a batch")
        require(model.stagePickedSourceFiles([pickA], replacingCurrentSource: true),
                "re-picking from another folder on the card replaces the previous pick")
        guard let secondReplacedSet = model.sourcePath, secondReplacedSet != replacedSet else {
            fatalError("re-picking must stage the new selection set")
        }
        require(!fm.fileExists(atPath: replacedSet), "replaced selection set must be cleaned up")
        require(model.batchStagingModel.candidates.isEmpty, "re-picking stays single")
        model.clearSource()
        require(!fm.fileExists(atPath: secondReplacedSet), "clearing releases the replaced pick")
        require(model.assign(drive + "/DCIM", as: .destination), "stage drive folder as destination")
        let countBeforeOverlap = listing(stagingRoot.path).count
        require(!model.stagePickedSourceFiles([pickA], replacingCurrentSource: true),
                "picking files inside a staged destination must be refused")
        require(model.lastSetupError != nil, "refused pick must explain why")
        require(model.sourcePath == nil, "refused pick must not stage a source")
        require(listing(stagingRoot.path).count == countBeforeOverlap,
                "refused pick must leave no staging folder behind")
        model.unassignDestination(drive + "/DCIM")
        // 11. {VolumeName} for a pick is the drive its files are on, or the
        //     folder they came from, never the staging folder (tester
        //     follow-up, 2026-11-03).
        require(LooseSourceStaging.templateVolumeName(for: drive + "/DCIM") == "DCIM",
                "a folder source keeps its own name")
        require(LooseSourceStaging.templateVolumeName(for: picked) == "DCIM",
                "picks off a folder that is not a mounted drive take that folder's name")
        let onCard = stagingRoot.appendingPathComponent("Picked 2099-01-01 00.00.00").path
        try fm.createDirectory(atPath: onCard + "/" + LooseSourceStaging.selectionFolder,
                               withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: ["version": 1, "root": "/Volumes/CARD_X/DCIM/A001",
                                                    "files": ["clip.mov"]])
            .write(to: URL(fileURLWithPath: onCard + "/" + LooseSourceStaging.selectionFolder
                           + "/" + LooseSourceStaging.selectionManifest))
        require(LooseSourceStaging.templateVolumeName(for: onCard) == "CARD_X",
                "picks off a card take the card's name: \(LooseSourceStaging.templateVolumeName(for: onCard))")
        let defaults = UserDefaults.standard
        let savedTemplate = defaults.object(forKey: Pref.folderTemplate)
        defaults.set("{VolumeName}", forKey: Pref.folderTemplate)
        switch model.buildPlan(src: onCard, rawRoots: [dest], cardLabel: "PICKED") {
        case .success(let built):
            require(built.dests.allSatisfy { $0.contains("/CARD_X") && !$0.contains("Picked ") },
                    "the planned folder is named for the card: \(built.dests)")
        case .failure(let err):
            fatalError("buildPlan with {VolumeName} failed: \(err.message)")
        }
        // 12. A taken name never stops single-card Start: the card gets the
        //     next free number instead (Joshua, 2026-11-09: files picked off
        //     B001 and C001 were refused because cards on record had carried
        //     those names). Only another card's footage in the folder moves
        //     the name; a remembered name, an empty folder, and files no card
        //     on record claims all leave it alone.
        do {
            defaults.set("Raws", forKey: Pref.folderTemplate)
            func named(_ base: String, _ registry: [CardFolderClaims.Record]) -> (plan: AppModel.LaunchPlan, label: String) {
                switch model.planUnderFreeName(src: picked, rawRoots: [dest], base: base, registry: registry) {
                case .success(let found): return found
                case .failure(let err): fatalError("planUnderFreeName(\(base)) failed: \(err.message)")
                }
            }
            let sameName = CardFolderClaims.Record(id: "other", label: "c001", destinations: [])
            let firstName = named("C001", [sameName])
            require(firstName.label == "C001" && firstName.plan.cardLabel == "C001",
                    "a name another card carried is free where that card has no footage: \(firstName.label)")
            let lane = firstName.plan.dests[0] + "/C001"
            try fm.createDirectory(atPath: lane, withIntermediateDirectories: true)
            try write(lane + "/.DS_Store", 16)
            require(named("C001", [sameName]).label == "C001", "an empty folder is free")
            try write(lane + "/clip.mov", 64)
            require(named("C001", []).label == "C001",
                    "files no card on record claims are a copy to resume, not a taken name")
            let writer = CardFolderClaims.Record(id: "other", label: "C001", destinations: [lane])
            let beside = named("C001", [writer])
            require(beside.label == "C001_2" && beside.plan.cardLabel == "C001_2",
                    "another card's footage in the folder moves this one to the next number: \(beside.label)")
            if let flag = beside.plan.args.firstIndex(of: "--label") {
                require(beside.plan.args[flag + 1] == "C001_2",
                        "the engine is launched with the name the card got: \(beside.plan.args)")
            } else {
                fatalError("the plan must carry --label: \(beside.plan.args)")
            }
            require(named("C001", [sameName]).label == "C001_2",
                    "an unclaimed folder with files belongs to the card on record with that name")
            let lane2 = beside.plan.dests[0] + "/C001_2"
            try fm.createDirectory(atPath: lane2, withIntermediateDirectories: true)
            try write(lane2 + "/clip.mov", 64)
            let third = CardFolderClaims.Record(id: "third", label: "C001_2", destinations: [lane2])
            require(named("C001", [writer, third]).label == "C001_3", "numbering skips every taken folder")
            require(!CardFolderClaims.isTaken(lane: lane, label: "C001", datasetID: "other", registry: [writer]),
                    "a card's own folder is a continuation, never taken")
            require(CardFolderClaims.isTaken(lane: lane, label: "C001", datasetID: "mine", registry: [writer]),
                    "the same folder is taken for any other card")
            let writing = Job(label: "LIVE", sourcePath: elsewhere, destinations: [firstName.plan.dests[0]])
            writing.phase = .copying
            model.jobs = [writing]
            require(named("LIVE", []).label == "LIVE_2",
                    "a folder another transfer in this window is writing counts as taken")
            // K309: a lane inside a busy card folder is refused, since no
            // number fixes it; a busy card inside the lane takes the name.
            let planned = firstName.plan.dests[0] as NSString
            let outer = Job(label: planned.lastPathComponent, sourcePath: elsewhere,
                            destinations: [planned.deletingLastPathComponent])
            outer.phase = .copying
            model.jobs = [outer]
            switch model.planUnderFreeName(src: picked, rawRoots: [dest], base: "B001", registry: []) {
            case .success(let found):
                fatalError("a lane inside a busy card folder must be refused, got \(found.label)")
            case .failure(let err):
                require(err.message.contains("inside \(planned.lastPathComponent)'s card folder"),
                        "the refusal names the busy card: \(err.message)")
            }
            let inner = Job(label: "A001", sourcePath: elsewhere,
                            destinations: [firstName.plan.dests[0] + "/DAY1"])
            inner.phase = .copying
            model.jobs = [inner]
            require(named("DAY1", []).label == "DAY1_2",
                    "a busy card inside the lane moves this card to the next number")
            model.jobs = []
        }
        if let savedTemplate { defaults.set(savedTemplate, forKey: Pref.folderTemplate) }
        else { defaults.removeObject(forKey: Pref.folderTemplate) }
        require(LooseSourceStaging.remove(onCard), "the test set removes")
        require(LooseSourceStaging.remove(picked), "a selection set removes like any set")
        require(fm.fileExists(atPath: pickA) && fm.fileExists(atPath: pickB),
                "removing a selection set never touches the drive")
        model.terminateAllEngines()
    }

    /// A small APFS disk image mounted at `mountPoint`, standing in for a
    /// camera drive: a second volume the staging root cannot clone from.
    private static func mountScratchVolume(at mountPoint: String, image: String) throws -> String {
        try FileManager.default.createDirectory(atPath: mountPoint, withIntermediateDirectories: true)
        try hdiutil(["create", "-quiet", "-size", "8m", "-fs", "APFS", "-volname", "DTPICK", image])
        try hdiutil(["attach", "-quiet", "-nobrowse", "-mountpoint", mountPoint, image])
        return URL(fileURLWithPath: mountPoint).standardizedFileURL.path
    }

    private static func detachScratchVolume(_ mountPoint: String) {
        try? hdiutil(["detach", "-quiet", "-force", mountPoint])
    }

    private static func hdiutil(_ args: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
        process.arguments = args
        try process.run()
        process.waitUntilExit()
        require(process.terminationStatus == 0, "hdiutil \(args.first ?? "") failed")
    }
}
