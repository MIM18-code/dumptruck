import CoreServices
import Foundation
import SwiftUI

/// Regression checks for the Codex desktop QA of 2026-09-15.
/// DT-QA-01: the model republishes only on a real preference change.
/// DT-QA-02: a bad card name is refused at the field and can never poison
///           the journal; correcting it recovers without a relaunch.
/// DT-QA-04: a later verification is attached to the job it checked,
///           revokes SAFE TO WIPE on damage, persists, and restores.
/// Round 3 (2026-09-15 evening):
/// R3-01: current wipe authority is withdrawn when a destination the SAFE
///        verdict rests on unmounts or a copied file under it changes.
/// R3-05: external drives offer an eject control even when Cocoa does not
///        call them "ejectable".
enum DesktopQACheck {

    @inline(__always)
    static func require(_ condition: @autoclosure () -> Bool, _ message: String) {
        guard condition() else { fatalError(message) }
    }

    /// The Text Size setting changed nothing on macOS until 0.8.3.
    @MainActor
    private static func checkTextSizes() {
        func height(_ font: TypeFont, _ scale: TextScale) -> CGFloat {
            NSHostingView(rootView: Text("A001 verified").typeFont(font)
                .environment(\.textFactor, scale.factor)).fittingSize.height
        }
        for font in [TypeFont.caption, .body, .title2, Typo.safety, Typo.evidence, Typo.readout] {
            let sizes = TextScale.allCases.map { height(font, $0) }
            require(sizes[0] < sizes[1] && sizes[1] < sizes[2], "larger text sizes must draw larger: \(sizes)")
        }
        let plain = NSHostingView(rootView: Text("A001 verified").font(.caption)).fittingSize
        let ours = NSHostingView(rootView: Text("A001 verified").typeFont(.caption)).fittingSize
        require(plain == ours, "the default size must stay the system's own: \(plain) \(ours)")
    }

    @MainActor
    private static func checkArcadeControls() {
        // Visit the whole board from every possible first card, both ways.
        // These walks include both directions of all 120 final pairs.
        for start in 0..<16 {
            for direction in [-1, 1] {
                var visited = Set<Int>()
                var cursor = start
                for _ in 0..<4 {
                    for _ in 0..<4 {
                        visited.insert(cursor)
                        cursor = ChecksumPairsView.nextSquare(from: cursor, dx: direction, dy: 0, count: 16)
                    }
                    cursor = ChecksumPairsView.nextSquare(from: cursor, dx: 0, dy: direction, count: 16)
                }
                require(visited == Set(0..<16) && cursor == start,
                        "arrows must reach every final pair from square \(start)")
            }
        }
        require(GravelDropView.result(score: 9, catches: 8) == "9 points, 8 clips"
                && GravelDropView.result(score: 9, catches: 8, separator: ", ") == "9 points, 8 clips"
                && GravelDropView.result(score: 1, catches: 1) == "1 point, 1 clip",
                "bonus points must not inflate Gravel Drop catch counts or speech")

        // At both the longest permitted frame and the normal tick, a tap
        // needs enough time above the pothole to cross its full width.
        for fps in [20, 60] {
            let dt = 1 / CGFloat(fps)
            var lift: CGFloat = 0
            var velocity = ConvoyTuning.minJumpVelocity
            var clearance: CGFloat = 0
            for _ in 0..<fps {
                (lift, velocity) = ConvoyTuning.jumpStep(lift: lift, velocity: velocity, dt: dt)
                if lift >= 16 { clearance += dt }
            }
            let span = 54 + 2 * ConvoyTuning.hitHalfWidth
            require(clearance * ConvoyTuning.baseSpeed >= span,
                    "a short hop must clear a pothole at opening speed at \(fps) fps")
        }
    }

    struct Timeout: Error {}

    final class CallbackCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        func increment() { lock.lock(); count += 1; lock.unlock() }
        var value: Int { lock.lock(); defer { lock.unlock() }; return count }
    }

    static func withTimeout<T: Sendable>(_ seconds: Double,
                                         _ operation: @escaping @Sendable () async throws -> T) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { try await operation() }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                throw Timeout()
            }
            let first = try await group.next()!
            group.cancelAll()
            return first
        }
    }

    /// A settled card, failed included, can be dismissed; a running one
    /// cannot; a later alarm brings a dismissed card back (beta tester,
    /// 2026-11-03: a stopped transfer had no way off the screen).
    @MainActor
    static func dismissalRule() {
        let failed = Job(label: "STOPPED", sourcePath: "/Volumes/CARD", destinations: ["/Volumes/D/X"])
        failed.phase = .failed
        failed.stopRequested = true
        let key = JobDismissal.alarmKey(failed)
        require(JobDismissal.isHidden(failed, dismissedAs: key), "a dismissed failed card hides")
        require(!JobDismissal.isHidden(failed, dismissedAs: nil), "an undismissed card shows")
        // As recordLaterVerification files damage: on the job and by lane.
        let later = LaterVerification(
            date: Date(), folder: "/Volumes/D/X", passed: 0, failed: 1, missing: 0,
            new: 0, unverifiable: 0, chainProblems: 0)
        failed.laterVerification = later
        failed.custodyFailures["/Volumes/D/X"] = later
        require(!JobDismissal.isHidden(failed, dismissedAs: key),
                "a damage finding after the dismissal brings the card back")
        // A stop the operator chose reads as a stop, and Clear Finished may
        // take it; a stop on top of a damaged file stays a failure.
        let stopped = Job(label: "STOP2", sourcePath: "/Volumes/CARD", destinations: ["/Volumes/D/X"])
        stopped.phase = .failed
        stopped.stopRequested = true
        require(stopped.verdict == .failed, "a stop is still FAILED for every safety decision")
        require(stopped.stoppedByOperator, "a plain stop reads as stopped")
        require(stopped.currentCustodyEcho == "stopped, keep the card", "the rail says stopped")
        require(LiveJobClearing.isClearable(stopped), "Clear Finished takes a stopped card")
        let crashed = Job(label: "FAIL", sourcePath: "/Volumes/CARD", destinations: ["/Volumes/D/X"])
        crashed.phase = .failed
        require(!crashed.stoppedByOperator && !LiveJobClearing.isClearable(crashed),
                "a real failure is not a stop and stays on screen")
        let fast = Job(label: "FAST", sourcePath: "/Volumes/CARD", destinations: ["/Volumes/D/X"])
        fast.phase = .done
        require(fast.verdict == .unverified && LiveJobClearing.isClearable(fast),
                "a clean Fast-mode copy clears with the rest")
        require(fileCount(1) == "1 file" && fileCount(3) == "3 files", "file counts read right at one")
        // Expected text is built with the same API so the check holds in any locale.
        require(fileCount(60001) == "\(60001.formatted()) files", "large file counts are grouped")
        // Damage on a second destination after the dismissal is a new alarm.
        let damaged = Job(label: "DMG", sourcePath: "/Volumes/CARD",
                          destinations: ["/Volumes/A/X", "/Volumes/B/X"])
        damaged.phase = .failed
        func finding(_ folder: String, _ t: Double) -> LaterVerification {
            LaterVerification(date: Date(timeIntervalSince1970: t), folder: folder, passed: 0,
                              failed: 1, missing: 0, new: 0, unverifiable: 0, chainProblems: 0)
        }
        damaged.custodyFailures["/Volumes/A/X"] = finding("/Volumes/A/X", 1)
        let damagedKey = JobDismissal.alarmKey(damaged)
        require(JobDismissal.isHidden(damaged, dismissedAs: damagedKey), "dismissed with A damaged")
        damaged.custodyFailures["/Volumes/B/X"] = finding("/Volumes/B/X", 2)
        require(!JobDismissal.isHidden(damaged, dismissedAs: damagedKey),
                "damage on B after the dismissal brings the card back")
        let running = Job(label: "RUN", sourcePath: "/Volumes/CARD", destinations: ["/Volumes/D/X"])
        running.phase = .copying
        require(!JobDismissal.isHidden(running, dismissedAs: JobDismissal.alarmKey(running)),
                "a running card never hides")
    }

    @MainActor
    static func verdictPresentation() {
        let folders = ["/tmp/BackupOne/Raws", "/tmp/BackupTwo/Raws", "/tmp/Other"]
        require(StartSummary.folderName(folders[0], among: folders) == "BackupOne/Raws"
                && StartSummary.folderName(folders[1], among: folders) == "BackupTwo/Raws"
                && StartSummary.folderName(folders[2], among: folders) == "Other",
                "only colliding names should gain a parent folder")
        let nested = ["/tmp/A/Project/Raws", "/tmp/B/Project/Raws"]
        require(StartSummary.folderName(nested[0], among: nested) == "A/Project/Raws",
                "shared project names need another parent")
        let job = Job(label: "A", sourcePath: "/tmp/Card/DCIM", destinations: Array(folders.prefix(2)))
        job.phase = .done
        job.fullyVerified = true
        job.wipeBlockers = ["selected folder: this run copied a folder, not a whole card"]
        job.copiesOnSourceDisk = 2
        require(JobHeaderBand.backupSummary(for: job) == "2 folders, 0 independent backups"
                && JobHeaderBand.keepCardNote(for: job) == "Keep the card. Both folders are on the source disk.",
                "two folders on the source disk should not promise an independent backup")
        job.copiesOnSourceDisk = 0
        require(JobHeaderBand.keepCardNote(for: job)?.contains("source disk") == false,
                "zero independent backups alone cannot prove source-disk overlap")
        job.physicalDevices = 2
        require(VerdictBadge(job: job, liveClearanceNote: nil).line == "FOLDER VERIFIED · KEEP CARD"
                && !ReceiptVisibility.isAlarm(job), "a folder copy must be clear about its scope")
        job.filesCopied = 12
        job.filesSkipped = 53
        job.trustedPrior = 53
        require(JobHeaderBand.checkedFilesLine(for: job) == "12 files checked this run. 53 earlier files skipped.",
                "a top-up must not say earlier copies were read")
        job.markRestoredFromJournal()
        let ids = ReceiptVisibility.decode(ReceiptVisibility.encode([ReceiptVisibility.dismissalID(job)]))
        require(ReceiptVisibility.isCleared(job, ids: ids), "a receipt dismissal round-trips")
        job.custodyFailures[folders[0]] = LaterVerification(
            date: Date(), folder: folders[0], passed: 0, failed: 1, missing: 0, new: 0,
            unverifiable: 0, chainProblems: 0)
        require(ReceiptVisibility.isAlarm(job) && !ReceiptVisibility.isCleared(job, ids: ids),
                "new damage on an earlier receipt must show in Focus on Jobs and the arcade")

        let quiet = (0..<5).map { index -> Job in
            let other = Job(label: "Q\(index)", sourcePath: "/tmp/Q\(index)", destinations: folders)
            other.phase = .done
            other.fullyVerified = true
            other.markRestoredFromJournal()
            return other
        }
        let earlier = quiet + [job]
        require(ReceiptVisibility.visible(earlier, focusJobs: true).map(\.id) == [job.id]
                && ReceiptVisibility.visible(earlier, focusJobs: false).map(\.id)
                    == quiet.prefix(3).map(\.id) + [job.id],
                "damage stays visible even behind five more recent receipts")
        let safe = Job(label: "SAFE", sourcePath: "/tmp/SAFE", destinations: folders)
        safe.phase = .done
        safe.fullyVerified = true
        safe.safeToWipe = true
        safe.markRestoredFromJournal()
        require(ReceiptVisibility.visible([safe] + quiet.prefix(2) + [job], focusJobs: false, working: true)
                    .map(\.id) == quiet.prefix(2).map(\.id) + [job.id],
                "a running transfer folds cleared cards away, never a card to keep")
        safe.destinationCheckPending = true
        require(ReceiptVisibility.visible([safe], focusJobs: false, working: true).count == 1,
                "a receipt still being checked says KEEP CARD, so it stays")
        let warnings = (0..<200).map { index -> Job in
            let receipt = Job(label: "R\(index)", sourcePath: "/tmp/R\(index)", destinations: folders)
            receipt.phase = .done
            receipt.markRestoredFromJournal()
            return receipt
        }
        for focus in [true, false] {
            require(ReceiptVisibility.visible(warnings, focusJobs: focus).map(\.id) == warnings.map(\.id),
                    "scrolling must keep every unverified receipt in order")
        }

        let card = Job(label: "B", sourcePath: "/Volumes/B", destinations: folders)
        card.phase = .done
        card.fullyVerified = true
        card.safeToWipe = true
        card.destinationCheckPending = true
        require(VerdictBadge(job: card, liveClearanceNote: VerdictBadge.checkingLine).line == "CHECKING · KEEP CARD"
                && !LiveJobClearing.isClearable(card), "a pending check must not show SAFE or clear as finished")
        card.destinationCheckPending = false
        require(VerdictBadge(job: card, liveClearanceNote: nil).line == Job.Verdict.safeToWipe.displayLine,
                "a successful current check should grant the SAFE badge")
        require(VerdictBadge(job: card, liveClearanceNote: "Card changed.").line == VerdictBadge.attentionLine,
                "a stale card must not keep the SAFE badge")
        card.markRestoredFromJournal()
        require(VerdictBadge(job: card, liveClearanceNote: nil).line == "VERIFIED AT OFFLOAD"
                && VerdictBadge(job: card, liveClearanceNote: nil, datedHistory: true).line == card.verdictLine,
                "the historical result belongs in dated History")
    }

    @MainActor
    static func run() async throws {
        dismissalRule()
        verdictPresentation()
        let fm = FileManager.default
        let root = fm.temporaryDirectory
            .appendingPathComponent("dumptruck-desktop-qa-check-\(UUID().uuidString)")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        // Make the source before the other checks. These fixtures are not a
        // transfer; their creation must settle before minting its SAFE session.
        let r3Root = (root.path as NSString).resolvingSymlinksInPath  // FSEvents wants real paths
        let r3Source = r3Root + "/R3_CARD"
        let r3DestA = r3Root + "/R3_DEST_A"
        let r3DestB = r3Root + "/R3_DEST_B"
        for p in [r3Source, r3DestA + "/R3_SAFE", r3DestB + "/R3_SAFE"] {
            try fm.createDirectory(atPath: p, withIntermediateDirectories: true)
        }
        try Data("clip".utf8).write(to: URL(fileURLWithPath: r3Source + "/clip.mov"))
        for d in [r3DestA, r3DestB] {
            try Data("clip".utf8).write(to: URL(fileURLWithPath: d + "/R3_SAFE/clip.mov"))
        }

        // Engine xxHash64 vectors, including every tail boundary and multiple reads.
        let vectors: [(Int, UInt64)] = [
            (0, 0xef46db3751d8e999),
            (1, 0xe934a84adb052768),
            (4, 0xffced8604453cc1e),
            (7, 0x14cc643f630c72d2),
            (8, 0x884a173614b81b8d),
            (15, 0xa948f5f0f6abac2d),
            (16, 0x44b6ef2fb84169f7),
            (31, 0xc346d2b59b4d8ee1),
            (32, 0xcbf59c5116ff32b4),
            (33, 0x0c535d1acafb8ead),
            (63, 0xe26aa9e2a95f8e4f),
            (64, 0xf7c67301db6713f0),
            (65, 0xc31eb63b2ae4465b),
            (4097, 0xba236f554636de5b),
            (1048613, 0x4ceb0aec2321345e)
        ]
        for (length, expected) in vectors {
            let bytes = (0..<length).map { UInt8($0 % 251) }
            for chunkSize in [1, 7, 32, 1024 * 1024] {
                var hash = DestinationXXH64()
                for start in stride(from: 0, to: length, by: chunkSize) {
                    hash.update(bytes[start..<min(start + chunkSize, length)])
                }
                require(hash.value == expected, "xxHash64 disagrees with engine at length \(length), chunk \(chunkSize)")
            }
        }
        let directJudge = DestinationChangeJudge(root: r3DestA + "/R3_SAFE",
            expectedHashes: ["clip.mov": vectors.first(where: { $0.0 == 4 })!.1])
        directJudge.capture()
        require(!directJudge.isReady, "a baseline with the wrong engine checksum must fail closed")
        // A file saved beside an older one of the same name is watched where
        // it was saved. Checked at its card path, the watch compared the new
        // hash with the older file and withdrew a good SAFE verdict (Codex
        // review of PR 18).
        let besideRoot = r3Root + "/BESIDE/CARD"
        try FileManager.default.createDirectory(atPath: besideRoot, withIntermediateDirectories: true)
        let olderBytes = (0..<4097).map { UInt8($0 % 251) }
        let newerBytes = (0..<1048613).map { UInt8($0 % 251) }
        try Data(olderBytes).write(to: URL(fileURLWithPath: besideRoot + "/clip.mov"))
        try Data(newerBytes).write(to: URL(fileURLWithPath: besideRoot + "/clip_2.mov"))
        let besideJob = Job(label: "CARD", sourcePath: r3Root + "/BESIDE/SRC", destinations: [r3Root + "/BESIDE"])
        require(AppModel.apply(event: [
            "event": "file_done", "path": "clip.mov", "bytes": 1048613, "outcome": "verified",
            "xxh64": "4ceb0aec2321345e", "status": [besideRoot: "verified"],
            "saved_as": [besideRoot: "clip_2.mov"],
        ], to: besideJob), "a file_done with saved_as is a valid event")
        require(besideJob.expectedHashes(forRoot: besideRoot) == ["clip_2.mov": 0x4ceb0aec2321345e],
                "the hash is expected at the saved-as name: \(besideJob.expectedHashes(forRoot: besideRoot))")
        require(besideJob.expectedHashes(forRoot: r3Root + "/OTHER") == ["clip.mov": 0x4ceb0aec2321345e],
                "a destination that holds the file at its card path keeps that path")
        let besideJudge = DestinationChangeJudge(
            root: besideRoot, expectedHashes: besideJob.expectedHashes(forRoot: besideRoot))
        besideJudge.capture()
        require(besideJudge.isReady, "the baseline holds with the older file still at the card path")
        let cardPathJudge = DestinationChangeJudge(root: besideRoot, expectedHashes: besideJob.verifiedFileHashes)
        cardPathJudge.capture()
        require(!cardPathJudge.isReady, "checked at the card path the same folder fails, which was the bug")
        // The engine's post-commit identity replaces the third full read of
        // every copy (Joshua, 2026-11-17). An unreadable file proves the
        // fast path never opens it; a timestamp-restored rewrite still moves
        // ctime and falls back to hashing, which catches it.
        let newerPath = besideRoot + "/clip_2.mov"
        require(chmod(newerPath, 0) == 0, "fixture chmod")
        guard let recorded = DestinationFileIdentity.current(at: newerPath) else {
            require(false, "identity of a regular file"); return
        }
        let identityJob = Job(label: "CARD", sourcePath: r3Root + "/BESIDE/SRC", destinations: [r3Root + "/BESIDE"])
        let identityFields: [String: Any] = [
            "dev": NSNumber(value: recorded.dev), "ino": NSNumber(value: recorded.ino),
            "size": NSNumber(value: recorded.size), "mtime_ns": NSNumber(value: recorded.mtimeNs),
            "ctime_ns": NSNumber(value: recorded.ctimeNs)]
        require(AppModel.apply(event: [
            "event": "file_done", "path": "clip.mov", "bytes": 1048613, "outcome": "verified",
            "xxh64": "4ceb0aec2321345e", "status": [besideRoot: "verified"],
            "saved_as": [besideRoot: "clip_2.mov"], "identity": [besideRoot: identityFields],
        ], to: identityJob), "a file_done with identity is a valid event")
        require(identityJob.expectedIdentities(forRoot: besideRoot) == ["clip_2.mov": recorded],
                "the identity is expected at the saved-as name")
        let identityJudge = DestinationChangeJudge(
            root: besideRoot, expectedHashes: identityJob.expectedHashes(forRoot: besideRoot),
            expectedIdentities: identityJob.expectedIdentities(forRoot: besideRoot))
        identityJudge.capture()
        require(identityJudge.isReady, "a matching engine identity must stand in for re-reading the copy")
        if getuid() != 0 {
            let noIdentityJudge = DestinationChangeJudge(
                root: besideRoot, expectedHashes: identityJob.expectedHashes(forRoot: besideRoot))
            noIdentityJudge.capture()
            require(!noIdentityJudge.isReady, "without an identity the unreadable copy is read and fails closed")
        }
        require(chmod(newerPath, 0o644) == 0, "fixture chmod restore")
        // The report phase counts clips so a long report does not look hung;
        // the same event outside that phase changes nothing.
        let reportJob = Job(label: "CARD", sourcePath: r3Root + "/RPT/SRC", destinations: [r3Root + "/RPT"])
        reportJob.phase = .reports
        require(AppModel.apply(event: ["event": "media_analyzed", "path": "A.mov", "n": 3, "of": 10],
                               to: reportJob), "media_analyzed is a valid event")
        require(reportJob.reportDone == 3 && reportJob.reportTotal == 10 && reportJob.currentFile == "A.mov",
                "media_analyzed sets the report count: \(reportJob.reportDone)/\(reportJob.reportTotal)")
        let copyingJob = Job(label: "CARD", sourcePath: r3Root + "/RPT/SRC", destinations: [r3Root + "/RPT"])
        copyingJob.phase = .copying
        copyingJob.currentFile = "B.mov"
        _ = AppModel.apply(event: ["event": "media_analyzed", "path": "A.mov", "n": 3, "of": 10], to: copyingJob)
        require(copyingJob.reportDone == 0 && copyingJob.reportTotal == 0 && copyingJob.currentFile == "B.mov",
                "media_analyzed outside the report phase must change nothing")
        guard let beforeTamper = DestinationFileIdentity.current(at: newerPath) else {
            require(false, "identity before tamper"); return
        }
        var tampered = newerBytes
        tampered[0] ^= 0xFF
        try Data(tampered).write(to: URL(fileURLWithPath: newerPath))
        var times = [timespec(tv_sec: Int(beforeTamper.mtimeNs / 1_000_000_000),
                              tv_nsec: Int(beforeTamper.mtimeNs % 1_000_000_000)),
                     timespec(tv_sec: Int(beforeTamper.mtimeNs / 1_000_000_000),
                              tv_nsec: Int(beforeTamper.mtimeNs % 1_000_000_000))]
        require(utimensat(AT_FDCWD, newerPath, &times, 0) == 0, "fixture utimensat")
        let tamperJudge = DestinationChangeJudge(
            root: besideRoot, expectedHashes: identityJob.expectedHashes(forRoot: besideRoot),
            expectedIdentities: ["clip_2.mov": beforeTamper])
        tamperJudge.capture()
        require(!tamperJudge.isReady, "a rewrite with its mtime put back must not pass on identity")
        try Data(newerBytes).write(to: URL(fileURLWithPath: newerPath))
        let missingJudge = DestinationChangeJudge(root: r3Root + "/missing", expectedHashes: ["x": 1])
        missingJudge.capture()
        require(!missingJudge.isReady && missingJudge.provesChange(r3Root + "/missing"),
                "a missing baseline must fail closed")
        let sourceCallbacks = CallbackCounter()
        let sourceBox = SourceMutationCallbackBox(filter: nil, judge: nil,
            settled: {}, handler: { sourceCallbacks.increment() })
        sourceBox.receiveEvent(paths: ["/fixture/clip"], forced: false)
        sourceBox.receiveEvent(paths: ["/fixture/clip"], forced: false)
        require(sourceCallbacks.value == 2, "source monitors must keep reporting after a new verification")
        // Browsing a card in Finder is not a change to the card (Joshua,
        // 2026-09-28): the source filter drops exactly the engine's junk
        // and metadata-only events, and nothing else.
        let cardRoot = "/Volumes/NO NAME"
        let sourceJunkFilter = MutationEventFilter.sourceJunk(root: cardRoot)
        let browseCallbacks = CallbackCounter()
        let browseBox = SourceMutationCallbackBox(filter: sourceJunkFilter, judge: nil,
            settled: {}, handler: { browseCallbacks.increment() })
        browseBox.receiveEvent(paths: [cardRoot + "/.DS_Store",
                                       cardRoot + "/PRIVATE/M4ROOT/CLIP/._C0001.MP4",
                                       cardRoot + "/.Spotlight-V100/Store-V2/x",
                                       cardRoot + "/.fseventsd/0001"],
                               forced: false, eventMetadataOnly: [false, false, false, false])
        require(browseCallbacks.value == 0, "Finder litter on a card is not a change")
        browseBox.receiveEvent(paths: [cardRoot + "/.DS_Store", cardRoot + "/PRIVATE/M4ROOT/CLIP/C0001.MP4"],
                               forced: false, eventMetadataOnly: [false, true])
        require(browseCallbacks.value == 0, "a last-opened tag on a clip is not a change")
        browseBox.receiveEvent(paths: [cardRoot + "/.DS_Store", cardRoot + "/PRIVATE/M4ROOT/CLIP/C0001.MP4"],
                               forced: false, eventMetadataOnly: [false, false])
        require(browseCallbacks.value == 1, "a content event on a clip still fires, even beside litter")
        browseBox.receiveEvent(paths: [cardRoot + "/DCIM/NEW.MP4"], forced: false,
                               eventMetadataOnly: [false])
        require(browseCallbacks.value == 2, "a new file on the card still fires")
        browseBox.receiveEvent(paths: [cardRoot + "/.DS_Store"], forced: true,
                               eventMetadataOnly: [false])
        require(browseCallbacks.value == 3, "an unknown change set bypasses the source filter")
        browseBox.receiveEvent(paths: ["/Volumes/OTHER/.DS_Store"], forced: false,
                               eventMetadataOnly: [false])
        require(browseCallbacks.value == 4, "a path the filter cannot place under the card fails closed")
        browseBox.receiveEvent(paths: [cardRoot + "/PRIVATE/M4ROOT/CLIP/C0001.MP4"], forced: false)
        require(browseCallbacks.value == 5, "without per-event flags nothing is assumed metadata-only")
        // A freshly mounted card gets a late Mount notice at its own root
        // (Joshua, 2026-11-19, A001). That one is dropped; a Mount below the
        // root, a Mount with another unknown-change flag, and an Unmount of
        // the root all stay.
        let mountFlag = FSEventStreamEventFlags(kFSEventStreamEventFlagMount)
        let roots = SourceMutationMonitor.watchedRoots(for: cardRoot + "/")
        require(roots.contains(cardRoot), "watched roots carry no trailing slash")
        let isDirFlag = FSEventStreamEventFlags(kFSEventStreamEventFlagItemIsDir)
        require(SourceMutationMonitor.droppingOwnMount(
                    paths: [cardRoot, cardRoot], flags: [mountFlag, mountFlag | isDirFlag],
                    watchedRoots: roots, rootIsSameVolume: { _ in true }).isEmpty,
                "the card's own late Mount notice is not a change")
        require(SourceMutationMonitor.droppingOwnMount(
                    paths: [cardRoot + "/"], flags: [mountFlag], watchedRoots: roots,
                    rootIsSameVolume: { _ in true }).isEmpty,
                "the own-mount match ignores a trailing slash")
        require(SourceMutationMonitor.droppingOwnMount(
                    paths: [cardRoot], flags: [mountFlag], watchedRoots: roots,
                    rootIsSameVolume: { _ in false }).count == 1,
                "a Mount at the root over a different volume still fires")
        let keptMounts = SourceMutationMonitor.droppingOwnMount(
            paths: [cardRoot + "/NESTED", cardRoot, cardRoot, cardRoot, cardRoot + "/CLIP.MP4"],
            flags: [mountFlag,
                    mountFlag | FSEventStreamEventFlags(kFSEventStreamEventFlagMustScanSubDirs),
                    mountFlag | FSEventStreamEventFlags(kFSEventStreamEventFlagItemRenamed),
                    FSEventStreamEventFlags(kFSEventStreamEventFlagUnmount),
                    FSEventStreamEventFlags(kFSEventStreamEventFlagItemModified)],
            watchedRoots: roots, rootIsSameVolume: { _ in true })
        require(keptMounts.count == 5,
                "a nested Mount, a Mount with any other flag, an Unmount and a write all stay")
        require(!sourceJunkFilter.isIgnorable(cardRoot + "/DS_Store_notes.txt")
                && !sourceJunkFilter.isIgnorable(cardRoot + "/CLIP/.hidden_but_real.MP4"),
                "only the engine's junk names are ignorable")
        let forcedBox = SourceMutationCallbackBox(filter: .destinationJunk, judge: nil,
                                                  settled: {}, handler: {})
        forcedBox.receiveEvent(paths: [r3DestA + "/R3_SAFE/.DS_Store"], forced: true)
        require(forcedBox.hasSeenMutation, "unknown change sets bypass the junk filter")
        // A failed run's lock and partial are not footage, so the app's
        // naming agrees with the engine (Joshua, 2026-11-19, A001 retry).
        let staleLane = root.appendingPathComponent("STALE/A001")
        try fm.createDirectory(at: staleLane, withIntermediateDirectories: true)
        try Data().write(to: staleLane.appendingPathComponent(".dumptruck-job.lock"))
        try Data("x".utf8).write(to: staleLane.appendingPathComponent("C001.mov.dumptruck-partial-1-2"))
        require(!CardFolderClaims.holdsFiles(staleLane.path), "a failed run's lock and partial are not footage")
        try Data("x".utf8).write(to: staleLane.appendingPathComponent("C001.mov"))
        require(CardFolderClaims.holdsFiles(staleLane.path), "a real clip beside them is footage")
        let hiddenParent = root.appendingPathComponent(".TemporaryItems/selected-lane")
        try fm.createDirectory(at: hiddenParent, withIntermediateDirectories: true)
        let hiddenClip = hiddenParent.appendingPathComponent("clip.mov")
        try Data("clip".utf8).write(to: hiddenClip)
        let hiddenJudge = DestinationChangeJudge(root: hiddenParent.path,
            expectedHashes: ["clip.mov": 401716075516235880])
        hiddenJudge.capture()
        require(hiddenJudge.isReady, "fixture under a junk-named ancestor is checked")
        let hiddenBox = SourceMutationCallbackBox(filter: .destinationJunk, judge: hiddenJudge,
                                                  settled: {}, handler: {})
        try Data("damage".utf8).write(to: hiddenClip)
        hiddenBox.receiveEvent(paths: [hiddenClip.path], forced: false)
        require(hiddenBox.hasSeenMutation, "a junk-named ancestor cannot hide changes inside the selected lane")
        // K306: a batch card's post-terminal watcher is armed before the job
        // watcher stops, so a clip landing after that stop is still seen,
        // and a quiet card leaves the handoff watcher ready to install.
        let handoffCard = root.appendingPathComponent("HANDOFF_CARD").path
        try fm.createDirectory(atPath: handoffCard, withIntermediateDirectories: true)
        try await Task.sleep(nanoseconds: 500_000_000)
        let jobWatcher = SourceMutationMonitor(path: handoffCard, filter: .sourceJunk(root: handoffCard)) {}
        let handoffWatcher = SourceMutationMonitor(path: handoffCard, filter: .sourceJunk(root: handoffCard)) {}
        require(jobWatcher != nil && handoffWatcher != nil, "both handoff watchers arm")
        require(jobWatcher?.stop() == false, "the job watcher saw nothing")
        try await Task.sleep(nanoseconds: 600_000_000)
        require(handoffWatcher?.isReady == true, "a quiet card leaves the handoff watcher ready")
        try Data("late".utf8).write(to: URL(fileURLWithPath: handoffCard + "/C0008.MOV"))
        try await Task.sleep(nanoseconds: 600_000_000)
        handoffWatcher?.flush()
        require(handoffWatcher?.isReady == false,
                "a clip added after the job watcher stopped is seen by the handoff watcher")
        _ = handoffWatcher?.stop()
        // A DIT locking verified copies with chmod changes no bytes.
        let lockedLane = root.appendingPathComponent("LOCKED/lane")
        try fm.createDirectory(at: lockedLane, withIntermediateDirectories: true)
        let lockedClip = lockedLane.appendingPathComponent("clip.mov")
        try Data("clip".utf8).write(to: lockedClip)
        let lockedJudge = DestinationChangeJudge(root: lockedLane.path,
            expectedHashes: ["clip.mov": 401716075516235880])
        lockedJudge.capture()
        require(lockedJudge.isReady, "locked-copy fixture is checked")
        require(chmod(lockedClip.path, 0o444) == 0, "setup: chmod clip read-only")
        require(!lockedJudge.provesChange(lockedClip.path, metadataOnly: true)
                && !lockedJudge.provesChange(lockedClip.path),
                "making a verified copy read-only withdrew it as a change")
        var lockedStat = stat()
        require(lstat(lockedClip.path, &lockedStat) == 0, "setup: stat locked clip")
        require(chmod(lockedClip.path, 0o644) == 0, "setup: unlock clip")
        try Data("CLIP".utf8).write(to: lockedClip)
        var lockedTimes = [lockedStat.st_atimespec, lockedStat.st_mtimespec]
        require(utimensat(AT_FDCWD, lockedClip.path, &lockedTimes, 0) == 0, "setup: restore mtime")
        require(lockedJudge.provesChange(lockedClip.path),
                "new bytes behind the old size and time were not caught")
        // The live FSEvents cases further down only wait a fixed time before
        // asserting nothing happened, so a late event passes them anyway.
        // These drive the destination judge directly, with no waiting.
        let judgeLane = root.appendingPathComponent("JUDGE_LANE")
        try fm.createDirectory(at: judgeLane, withIntermediateDirectories: true)
        let judgeClip = judgeLane.appendingPathComponent("clip.mov").path
        try Data("clip".utf8).write(to: URL(fileURLWithPath: judgeClip))
        let laneJudge = DestinationChangeJudge(root: judgeLane.path,
            expectedHashes: ["clip.mov": 401716075516235880])
        laneJudge.capture()
        require(laneJudge.isReady, "fixture: lane judge captured its baseline")
        let laneLitter = judgeLane.appendingPathComponent(".DS_Store").path
        try Data("finder".utf8).write(to: URL(fileURLWithPath: laneLitter))
        require(!laneJudge.provesChange(laneLitter), "Finder litter in a lane is not a proven change")
        let laneStamp = Data("2026".utf8)
        let laneXattr = laneStamp.withUnsafeBytes { raw in
            setxattr(judgeClip, "com.apple.lastuseddate#PS", raw.baseAddress, raw.count, 0, 0)
        }
        require(laneXattr == 0, "fixture: lane xattr written")
        require(!laneJudge.provesChange(judgeClip, metadataOnly: true),
                "a metadata-only xattr on a copied clip is not a proven change")
        let laneBox = SourceMutationCallbackBox(filter: .destinationJunk, judge: laneJudge,
                                                settled: {}, handler: {})
        laneBox.receiveEvent(paths: [laneLitter], forced: false)
        laneBox.receiveEvent(paths: [judgeClip], forced: false, metadataOnly: true)
        require(!laneBox.hasSeenMutation, "litter and an xattr in a lane withdrew authority")
        // Positive control: the judge does not answer no to everything.
        let laneNew = judgeLane.appendingPathComponent("new.mov").path
        try Data("new".utf8).write(to: URL(fileURLWithPath: laneNew))
        require(laneJudge.provesChange(laneNew), "a new file in the lane is a change")
        laneBox.receiveEvent(paths: [laneNew], forced: false)
        require(laneBox.hasSeenMutation, "a new file in the lane did not withdraw authority")
        let journalURL = root.appendingPathComponent("jobs.json")
        let model = AppModel(journal: JobJournal(url: journalURL, historyLimit: 10))

        // ---- DT-QA-01: equal-value writes do not republish; real changes do.
        let defaults = UserDefaults.standard
        let savedTemplate = defaults.object(forKey: Pref.folderTemplate)
        let savedHUD = defaults.object(forKey: Pref.menuBarHUD)
        defer {
            defaults.set(savedTemplate, forKey: Pref.folderTemplate)
            defaults.set(savedHUD, forKey: Pref.menuBarHUD)
            // Written below only to prove an unread key does not republish.
            defaults.removeObject(forKey: "railWidth.sources.qa")
        }
        _ = model.preferencesDidChange()   // absorb whatever init left behind
        let hud = defaults.bool(forKey: Pref.menuBarHUD)
        defaults.set(hud, forKey: Pref.menuBarHUD)   // what MenuBarExtra does every scene update
        require(!model.preferencesDidChange(), "an equal-value write must not republish")
        defaults.set("railWidth-\(UUID().uuidString)", forKey: "railWidth.sources.qa")
        require(!model.preferencesDidChange(), "a key the model never reads must not republish")
        defaults.set("{Project}/QA-\(UUID().uuidString)", forKey: Pref.folderTemplate)
        require(model.preferencesDidChange(), "a real preference change must republish")
        require(!model.preferencesDidChange(), "and only once per change")
        let fp1 = AppModel.preferenceFingerprint()
        require(fp1 == AppModel.preferenceFingerprint(), "the fingerprint is stable between writes")

        // ---- DT-QA-02: the card-name rules, at the gate and in the journal.
        for bad in ["../escape", "a/b", "a\\b", "a:b", ".", "..", "", "  ", "ASCMHL", "x\u{07}y"] {
            require(CardLabelRules.validate(bad) != nil, "label \(bad.debugDescription) must be refused")
        }
        for good in ["CARD_A", "A001", "Stage Shows B", "Loose 2026-09-15 14.02.31", "reel-01.v2"] {
            require(CardLabelRules.validate(good) == nil, "label \(good.debugDescription) must be accepted")
        }
        let source = root.appendingPathComponent("CARD").path
        let dest = root.appendingPathComponent("DEST").path
        try fm.createDirectory(atPath: source, withIntermediateDirectories: true)
        try fm.createDirectory(atPath: dest, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: URL(fileURLWithPath: source + "/clip.mov"))
        require(model.assign(source, as: .source), "stage the source")
        model.inspectionError = nil
        // Start now waits out the card read ("Reading card…", 2026-09-28);
        // this block checks the label gate, which sits after it.
        model.inspecting = false
        require(model.assignDroppedDestinations([dest]), "stage the destination")
        model.label = "../escape"
        let reason = model.startBlockedReason
        require(reason?.contains("can't contain") == true,
                "the Start gate must name the bad label, got \(String(describing: reason))")
        require(!model.canStart, "Start must be disabled")
        model.start()
        require(model.jobs.isEmpty, "a refused label must not create a job")
        require(model.journalError == nil, "a refused label must not touch the journal")
        // Even if the field gate were bypassed, the record itself is refused
        // before insertion (the shape rule the journal enforces).
        let escaped = Job(label: "../escape", sourcePath: source, destinations: [dest + "/x"])
        require(!JobJournal.recordShapeIsValid(JobJournalRecord(job: escaped, plan: nil)),
                "a path-escaping label is not a valid record")
        model.label = "card_alpha"
        let after = model.startBlockedReason
        require(after.map { !$0.contains("Card name") && !$0.contains("journal")
                            && !$0.localizedCaseInsensitiveContains("job history") } ?? true,
                "correcting the name must clear the label and journal reasons, got \(String(describing: after))")
        require(model.journalError == nil, "journal still healthy after correction")
        // A stray space passes the gate, which trims, so the job must get
        // the trimmed name too, never a second folder "A001 ".
        model.label = "A001 "
        model.pauseDispatch()   // the job queues; no engine runs here
        model.start()
        let trimmedArgs = model.jobs.first?.launchPlanSnapshot?.args ?? []
        require(model.jobs.first?.label == "A001" && model.label == "A001"
                    && model.jobs.first?.launchPlanSnapshot?.cardLabel == "A001"
                    && trimmedArgs.firstIndex(of: "--label").map { trimmedArgs[$0 + 1] == "A001" } == true,
                "the job and the engine get the trimmed name: \(String(describing: model.jobs.first?.label)) \(trimmedArgs)")
        if let started = model.jobs.first, started.phase == .queued { model.removeQueued(job: started) }
        model.resumeDispatch()
        model.clearSource()

        let savedReverify = defaults.object(forKey: Pref.reverifyExisting)
        defer { defaults.set(savedReverify, forKey: Pref.reverifyExisting) }
        defaults.set(false, forKey: Pref.reverifyExisting)
        guard case .success(let retryPlan) = model.buildPlan(src: source, rawRoots: [dest], cardLabel: "RETRY") else {
            fatalError("retry fixture plan failed")
        }
        for path in retryPlan.dests { try fm.createDirectory(atPath: path, withIntermediateDirectories: true) }
        let retryJob = Job(label: "RETRY", sourcePath: source, destinations: retryPlan.dests)
        retryJob.phase = .done
        retryJob.launchPlanSnapshot = model.journalPlan(retryPlan)
        defaults.set(true, forKey: Pref.reverifyExisting)
        // A refused Retry says why on the card that was clicked
        // (Joshua, 2026-11-19: the button looked like it did nothing).
        // The incident: another job still writing the same drive.
        let busy = Job(label: "BUSY", sourcePath: root.appendingPathComponent("OTHER").path,
                       destinations: retryPlan.dests)
        busy.phase = .copying
        model.jobs.append(busy)
        require(!model.stageRetry(retryJob), "a retry onto a drive another job is writing is refused")
        let busyRefusal = model.retryRefusals[retryJob.id] ?? ""
        require(busyRefusal.hasPrefix("BUSY is still using") && busyRefusal.contains("Try again when"),
                "the card names the busy job: \(busyRefusal)")
        model.dismissRetryRefusal(retryJob.id)
        require(model.retryRefusals[retryJob.id] == nil, "the card's refusal can be dismissed")
        require(!model.stageRetry(retryJob), "still refused while the other job runs")
        model.jobs.removeAll { $0.id == busy.id }
        require(model.stageRetry(retryJob), "retry fixture must stage")
        require(model.retryRefusals[retryJob.id] == nil, "a staged retry clears the card's earlier refusal")
        // A report on an ejected drive is not a dead button: the click uses
        // the copy that exists, or says on the card which drive to connect.
        let localReport = r3Root + "/R3_local_report.html"
        try Data("<html></html>".utf8).write(to: URL(fileURLWithPath: localReport))
        let goneReport = "/Volumes/DT_GONE_\(UUID().uuidString.prefix(8))/Reports/R3_report.html"
        var opened: String?
        require(model.withExistingEvidence(retryJob.id, [goneReport, localReport]) { opened = $0 }
                    && opened == localReport && model.evidenceNotes[retryJob.id] == nil,
                "the report click skipped the copy on this Mac: \(opened ?? "nil")")
        opened = nil
        require(!model.withExistingEvidence(retryJob.id, [goneReport]) { opened = $0 } && opened == nil,
                "a missing report still ran the action")
        let goneDrive = endpointName(goneReport)
        require(model.evidenceNotes[retryJob.id] == "Report not found. Connect \(goneDrive) and try again.",
                "the card did not name the drive to connect: \(model.evidenceNotes[retryJob.id] ?? "nil")")
        model.dismissEvidenceNote(retryJob.id)
        require(model.evidenceNotes[retryJob.id] == nil, "the report message can be dismissed")
        require(model.retryUsesCurrentSettings, "retry should default to visible current settings")
        let currentRetry = model.currentEnginePlanForRetry(retryPlan)
        require(currentRetry?.args.contains("--reverify-existing") == true,
                "enabled reread must survive Retry")
        require(currentRetry?.dests == retryPlan.dests, "retry settings must not retarget the folders")
        require(currentRetry?.rootFileIDs == retryPlan.rootFileIDs
            && currentRetry?.srcFileID == retryPlan.srcFileID, "retry settings must preserve identity pins")
        require(model.retrySettingsSummary.contains("existing copies re-read"), "retry must describe its effective settings")
        // A retry re-reads what is already there even with the preference
        // off, so it can end SAFE (Joshua, 2026-11-19: B001's retry trusted
        // the surviving copy and stopped at VERIFIED).
        defaults.set(false, forKey: Pref.reverifyExisting)
        require(model.currentEnginePlanForRetry(retryPlan)?.args.contains("--reverify-existing") == true,
                "a current-settings retry re-reads existing copies even with the preference off")
        require(model.retrySettingsSummary.contains("existing copies re-read"),
                "the retry summary says existing copies are re-read")
        model.retryUsesCurrentSettings = false
        require(model.currentEnginePlanForRetry(retryPlan)?.args.contains("--reverify-existing") == false,
                "explicit saved-settings choice must preserve original flags")
        require(model.retrySettingsSummary.contains("existing copies trusted"), "saved trust must be disclosed")
        // Starting the retry uses it up: the bench must stop saying "Retry
        // staged", or a second Start would run the same retry again.
        model.pauseDispatch()   // the job queues; no engine runs here
        model.inspecting = false   // the card read is not what this checks
        let jobsBeforeRetry = model.jobs.count
        model.start()
        require(model.jobs.count == jobsBeforeRetry + 1 && model.jobs.first?.label == "RETRY",
                "the staged retry starts: \(String(describing: model.startBlockedReason))")
        require(model.stagedRetryLabel == nil, "a started retry is no longer staged")
        if let started = model.jobs.first, started.phase == .queued {
            model.removeQueued(job: started)
        } else {
            require(false, "the paused retry queues")
        }
        model.resumeDispatch()
        model.clearSource()
        // K006: an edit the retry no longer matches clears it on the bench
        // with a note; typing the same name keeps it.
        require(model.stageRetry(retryJob), "the retry stages again")
        model.operatorEditedLabel("RETRY")
        require(model.stagedRetryLabel == "RETRY" && model.retryClearedNote == nil,
                "the same name keeps the staged retry")
        model.operatorEditedLabel("OTHER")
        require(model.stagedRetryLabel == nil
                    && model.retryClearedNote?.contains("the card name changed") == true,
                "a new name clears the retry and says so: \(model.retryClearedNote ?? "nil")")
        model.clearSource()
        require(model.retryClearedNote == nil, "clearing the bench clears the note")

        // ---- DT-QA-04: a later verification lands on the job and the ledger.
        let lane = dest + "/SHOW/Raws/CARD_B"
        let good = Job(label: "CARD_B", sourcePath: source, destinations: [dest + "/SHOW/Raws", dest + "/SECOND"])
        good.phase = .done
        good.fullyVerified = true
        good.safeToWipe = true
        good.physicalDevices = 2
        good.laneRoots = [lane, dest + "/SECOND/CARD_B"]
        let other = Job(label: "CARD_C", sourcePath: source, destinations: [dest + "/SHOW/Raws"])
        other.phase = .done
        other.fullyVerified = true
        other.safeToWipe = true
        other.physicalDevices = 2
        other.laneRoots = [dest + "/SHOW/Raws/CARD_C"]
        model.jobs = [good, other]
        func summary(failed: [String], missing: [String], new: [String]) -> ExistingVerificationSummary {
            ExistingVerificationSummary(
                passed: 64, failed: failed, missing: missing, new: new,
                unverifiable: [], chainProblems: [], seconds: 1, protocolVersion: 3,
                fNocache: true, reportPaths: [], custodyPaths: [])
        }
        let when = Date(timeIntervalSince1970: 1_800_000_000)
        model.recordLaterVerification(folder: lane + "/", summary: summary(failed: ["hello.txt"], missing: ["tiny_000.txt"], new: ["extra.bin", "extra2.bin"]), date: when)
        require(good.laterVerification?.failed == 1 && good.laterVerification?.missing == 1
                && good.laterVerification?.new == 2, "the damaged summary lands on the job that wrote the lane")
        require(!good.safeToWipe, "damage revokes SAFE TO WIPE")
        require(good.verdict == .verifiedKeepCard, "the offload verdict itself stays what the offload proved")
        require(good.wipeBlockers.contains(where: { $0.hasPrefix("a later verification found damage") }),
                "the blocker names the later check: \(good.wipeBlockers)")
        require(good.laterVerification?.line.contains("1 failed, 1 missing, 2 new") == true,
                "the line reads the counts: \(good.laterVerification?.line ?? "")")
        require(other.laterVerification == nil && other.safeToWipe, "an unrelated job is untouched")
        model.recordLaterVerification(folder: other.laneRoots[0], summary: summary(failed: [], missing: [], new: []), date: when)
        require(other.laterVerification?.isClean == true && other.safeToWipe, "a clean later check keeps the verdict")
        // Persisted: the ledger on disk carries both results (a second
        // AppModel cannot take the instance lock in-process, so read the
        // document the way a relaunch would decode it).
        require(model.journalError == nil, "recording a later verification must persist cleanly")
        guard case .loaded(let document) = JobJournal(url: journalURL, historyLimit: 10).load() else {
            fatalError("the journal must load after a later verification was recorded")
        }
        let restored = document.records.first(where: { $0.label == "CARD_B" })
        require(restored?.laterVerification?.failed == 1 && restored?.safeToWipe == false,
                "the later verification and the revoked wipe are in the ledger")
        require(document.records.first(where: { $0.label == "CARD_C" })?.laterVerification?.isClean == true,
                "the clean later check is in the ledger too")
        require(good.currentCustodyEcho == "damaged copy found, keep the card",
                "current rail must not call damaged custody verified")
        require(restored?.custodyFailures?[lane]?.failed == 1, "damage map must persist")
        let secondLane = dest + "/SECOND/CARD_B"
        // A badly damaged lane arrives with a shortened list; the card keeps the true total.
        model.recordLaterVerification(folder: secondLane, summary: ExistingVerificationSummary(
            passed: 0, failed: [], missing: ["a"], new: [], unverifiable: [], chainProblems: [],
            seconds: 1, missingCount: 30000))
        require(good.custodyFailures[secondLane]?.missing == 30000,
                "the card recorded the shortened list instead of the true missing total")
        model.recordLaterVerification(folder: secondLane, summary: summary(failed: ["x"], missing: [], new: []))
        require(good.custodyFailures.count == 2, "a second damaged lane must not erase the first")
        for (passed, cold) in [(0, true), (64, false)] {
            model.recordLaterVerification(folder: secondLane, summary: ExistingVerificationSummary(
                passed: passed, failed: [], missing: [], new: [], unverifiable: [], chainProblems: [],
                seconds: 1, fNocache: cold))
            require(good.custodyFailures.count == 2 && good.laterVerification?.failed == 1,
                    "an empty or cached recheck must not retire a damage warning")
        }
        model.recordLaterVerification(folder: secondLane, summary: summary(failed: [], missing: [], new: []))
        require(good.custodyFailures.count == 1 && good.custodyFailure(for: lane) != nil,
                "a clean unrelated lane must not clear known damage")
        // A journal from 0.6.6 or earlier carries the old blocker wording;
        // a clean re-check must clear it as well as the new one.
        good.wipeBlockers.append("a previous custody check found damage; run Verify Existing Custody before wiping")
        good.wipeBlockers.append("a previous check found damage in a copy; run Verify Old Copies before clearing")
        model.recordLaterVerification(folder: lane, summary: summary(failed: [], missing: [], new: []))
        require(!good.hasCustodyFailure, "a successful custody reread may retire the damage warning")
        require(!good.wipeBlockers.contains { $0.hasPrefix("a previous custody check found damage")
                    || $0.hasPrefix("a previous check found damage in a copy") },
                "a clean re-check must clear both old and new damage blockers")
        require(!good.wipeBlockers.contains { $0.hasPrefix("a later verification found damage") },
                "a clean custody reread must remove the obsolete damage warning")
        require(!good.safeToWipe, "clearing damage must not revive old wipe authority")
        // Checking the destination's parent folder (a Raws holding many
        // cards) matches no job and leaves the journal writable.
        model.recordLaterVerification(folder: dest + "/SHOW/Raws",
                                      summary: summary(failed: [], missing: ["a"], new: []))
        require(!good.hasCustodyFailure && model.journalError == nil,
                "a check on a destination's parent folder landed on a job or broke the journal")
        // The same card folder in other capitals is the same folder.
        try FileManager.default.createDirectory(atPath: lane, withIntermediateDirectories: true)
        if !LaunchPlanValidation.isCaseSensitive(dest) {
            let otherCase = dest + "/show/raws/card_b"
            model.recordLaterVerification(folder: otherCase, summary: summary(failed: ["y"], missing: [], new: []))
            require(good.custodyFailure(for: lane) != nil && good.custodyFailures[otherCase] == nil
                        && model.journalError == nil,
                    "a check spelled in other capitals did not land under the job's own lane")
            model.recordLaterVerification(folder: lane, summary: summary(failed: [], missing: [], new: []))
        }

        // ---- R2-01: the real inspector settles every time, cancelled or not.
        //      Twelve back-to-back runs against the checkout's engine, every
        //      other one cancelled mid-flight, each bounded by a timeout. The
        //      old reader-thread waitUntilExit() parked forever with no child.
        let engineRoot = EngineRootResolver.resolve()
        let enginePython = engineRoot + "/.venv/bin/python"
        if fm.isExecutableFile(atPath: enginePython) {
            let card = root.appendingPathComponent("INSPECT_CARD").path
            try fm.createDirectory(atPath: card, withIntermediateDirectories: true)
            try Data(repeating: 7, count: 4096).write(to: URL(fileURLWithPath: card + "/A001.mov"))
            let inspector = StandardBatchSourceInspector(enginePython: enginePython, engineRoot: engineRoot)
            let pin = FileIdentityPin(deviceId: 1, fileId: 1, volumeUUID: nil)
            for round in 0..<12 {
                let task = Task { try await inspector.inspect(sourcePath: card, pin: pin) }
                if round % 2 == 1 {
                    try await Task.sleep(nanoseconds: UInt64(20_000_000 * (round % 3 + 1)))
                    task.cancel()
                }
                do {
                    let result = try await withTimeout(30) { try await task.value }
                    require(result.metadata.fileCount == 1, "inspection reads the one file (round \(round))")
                } catch is Timeout {
                    fatalError("inspector never settled in round \(round) (cancelled: \(round % 2 == 1))")
                } catch let error as BatchSourceStagingError {
                    require(round % 2 == 1 && error == .cancelled,
                            "an uncancelled inspection must succeed, got \(error) in round \(round)")
                }
            }
        } else {
            print("DesktopQACheck: no engine python at \(enginePython); R2-01 live-inspector loop skipped")
        }

        // ---- R2-02 + R2-03: batch labels and lane previews.
        let staging = BatchSourceStagingModel()
        let batchCard = root.appendingPathComponent("BATCH_CARD").path
        try fm.createDirectory(atPath: batchCard, withIntermediateDirectories: true)
        let attrs = try fm.attributesOfItem(atPath: batchCard)
        let candidate = BatchSourceCandidate(path: batchCard)
        candidate.identityPin = FileIdentityPin(
            deviceId: (attrs[.systemNumber] as? NSNumber)?.uint64Value ?? 0,
            fileId: (attrs[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0,
            volumeUUID: (try? URL(fileURLWithPath: batchCard)
                .resourceValues(forKeys: [.volumeUUIDStringKey]))?.volumeUUIDString)
        candidate.inspection = CardInspection(format: "generic", formatName: "Generic data", reelName: "",
                                              suggestedLabel: "BATCH_CARD", known: false, mounts: 0,
                                              files: 1, bytes: 1, previousDestinations: [])
        // Before preflight seeds the field, the suggestion stands in.
        require(candidate.effectiveLabel == "", "an un-seeded field with an inspection is empty, not the suggestion")
        candidate.customLabel = "R2_BATCH_ONE"
        staging.candidates = [candidate]
        let batchDest = root.appendingPathComponent("BATCH_DEST").path
        try fm.createDirectory(atPath: batchDest, withIntermediateDirectories: true)
        model.unassignDestination(dest)   // only the batch destination from here on
        require(model.assignDroppedDestinations([batchDest]), "stage the batch destination")
        let savedProject = defaults.object(forKey: Pref.projectName)
        defaults.set("{Project}/Raws", forKey: Pref.folderTemplate)
        defaults.set("QA_PROJECT", forKey: Pref.projectName)
        defer { defaults.set(savedProject, forKey: Pref.projectName) }
        staging.revalidateAll(appModel: model)
        require(candidate.status == .ready, "a good label and a free lane are ready: \(candidate.status)")
        require(candidate.projectedLanes == [batchDest + "/QA_PROJECT/Raws/R2_BATCH_ONE"],
                "the preview must be the lane the launch writes, template included: \(candidate.projectedLanes)")
        require(BatchSourceStagingModel.laneBase(
                    root: batchDest, label: "X", volumeName: "V", cameraFormat: "?", reel: "",
                    mirroredFolder: "", template: "", project: "") == batchDest,
                "no template means root/label, as before")
        // The taken-folder check looks at the same rendered path. It used to
        // refuse a typed label whose folder existed at all; owner's rule,
        // 2026-11-09: an empty folder is free, and a folder holding another
        // card's footage numbers the typed name instead of refusing it.
        let renderedLane = batchDest + "/QA_PROJECT/Raws/R2_BATCH_ONE"
        try fm.createDirectory(atPath: renderedLane, withIntermediateDirectories: true)
        staging.revalidateAll(appModel: model)
        require(candidate.status == .ready && candidate.effectiveLabel == "R2_BATCH_ONE"
                    && candidate.projectedLanes == [renderedLane] && candidate.renameNote == nil,
                "an empty existing rendered lane keeps the name: \(candidate.status) \(candidate.effectiveLabel)")
        try Data([1]).write(to: URL(fileURLWithPath: renderedLane + "/C0001.MP4"))
        staging.cardRegistry = { [CardFolderClaims.Record(
            id: "someone-else", label: "OTHER", destinations: [renderedLane])] }
        staging.revalidateAll(appModel: model)
        require(candidate.status == .ready && candidate.effectiveLabel == "R2_BATCH_ONE_2",
                "a typed name whose rendered lane holds another card's footage is numbered: "
                    + "\(candidate.status) \(candidate.effectiveLabel)")
        require(candidate.customLabel == "R2_BATCH_ONE", "the field keeps what was typed")
        require(candidate.projectedLanes == [batchDest + "/QA_PROJECT/Raws/R2_BATCH_ONE_2"],
                "the numbered lane is the rendered one: \(candidate.projectedLanes)")
        require(candidate.renameNote == BatchLabelAllocator.renameNote(
                    from: "R2_BATCH_ONE", to: "R2_BATCH_ONE_2",
                    reason: .folderTaken(lanePath: renderedLane)),
                "the note says where the card is going: \(candidate.renameNote ?? "nil")")
        staging.cardRegistry = { [] }
        try fm.removeItem(atPath: batchDest + "/QA_PROJECT")
        // A cleared label is an error, not a silent fallback to the suggestion.
        for cleared in ["", "   "] {
            candidate.customLabel = cleared
            staging.revalidateAll(appModel: model)
            require(candidate.status == .refused("Card name cannot be empty."),
                    "a cleared batch label is refused: \(candidate.status)")
            require(candidate.projectedLanes.isEmpty, "no lane is previewed for an empty label")
        }
        candidate.customLabel = "R2_BATCH_ONE"
        staging.revalidateAll(appModel: model)
        require(candidate.status == .ready, "restoring the label recovers")
        // K309: a lane inside a busy card folder is refused (no number fixes
        // it); a busy card folder inside the lane moves it to the next number.
        let outerBusy = Job(label: "Raws", sourcePath: root.appendingPathComponent("OUTER").path,
                            destinations: [batchDest + "/QA_PROJECT"])
        outerBusy.phase = .copying
        model.jobs.append(outerBusy)
        staging.revalidateAll(appModel: model)
        if case .refused(let reason) = candidate.status {
            require(reason.contains("inside Raws's card folder"), "the refusal names the busy card: \(reason)")
        } else {
            require(false, "a lane inside a busy card folder is refused: \(candidate.status)")
        }
        model.jobs.removeAll { $0.id == outerBusy.id }
        let innerBusy = Job(label: "A001", sourcePath: root.appendingPathComponent("INNER").path,
                            destinations: [batchDest + "/QA_PROJECT/Raws/R2_BATCH_ONE"])
        innerBusy.phase = .copying
        model.jobs.append(innerBusy)
        staging.revalidateAll(appModel: model)
        require(candidate.status == .ready && candidate.effectiveLabel == "R2_BATCH_ONE_2",
                "a busy card inside the lane numbers this one: \(candidate.status) \(candidate.effectiveLabel)")
        model.jobs.removeAll { $0.id == innerBusy.id }
        staging.revalidateAll(appModel: model)
        require(candidate.status == .ready && candidate.effectiveLabel == "R2_BATCH_ONE",
                "the name comes back once the busy card is gone")

        // Batch and single-card Start agree on the folder template: with
        // {Project} in the template and no project name, both leave the
        // project segment out and the card lands in <root>/Raws. The
        // 2026-09-28 rule made both refuse so they could not drift; the
        // 2026-10-05 rule keeps them together without the gate (Joshua: a
        // project name must not be required to dump cards).
        defaults.set("", forKey: Pref.projectName)
        staging.revalidateAll(appModel: model)
        require(candidate.status == .ready,
                "a batch card is ready without a project name: \(candidate.status)")
        require(candidate.projectedLanes == [batchDest + "/Raws/R2_BATCH_ONE"],
                "the lane leaves the project segment out, as single Start does: \(candidate.projectedLanes)")
        require(staging.cardsReadyToQueue, "an unset project name keeps Start enabled")
        require(BatchSourceStagingModel.templateRefusal(
                    template: "{Project}/Raws", project: "", volumeName: "V", label: "A001",
                    cameraFormat: "?", reel: "") == nil,
                "a template with {Project} needs no project name")
        require(BatchSourceStagingModel.templateRefusal(
                    template: "Raws/{CardLabel}", project: "", volumeName: "V", label: "A001",
                    cameraFormat: "?", reel: "") == nil,
                "a template without {Project} needs no project name")

        // A stale banner from an earlier failed queue must not disable Start
        // once the cards are Ready again, and clicking Start re-derives the
        // current reason instead of repeating the stale one.
        defaults.set("QA_PROJECT", forKey: Pref.projectName)
        staging.revalidateAll(appModel: model)
        require(candidate.status == .ready, "setting the project name keeps the card ready")
        staging.generalError = "stale failure from an earlier Start"
        require(staging.cardsReadyToQueue && !staging.canQueueBatch,
                "Ready cards enable Start even with a stale banner")
        // The live refusal is a broken template now that a blank project
        // name no longer refuses anything.
        let badTemplateReason = "Folder template has an unknown token {Bogus}. Fix it in Settings > Organize."
        defaults.set("{Bogus}/Raws", forKey: Pref.folderTemplate)
        if case .failure(let error) = staging.queueBatch(appModel: model) {
            require(error == .preflightFailed(badTemplateReason),
                    "Start re-checks and reports the live reason, not the stale one: \(error)")
        } else {
            require(false, "a batch whose template refuses must not queue")
        }
        require(staging.generalError == badTemplateReason, "the banner shows the live reason")
        defaults.set("{Project}/Raws", forKey: Pref.folderTemplate)
        staging.revalidateAll(appModel: model)
        require(staging.generalError == nil && staging.canQueueBatch, "fixing the cause clears the banner")
        model.unassignDestination(batchDest)

        // ---- Same-name cards (Joshua, 2026-09-28): a stack of one camera
        // model mounts with one default name. They are numbered, not
        // refused; a typed duplicate is numbered too (2026-11-09); a folder
        // holding a different card's footage is stepped around; a known card
        // still continues into its own folder.
        let nameDest = root.appendingPathComponent("NAME_DEST").path
        try fm.createDirectory(atPath: nameDest, withIntermediateDirectories: true)
        require(model.assignDroppedDestinations([nameDest]), "stage the naming destination")
        let namingTemplate = defaults.object(forKey: Pref.folderTemplate)
        defaults.set("", forKey: Pref.folderTemplate)   // lanes are <root>/<label>
        func sameNameCard(_ dir: String, known: Bool = false,
                          previous: [String] = [], id: String? = nil) throws -> BatchSourceCandidate {
            let path = root.appendingPathComponent(dir).path
            try fm.createDirectory(atPath: path, withIntermediateDirectories: true)
            let a = try fm.attributesOfItem(atPath: path)
            let card = BatchSourceCandidate(path: path)
            card.identityPin = FileIdentityPin(
                deviceId: (a[.systemNumber] as? NSNumber)?.uint64Value ?? 0,
                fileId: (a[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0,
                volumeUUID: (try? URL(fileURLWithPath: path)
                    .resourceValues(forKeys: [.volumeUUIDStringKey]))?.volumeUUIDString)
            card.inspection = CardInspection(format: "sony_xavc_s", formatName: "Sony XAVC S",
                                             reelName: "", suggestedLabel: "NO NAME", known: known,
                                             datasetID: id,
                                             mounts: known ? 1 : 0, files: 1, bytes: 1,
                                             previousDestinations: previous)
            card.seedAutomaticLabel("NO NAME")   // what the preflight writes
            return card
        }
        // The card record these checks see: one earlier card wrote
        // <dest>/NO NAME. Never the operator's real record.
        let noNameLane = nameDest + "/NO NAME"
        let namingRecord: () -> [CardFolderClaims.Record] = {
            [CardFolderClaims.Record(id: "a7s-1", label: "NO NAME", destinations: [noNameLane])]
        }
        let sameNames = BatchSourceStagingModel()
        sameNames.cardRegistry = namingRecord
        let a7s = try (1...3).map { try sameNameCard("A7S_\($0)") }
        sameNames.candidates = a7s
        sameNames.revalidateAll(appModel: model)
        require(a7s.allSatisfy { $0.status == .ready }, "same-name cards are all Ready: \(a7s.map(\.status))")
        require(a7s.map(\.effectiveLabel) == ["NO NAME", "NO NAME_2", "NO NAME_3"],
                "same-name cards are numbered in drag order: \(a7s.map(\.effectiveLabel))")
        require(a7s[0].renameNote == nil && a7s[1].renameNote != nil && a7s[2].renameNote != nil,
                "only the renamed cards carry a note")
        require(sameNames.generalError == nil && sameNames.canQueueBatch, "nothing blocks the batch")

        // A job already writing <dest>/NO NAME holds that folder: the batch
        // numbers past it instead of sending a second writer the engine
        // would refuse (Sol review, 2026-11-10).
        let writing = Job(label: "NO NAME", sourcePath: root.appendingPathComponent("BENCH").path,
                          destinations: [nameDest], sourceAssignmentID: UUID())
        writing.phase = .queued
        model.jobs.insert(writing, at: 0)
        sameNames.revalidateAll(appModel: model)
        require(a7s.map(\.effectiveLabel) == ["NO NAME_2", "NO NAME_3", "NO NAME_4"],
                "a folder an active job writes is taken: \(a7s.map(\.effectiveLabel))")
        model.jobs.removeAll { $0.id == writing.id }
        sameNames.revalidateAll(appModel: model)
        require(a7s.map(\.effectiveLabel) == ["NO NAME", "NO NAME_2", "NO NAME_3"],
                "the names come back when the job is gone: \(a7s.map(\.effectiveLabel))")

        // The operator types one name on two cards. Both used to be
        // refused; owner's rule, 2026-11-09: the earlier in drag order keeps
        // it, the later copies as "CAM_B_2" with a note, and the field keeps
        // "CAM_B" as its base, so later passes never make "CAM_B_2_2".
        sameNames.updateLabel(id: a7s[1].id, newLabel: "CAM_B", appModel: model)
        sameNames.updateLabel(id: a7s[2].id, newLabel: "CAM_B", appModel: model)
        for pass in 1...2 {
            if pass == 2 { sameNames.revalidateAll(appModel: model) }
            require(a7s.allSatisfy { $0.status == .ready },
                    "typed duplicates are Ready (pass \(pass)): \(a7s.map(\.status))")
            require(a7s.map(\.effectiveLabel) == ["NO NAME", "CAM_B", "CAM_B_2"],
                    "the later typed duplicate is numbered (pass \(pass)): \(a7s.map(\.effectiveLabel))")
            require(a7s[1].customLabel == "CAM_B" && a7s[2].customLabel == "CAM_B",
                    "both fields keep the typed text (pass \(pass)): \(a7s.map(\.customLabel))")
            require(a7s[2].projectedLanes == [nameDest + "/CAM_B_2"],
                    "the numbered card's lane is the numbered one (pass \(pass))")
            require(a7s[1].renameNote == nil && a7s[2].renameNote == BatchLabelAllocator.renameNote(
                        from: "CAM_B", to: "CAM_B_2", reason: .sameNameInBatch),
                    "only the numbered card carries a note (pass \(pass)): \(a7s[2].renameNote ?? "nil")")
        }
        require(sameNames.canQueueBatch, "typed duplicates do not block the batch")
        sameNames.updateLabel(id: a7s[2].id, newLabel: "CAM_C", appModel: model)
        require(a7s.allSatisfy { $0.status == .ready }, "one edit clears the duplicate: \(a7s.map(\.status))")
        require(a7s[2].effectiveLabel == "CAM_C" && a7s[2].renameNote == nil,
                "a distinct typed name copies as typed, with no note")
        require(a7s[0].effectiveLabel == "NO NAME", "the untouched card keeps its name")

        // Yesterday's "NO NAME" folder. The engine's rule (owner's rule,
        // 2026-11-09, same as single-card Start): an empty folder is free,
        // and so is a folder of files no card on record claims (a stopped
        // first copy resumes into it). Only footage a different card on
        // record wrote makes the new card step around it. This used to
        // number the card as soon as the folder existed.
        try fm.createDirectory(atPath: noNameLane, withIntermediateDirectories: true)
        let fresh = try sameNameCard("A7S_4")
        let taken = BatchSourceStagingModel()
        taken.cardRegistry = namingRecord
        taken.candidates = [fresh]
        taken.revalidateAll(appModel: model)
        require(fresh.status == .ready && fresh.effectiveLabel == "NO NAME" && fresh.renameNote == nil,
                "an empty existing folder keeps the name: \(fresh.status) \(fresh.effectiveLabel)")
        try Data([1]).write(to: URL(fileURLWithPath: noNameLane + "/C0001.MP4"))
        taken.cardRegistry = { [] }
        taken.revalidateAll(appModel: model)
        require(fresh.status == .ready && fresh.effectiveLabel == "NO NAME" && fresh.renameNote == nil,
                "a folder of files no card on record claims keeps the name: \(fresh.effectiveLabel)")
        taken.cardRegistry = namingRecord
        taken.revalidateAll(appModel: model)
        require(fresh.status == .ready && fresh.effectiveLabel == "NO NAME_2",
                "a different card steps around another card's footage: \(fresh.status) \(fresh.effectiveLabel)")
        require(fresh.projectedLanes == [nameDest + "/NO NAME_2"], "its lane is the numbered one")
        require(fresh.renameNote == BatchLabelAllocator.renameNote(
                    from: "NO NAME", to: "NO NAME_2", reason: .folderTaken(lanePath: noNameLane)),
                "the note says another card's footage is there: \(fresh.renameNote ?? "nil")")

        // A typed name whose folder holds another card's footage is
        // numbered too, and keeps its typed text as the base.
        let camDLane = nameDest + "/CAM_D"
        try fm.createDirectory(atPath: camDLane, withIntermediateDirectories: true)
        try Data([1]).write(to: URL(fileURLWithPath: camDLane + "/C0001.MP4"))
        let typedIntoTaken = try sameNameCard("A7S_4B")
        let typedTaken = BatchSourceStagingModel()
        typedTaken.cardRegistry = { [CardFolderClaims.Record(
            id: "cam-d", label: "CAM_D", destinations: [camDLane])] }
        typedTaken.candidates = [typedIntoTaken]
        typedTaken.updateLabel(id: typedIntoTaken.id, newLabel: "CAM_D", appModel: model)
        require(!typedIntoTaken.labelIsAutomatic, "the name counts as typed")
        for pass in 1...2 {
            if pass == 2 { typedTaken.revalidateAll(appModel: model) }
            require(typedIntoTaken.status == .ready && typedIntoTaken.effectiveLabel == "CAM_D_2"
                        && typedIntoTaken.customLabel == "CAM_D",
                    "a typed name on another card's footage is numbered (pass \(pass)): "
                        + "\(typedIntoTaken.status) \(typedIntoTaken.effectiveLabel) field \(typedIntoTaken.customLabel)")
            require(typedIntoTaken.projectedLanes == [nameDest + "/CAM_D_2"], "its lane is the numbered one")
            require(typedIntoTaken.renameNote == BatchLabelAllocator.renameNote(
                        from: "CAM_D", to: "CAM_D_2", reason: .folderTaken(lanePath: camDLane)),
                    "the typed card carries the note too")
        }

        // The card that wrote that folder comes back: it continues into it,
        // and the new card with the same default name is numbered instead.
        let returning = try sameNameCard("A7S_1_AGAIN", known: true, previous: [noNameLane], id: "a7s-1")
        let continuing = BatchSourceStagingModel()
        continuing.cardRegistry = namingRecord
        let newcomer = try sameNameCard("A7S_5")
        continuing.candidates = [newcomer, returning]
        continuing.revalidateAll(appModel: model)
        require(returning.status == .ready && returning.effectiveLabel == "NO NAME",
                "a known card continues into its own folder: \(returning.status)")
        require(returning.projectedLanes == [nameDest + "/NO NAME"], "continuation writes its own lane")
        require(newcomer.status == .ready && newcomer.effectiveLabel == "NO NAME_2",
                "the newcomer is numbered even though it was dragged first")

        // A known card whose folder here holds another card's footage used
        // to be refused to keep its continuation key. Owner's rule,
        // 2026-11-09: it copies under the next free name, with a note.
        let stranger = try sameNameCard("A7S_6", known: true, previous: ["/Volumes/ELSEWHERE/NO NAME"],
                                        id: "a7s-6")
        let blocked = BatchSourceStagingModel()
        blocked.cardRegistry = namingRecord
        blocked.candidates = [stranger]
        blocked.revalidateAll(appModel: model)
        require(stranger.status == .ready && stranger.effectiveLabel == "NO NAME_2",
                "a known card blocked by another card's folder is numbered: \(stranger.status) \(stranger.effectiveLabel)")
        require(stranger.projectedLanes == [nameDest + "/NO NAME_2"], "it never writes into the other card's folder")
        require(stranger.renameNote == BatchLabelAllocator.renameNote(
                    from: "NO NAME", to: "NO NAME_2", reason: .folderTaken(lanePath: noNameLane)),
                "the known card says why it moved")

        // ---- Issue #25 (2026-11-11): one refused card does not hold back
        // the Ready ones. Start copies every Ready card and the refused one
        // stays staged with its reason.
        model.pauseDispatch()   // queued jobs stay queued: no engine runs here
        let savedBatchModel = model.batchStagingModel
        let partial = BatchSourceStagingModel()
        partial.cardRegistry = { [] }
        model.batchStagingModel = partial
        let partialCards = try ["PARTIAL_A", "PARTIAL_B", "PARTIAL_PULLED"].map { try sameNameCard($0) }
        for card in partialCards { card.seedAutomaticLabel((card.path as NSString).lastPathComponent) }
        partialCards[0].customLabel = "CAM_A"
        partialCards[1].customLabel = "CAM_B"
        partial.candidates = partialCards
        partial.revalidateAll(appModel: model)
        require(partialCards.allSatisfy { $0.status == .ready }, "three cards start Ready: \(partialCards.map(\.status))")
        // The third card is pulled after it was read.
        try fm.removeItem(atPath: partialCards[2].path)
        partial.revalidateAll(appModel: model)
        require(partialCards[2].status == .refused("source was unplugged or replaced; reconnect it and click Re-check"),
                "the pulled card is refused: \(partialCards[2].status)")
        require(partial.canStartReadyCards && !partial.cardsReadyToQueue,
                "two Ready cards can start beside a refused one")
        if model.engineConfigurationError == nil {
            require(model.batchStartBlockedReason == nil,
                    "Start Offload is not blocked by the refused card: \(model.batchStartBlockedReason ?? "nil")")
        }
        switch partial.queueBatch(appModel: model) {
        case .success(let started):
            require(started.map(\.label) == ["CAM_A", "CAM_B"],
                    "the Ready cards are queued under their names: \(started.map(\.label))")
            require(started.allSatisfy { $0.phase == .queued }, "they wait in the queue while dispatch is paused")
        case .failure(let error):
            require(false, "a batch with Ready cards must start: \(error)")
        }
        require(partial.candidates.map(\.path) == [partialCards[2].path],
                "only the refused card stays staged: \(partial.candidates.map(\.displayName))")
        require(partial.refusedCards.count == 1 && partial.generalError != nil,
                "the card left behind keeps its reason: \(partial.generalError ?? "nil")")
        require(partial.heldBackLine == "PARTIAL_PULLED stayed in the batch: "
                    + "source was unplugged or replaced; reconnect it and click Re-check",
                "one line says which card stayed and why: \(partial.heldBackLine ?? "nil")")
        // With nothing Ready, Start says so and queues nothing more.
        let queuedSoFar = model.jobs.count
        if model.engineConfigurationError == nil {
            require(model.batchStartBlockedReason == "The card in the batch can't start. Review Batch shows why.",
                    "a batch of one refused card explains itself: \(model.batchStartBlockedReason ?? "nil")")
        }
        if case .success = partial.queueBatch(appModel: model) {
            require(false, "a batch with no Ready card must not report a start")
        }
        require(model.jobs.count == queuedSoFar, "nothing was queued for the refused card")
        partial.cancelStaging()

        // A card Ready only since the edge re-check was never shown Ready,
        // so it waits for the next Start; the cards shown Ready still go.
        let lateCards = try ["LATE_A", "LATE_B"].map { try sameNameCard($0) }
        lateCards[0].customLabel = "LATE_A"
        lateCards[1].customLabel = "   "
        partial.candidates = lateCards
        partial.revalidateAll(appModel: model)
        require(lateCards[0].status == .ready && lateCards[1].status == .refused("Card name cannot be empty."),
                "one Ready, one with an empty name: \(lateCards.map(\.status))")
        lateCards[1].customLabel = "LATE_B"   // typed, not yet re-checked
        if case .success(let started) = partial.queueBatch(appModel: model) {
            require(started.map(\.label) == ["LATE_A"], "only the card shown Ready starts: \(started.map(\.label))")
        } else {
            require(false, "the Ready card must start")
        }
        require(partial.candidates.map(\.path) == [lateCards[1].path] && lateCards[1].status == .ready,
                "the renamed card stays, now Ready, for the next Start: \(lateCards[1].status)")
        partial.cancelStaging()

        // A pulled card can free the plain name a numbered card was stepping
        // around. The renumbered card waits for the next Start, since its
        // new name was never shown, and the card whose name held still goes
        // (Sol review, 2026-11-11: one renumbered card used to stop them all).
        let renumber = try ["RENUMBER_A", "RENUMBER_B", "RENUMBER_C"].map { try sameNameCard($0) }
        renumber[2].customLabel = "CAM_C"
        partial.candidates = renumber
        partial.revalidateAll(appModel: model)
        require(renumber.map(\.effectiveLabel) == ["NO NAME", "NO NAME_2", "CAM_C"],
                "two same-name cards and a typed one: \(renumber.map(\.effectiveLabel))")
        try fm.removeItem(atPath: renumber[0].path)   // pulled; nothing re-checked yet
        if case .success(let started) = partial.queueBatch(appModel: model) {
            require(started.map(\.label) == ["CAM_C"],
                    "the card whose name held starts: \(started.map(\.label))")
        } else {
            require(false, "a renumbered card must not stop the others: \(partial.generalError ?? "nil")")
        }
        require(partial.candidates.map(\.path) == [renumber[0].path, renumber[1].path],
                "the pulled card and the renumbered card stay staged")
        require(renumber[1].status == .ready && renumber[1].effectiveLabel == "NO NAME",
                "the renumbered card shows its new name: \(renumber[1].status) \(renumber[1].effectiveLabel)")
        require(partial.heldBackLine == "1 card got a new name at the last check and stayed in the batch. "
                    + "Check the names and press Start again."
                    && partial.generalError == partial.heldBackLine,
                "the operator is told why it stayed: \(partial.heldBackLine ?? "nil")")
        if case .success(let started) = partial.queueBatch(appModel: model) {
            require(started.map(\.label) == ["NO NAME"], "the next Start sends it under the name shown: \(started.map(\.label))")
        } else {
            require(false, "the renumbered card starts on the next press")
        }
        partial.cancelStaging()

        // ---- Issue #24 (2026-11-11): the preflight holds out the one card
        // it refuses over and checks the others again without it.
        let overlapCard = "/Volumes/A001/DCIM"
        let cleanCards = ["/Volumes/B002", "/Volumes/C003"]
        var stagedSets: [[String]] = []
        let heldOne = await BatchSourceStagingModel.preflightHoldingOutRefusedCards(
            paths: [cleanCards[0], overlapCard, cleanCards[1]]) { remaining in
            stagedSets.append(remaining)
            if remaining.contains(overlapCard) {
                throw BatchSourceStagingError.activeSourceOverlap(source: overlapCard, activeSource: "/Volumes/A001")
            }
            return []
        }
        if case let .checked(_, heldOut) = heldOne {
            require(heldOut == [overlapCard: "overlaps A001, which is staged or copying"],
                    "only the overlapping card is held out, with its reason: \(heldOut)")
        } else {
            require(false, "a refusal about one card must not fail the batch")
        }
        require(stagedSets == [[cleanCards[0], overlapCard, cleanCards[1]], cleanCards],
                "the other cards are checked again without it: \(stagedSets)")
        let wholeBatch = await BatchSourceStagingModel.preflightHoldingOutRefusedCards(paths: cleanCards) { _ in
            throw BatchSourceStagingError.timeout(seconds: 5)
        }
        if case .failed(let message) = wholeBatch {
            require(message == BatchSourceStagingModel.batchWideMessage(for: .timeout(seconds: 5)),
                    "a refusal about the whole batch still fails it")
            require(message == "Reading the cards took longer than 5 seconds. Press Re-check.",
                    "the timeout reads in whole seconds with a next step: \(message)")
            let mismatch = BatchSourceStagingModel.batchWideMessage(for: .protocolMismatch(expected: 3, actual: 2, path: "/x"))
            let limit = BatchSourceStagingModel.batchWideMessage(for: .candidateLimitExceeded(count: 65, limit: 64))
            require(mismatch == "Engine mismatch: update the engine folder (Settings > Engine), then re-select the source",
                    "protocol mismatch matches the bench sentence: \(mismatch)")
            require(limit == "A batch holds up to 64 cards; remove some or start these first.",
                    "the card limit reads as cards: \(limit)")
            for text in [message, mismatch, limit] {
                require(!text.contains("Protocol") && !text.contains("candidate") && !text.contains("bound") && !text.contains("75.0"),
                        "no developer words in a whole-batch message: \(text)")
            }
        } else {
            require(false, "a timeout is not one card's fault")
        }
        let everyCard = await BatchSourceStagingModel.preflightHoldingOutRefusedCards(paths: cleanCards) { remaining in
            throw BatchSourceStagingError.sourceNotFound(path: remaining[0])
        }
        if case let .checked(staged, heldOut) = everyCard {
            require(staged.isEmpty && Set(heldOut.keys) == Set(cleanCards), "every card can be held out; the loop ends")
        } else {
            require(false, "held-out cards are not a batch failure")
        }
        require(BatchSourceStagingModel.cardRefusal(for: .protocolMismatch(expected: 3, actual: 2, path: "/x")) == nil,
                "an engine mismatch is not one card's fault")

        // A held-out card keeps its refusal through label edits; the cards
        // that passed are Ready beside it.
        let heldCards = try ["HELD_GOOD", "HELD_OUT"].map { try sameNameCard($0) }
        partial.candidates = heldCards
        partial.applyPreflight(
            [BatchStagedSourceItem(
                originalPath: heldCards[0].path, normalizedSourcePath: heldCards[0].path,
                label: "HELD_GOOD", identityPin: heldCards[0].identityPin!,
                metadata: CardInspectionMetadata(label: "HELD_GOOD", totalBytes: 1, fileCount: 1,
                                                 customProperties: [:], previousDestinations: [],
                                                 datasetID: nil),
                destinationLanes: [])],
            heldOut: [heldCards[1].path: "overlaps A001, which is staged or copying"],
            appModel: model)
        require(heldCards[0].status == .ready && heldCards[0].effectiveLabel == "HELD_GOOD",
                "the card that passed is Ready: \(heldCards[0].status)")
        require(heldCards[1].status == .refused("overlaps A001, which is staged or copying"),
                "the held-out card says why: \(heldCards[1].status)")
        partial.updateLabel(id: heldCards[1].id, newLabel: "RENAMED", appModel: model)
        require(heldCards[1].status == .refused("overlaps A001, which is staged or copying"),
                "a label edit does not make a held-out card Ready: \(heldCards[1].status)")
        require(partial.canStartReadyCards, "the batch can start without the held-out card")
        partial.updateLabel(id: heldCards[1].id, newLabel: "11/09/26", appModel: model)
        require(heldCards[1].customLabel == "11-09-26",
                "a typed slash becomes a dash in a batch row, as on the bench: \(heldCards[1].customLabel)")

        // A re-check that finds a different card at the same path drops the
        // name typed for the first card and says so; a replug of the same
        // card (only the device id changes) keeps it.
        func preflightItem(_ card: BatchSourceCandidate, _ pin: FileIdentityPin,
                           _ label: String) -> BatchStagedSourceItem {
            BatchStagedSourceItem(
                originalPath: card.path, normalizedSourcePath: card.path,
                label: label, identityPin: pin,
                metadata: CardInspectionMetadata(label: label, totalBytes: 1, fileCount: 1,
                                                 customProperties: [:], previousDestinations: [],
                                                 datasetID: nil),
                destinationLanes: [])
        }
        let swapCard = try sameNameCard("SWAP_CARD")
        let swapPin = swapCard.identityPin!
        partial.candidates = [swapCard]
        partial.applyPreflight([preflightItem(swapCard, swapPin, "SWAP_CARD")], appModel: model)
        swapCard.customLabel = "A001"
        let otherCard = FileIdentityPin(deviceId: swapPin.deviceId, fileId: swapPin.fileId &+ 1,
                                        volumeUUID: swapPin.volumeUUID)
        partial.applyPreflight([preflightItem(swapCard, otherCard, "SWAP_CARD")], appModel: model)
        require(swapCard.effectiveLabel == "SWAP_CARD" && swapCard.replacedNote != nil,
                "a different card does not keep the typed name: \(swapCard.effectiveLabel)")
        let replugCard = try sameNameCard("REPLUG_CARD")
        let replugPin = replugCard.identityPin!
        partial.candidates = [replugCard]
        partial.applyPreflight([preflightItem(replugCard, replugPin, "REPLUG_CARD")], appModel: model)
        replugCard.customLabel = "B002"
        let replugged = FileIdentityPin(deviceId: replugPin.deviceId &+ 1, fileId: replugPin.fileId,
                                        volumeUUID: replugPin.volumeUUID)
        partial.applyPreflight([preflightItem(replugCard, replugged, "REPLUG_CARD")], appModel: model)
        require(replugCard.customLabel == "B002" && replugCard.replacedNote == nil,
                "a replugged card keeps its typed name: \(replugCard.customLabel)")

        // A card pulled from the reader turns Refused when its volume
        // leaves, not only when Start leaves it behind.
        let goneCard = try sameNameCard("GONE_CARD")
        let stayCard = try sameNameCard("STAY_CARD")
        partial.candidates = [goneCard, stayCard]
        partial.applyPreflight([preflightItem(goneCard, goneCard.identityPin!, "GONE_CARD"),
                                preflightItem(stayCard, stayCard.identityPin!, "STAY_CARD")],
                               appModel: model)
        require(goneCard.status == .ready && stayCard.status == .ready,
                "both cards start Ready: \(goneCard.status), \(stayCard.status)")
        try fm.removeItem(atPath: goneCard.path)
        model.revalidateBatchAfterVolumesLeft(before: Set(model.volumes.map(\.path)))
        require(goneCard.status == .ready, "no volume left, so nothing is re-checked")
        model.revalidateBatchAfterVolumesLeft(before: Set(model.volumes.map(\.path) + ["/Volumes/QA_GONE"]))
        require(goneCard.status == .refused("source was unplugged or replaced; reconnect it and click Re-check")
                    && goneCard.projectedLanes.isEmpty,
                "the pulled card is refused at once: \(goneCard.status)")
        require(stayCard.status == .ready, "the card still in the reader stays Ready: \(stayCard.status)")
        partial.cancelStaging()

        // Removing one Ready card does not send the others back to the
        // engine; with a held-out card left, the batch is read again.
        let keepCards = try ["KEEP_A", "KEEP_B", "KEEP_C"].map { try sameNameCard($0) }
        partial.candidates = keepCards
        partial.applyPreflight(keepCards.map { preflightItem($0, $0.identityPin!, ($0.path as NSString).lastPathComponent) },
                               appModel: model)
        partial.removeCandidate(id: keepCards[2].id, appModel: model)
        require(!partial.isInspecting && partial.candidates.count == 2
                    && partial.candidates.allSatisfy { $0.status == .ready },
                "the other cards stay Ready without a new read: \(partial.candidates.map(\.status))")
        keepCards[1].preflightRefusal = "overlaps KEEP_A: one is inside the other"
        partial.removeCandidate(id: keepCards[0].id, appModel: model)
        require(partial.isInspecting, "a held-out card is read again once the other card is gone")
        partial.cancelStaging()
        model.jobs = []
        model.resumeDispatch()
        model.batchStagingModel = savedBatchModel
        defaults.set(namingTemplate, forKey: Pref.folderTemplate)
        model.unassignDestination(nameDest)

        // ---- New-version notice (2026-11-12). Pure parsing and the hide
        // rule; no request is made here.
        require(UpdateCheck.numbers("v0.5.22-beta") == [0, 5, 22] && UpdateCheck.numbers("0.6") == [0, 6]
                    && UpdateCheck.numbers("0.6.1 beta") == [0, 6, 1],
                "tags and titles reduce to their numbers")
        require(UpdateCheck.numbers("beta") == nil && UpdateCheck.numbers("") == nil && UpdateCheck.numbers("1..2") == nil,
                "a tag without dotted numbers is not a version")
        require(UpdateCheck.isNewer("v0.5.22-beta", than: "0.5.21") && UpdateCheck.isNewer("0.6.0", than: "0.5.99")
                    && UpdateCheck.isNewer("0.10.0", than: "0.9.9") && UpdateCheck.isNewer("1.0", than: "0.99.99"),
                "numbers compare as numbers, not text")
        require(!UpdateCheck.isNewer("0.5.22", than: "0.5.22") && !UpdateCheck.isNewer("0.5.21", than: "0.5.22")
                    && !UpdateCheck.isNewer("0.6", than: "0.6.0") && !UpdateCheck.isNewer("junk", than: "0.5.22"),
                "the same or an older version is not news")
        let updateRequest = UpdateCheck.request(version: "0.6.6")
        require(updateRequest.value(forHTTPHeaderField: "User-Agent") == "Dumptruck/0.6.6"
                    && updateRequest.value(forHTTPHeaderField: "Accept") == "application/vnd.github+json",
                "update request must carry only the app version as User-Agent")
        // The Start tooltip must not promise a verify in Fast mode.
        require(ContentView.startHelp(batch: false, fast: true).contains("not verified")
                    && ContentView.startHelp(batch: true, fast: true).contains("not verified")
                    && ContentView.startHelp(batch: false, fast: false).contains("verify")
                    && !ContentView.startHelp(batch: true, fast: false).contains("not verified"),
                "the Start tooltip says copies are not verified in Fast mode")
        let releaseList = """
        [{"tag_name":"v0.9.0-beta","draft":true,"name":"Draft","html_url":"https://github.com/MIM18-code/dumptruck/releases/tag/v0.9.0-beta","assets":[]},
         {"tag_name":"v0.5.22-beta","draft":false,"prerelease":true,"name":"Dumptruck 0.5.22 beta",
          "html_url":"https://github.com/MIM18-code/dumptruck/releases/tag/v0.5.22-beta",
          "assets":[{"name":"SHA256SUMS","browser_download_url":"https://github.com/MIM18-code/dumptruck/releases/download/v0.5.22-beta/SHA256SUMS"},
                    {"name":"Dumptruck-0.5.22-beta-arm64.dmg","browser_download_url":"https://github.com/MIM18-code/dumptruck/releases/download/v0.5.22-beta/Dumptruck-0.5.22-beta-arm64.dmg"}]},
         {"tag_name":"v0.6.0-beta","draft":false,"name":"Dumptruck 0.6.0 beta",
          "html_url":"https://github.com/MIM18-code/dumptruck/releases/tag/v0.6.0-beta",
          "assets":[{"name":"Dumptruck-0.6.0-beta-arm64.dmg","digest":"sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef","browser_download_url":"https://evil.example/Dumptruck.dmg"}]},
         {"tag_name":"v0.7.0","draft":false,"name":"Elsewhere","html_url":"https://github.com/someone-else/dumptruck/releases/tag/v0.7.0","assets":[]},
         {"tag_name":"v0.5.21-beta","draft":false,"name":"Dumptruck 0.5.21 beta","html_url":"https://github.com/MIM18-code/dumptruck/releases/tag/v0.5.21-beta","assets":[]}]
        """.data(using: .utf8)!
        let newest = UpdateCheck.newest(in: releaseList, newerThan: "0.5.21")
        require(newest?.version == "0.6.0" && newest?.name == "Dumptruck 0.6.0 beta",
                "the highest published release wins, whatever the list order; drafts and other projects are skipped: \(String(describing: newest))")
        require(newest?.downloadURL == nil && newest?.pageURL.absoluteString == "https://github.com/MIM18-code/dumptruck/releases/tag/v0.6.0-beta",
                "a download link that leaves this project's GitHub pages is dropped; the release page stands in")
        let previous = UpdateCheck.newest(in: releaseList, newerThan: "0.6.0")
        require(previous == nil, "nothing newer than the running version is not an update: \(String(describing: previous))")
        let patch = UpdateCheck.newest(in: Data(releaseList.dropLast(0)), newerThan: "0.5.21")
        require(patch == newest, "parsing is deterministic")
        require(UpdateCheck.newest(in: Data("not json".utf8), newerThan: "0.5.21") == nil, "a broken answer is no update")
        for escape in ["https://github.com/MIM18-code/dumptruck/../../someone/else/releases/tag/v0.8.0",
                       "https://github.com/MIM18-code/dumptruck/%2e%2e/%2e%2e/someone/else/releases/tag/v0.8.0"] {
            let escaped = Data(#"[{"tag_name":"v0.8.0","draft":false,"name":"x","html_url":"\#(escape)","assets":[]}]"#.utf8)
            require(UpdateCheck.newest(in: escaped, newerThan: "0.5.21") == nil,
                    "a link that climbs out of this project's pages is not accepted: \(escape)")
        }
        // The automatic check counts the attempt, not the answer: with the
        // check on and a day gone by, the stamp moves only in a real app
        // (the checks have no bundle version, so nothing is asked or stamped).
        let savedStamp = defaults.object(forKey: Pref.lastUpdateCheck)
        let savedToggle = defaults.object(forKey: Pref.checkForUpdates)
        defaults.set(true, forKey: Pref.checkForUpdates)
        defaults.set(0.0, forKey: Pref.lastUpdateCheck)
        model.checkForUpdatesIfDue()
        require(defaults.double(forKey: Pref.lastUpdateCheck) == 0, "outside an app bundle the automatic check does nothing")
        defaults.set(savedStamp, forKey: Pref.lastUpdateCheck)
        defaults.set(savedToggle, forKey: Pref.checkForUpdates)
        let dmgRelease = UpdateCheck.newest(in: releaseList, newerThan: "0.5.21").flatMap { _ in
            UpdateCheck.newest(in: Data(String(decoding: releaseList, as: UTF8.self)
                .replacingOccurrences(of: "https://evil.example/Dumptruck.dmg",
                                      with: "https://github.com/MIM18-code/dumptruck/releases/download/v0.6.0-beta/Dumptruck-0.6.0-beta-arm64.dmg").utf8),
                               newerThan: "0.5.21")
        }
        require(dmgRelease?.downloadURL?.lastPathComponent == "Dumptruck-0.6.0-beta-arm64.dmg",
                "the project's own disk image is the download")
        require(dmgRelease?.digest == String(repeating: "0123456789abcdef", count: 4),
                "the checksum travels with the matching disk image")
        // Use the same system temporary directory as the updater. Using
        // a test folder in Library/Caches previously hid the /var alias.
        do {
            let fm = FileManager.default
            let folder = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try fm.createDirectory(at: folder, withIntermediateDirectories: false,
                                   attributes: [.posixPermissions: 0o700])
            defer { try? fm.removeItem(at: folder) }
            let physical = try UpdateInstaller.imageDirectory(folder)
            require(physical.isCurrent && physical.url.lastPathComponent == folder.lastPathComponent,
                    "the updater can pin the actual macOS temporary directory")
            if folder.path.hasPrefix("/var/") {
                require(physical.url.path.hasPrefix("/private/var/"),
                        "the updater must retain the physical spelling of /var")
            }
        } catch { fatalError("update folder unavailable: \(error)") }
        let pendingUpdateJob = Job(label: "Wait", sourcePath: "/card", destinations: ["/drive"])
        pendingUpdateJob.phase = .queued
        model.jobs = [pendingUpdateJob]
        require(model.updateBlocker(verifying: false) != nil,
                "an update cannot abandon a queued transfer")
        pendingUpdateJob.phase = .done
        pendingUpdateJob.destinationCheckPending = true
        require(model.updateBlocker(verifying: false) != nil,
                "an update cannot interrupt the last check of a destination")
        pendingUpdateJob.destinationCheckPending = false
        model.jobs = []
        require(model.updateBlocker(verifying: true) != nil,
                "an independent old-copy check holds an update")
        model.updatePhase = .ready
        model.availableUpdate = dmgRelease
        model.hideAvailableUpdate()
        require(model.availableUpdate == dmgRelease, "a staged update cannot be hidden by the banner")
        model.cancelUpdate()
        require(model.updatePhase == .idle, "discard returns the updater to idle")
        require(UpdatePhase.failed("offline").canHide && !UpdatePhase.downloading.canHide,
                "failed downloads can be hidden without losing an active download")
        model.availableUpdate = nil
        require(!AppModel.isPrivateBuild, "outside an app bundle the build is not private")
        // Hiding a version keeps the automatic check quiet about it; asking
        // by hand shows it again, and a newer version shows either way.
        let savedSkip = defaults.object(forKey: Pref.skippedUpdateVersion)
        defaults.removeObject(forKey: Pref.skippedUpdateVersion)
        model.applyUpdateCheck(newest, current: "0.5.21", userAsked: false)
        require(model.availableUpdate == newest && model.updateNotice == nil, "an automatic check shows the update")
        model.hideAvailableUpdate()
        require(model.availableUpdate == nil && defaults.string(forKey: Pref.skippedUpdateVersion) == "0.6.0",
                "hiding remembers the version")
        model.applyUpdateCheck(newest, current: "0.5.21", userAsked: false)
        require(model.availableUpdate == nil, "the automatic check stays quiet about a hidden version")
        model.applyUpdateCheck(newest, current: "0.5.21", userAsked: true)
        require(model.availableUpdate == newest, "asking by hand shows it again")
        let later = AvailableUpdate(version: "0.6.1", name: "Dumptruck 0.6.1 beta",
                                    pageURL: newest!.pageURL, downloadURL: nil)
        model.availableUpdate = nil
        model.applyUpdateCheck(later, current: "0.5.21", userAsked: false)
        require(model.availableUpdate == later, "a newer version than the hidden one shows")
        model.applyUpdateCheck(nil, current: "0.6.1", userAsked: false)
        require(model.availableUpdate == nil && model.updateNotice == nil, "no news from an automatic check says nothing")
        model.applyUpdateCheck(nil, current: "0.6.1", userAsked: true)
        require(model.updateNotice == "Dumptruck 0.6.1 is the newest version.", "a check the operator asked for always answers")
        model.updateNotice = nil
        defaults.set(savedSkip, forKey: Pref.skippedUpdateVersion)
        // A model built here never asks GitHub: the automatic check needs a
        // bundle version, and the checks have none.
        require(AppModel.runningVersion == nil, "the check suite runs outside an app bundle")

        // ---- Issue #24: a card that is already copying cannot be added
        // through the folder pickers. No destination is staged here, so the
        // added card waits and no engine read starts.
        let pickerCopying = root.appendingPathComponent("PICKER_COPYING").path
        let pickerFresh = root.appendingPathComponent("PICKER_FRESH").path
        try fm.createDirectory(atPath: pickerCopying, withIntermediateDirectories: true)
        try fm.createDirectory(atPath: pickerFresh, withIntermediateDirectories: true)
        let pickerJob = Job(label: "PICKER_COPYING", sourcePath: pickerCopying, destinations: ["/dest"])
        pickerJob.phase = .queued
        model.jobs = [pickerJob]
        let picker = BatchSourceStagingModel()
        picker.addCandidates(paths: [pickerCopying, pickerFresh], appModel: model)
        require(picker.candidates.map(\.path) == [pickerFresh],
                "the copying card is left out of the batch: \(picker.candidates.map(\.path))")
        require(picker.notice == "PICKER_COPYING is already copying, so it was not added.",
                "the window says which card was left out: \(picker.notice ?? "nil")")
        require(picker.candidates[0].status == .awaitingDestinations && picker.generalError == nil,
                "the other card waits for destinations, not refused: \(picker.candidates[0].status)")
        require(BatchSourceStagingModel.alreadyCopyingNotice(["A001", "B002", "C003"])
                    == "A001, B002 and C003 are already copying, so they were not added.",
                "several left-out cards read as one sentence")
        // A card dropped again is named, not silently ignored.
        picker.addCandidates(paths: [pickerFresh, pickerCopying], appModel: model)
        require(picker.candidates.map(\.path) == [pickerFresh],
                "the card already listed is not added twice: \(picker.candidates.map(\.path))")
        require(picker.notice == "PICKER_FRESH is already in this batch. PICKER_COPYING is already copying, so it was not added.",
                "the window says the card is already listed: \(picker.notice ?? "nil")")
        require(BatchSourceStagingModel.alreadyInBatchNotice([]) == nil
                    && BatchSourceStagingModel.alreadyInBatchNotice(["A001", "B002", "C003"])
                    == "A001, B002 and C003 are already in this batch.",
                "the already-listed sentence reads as one sentence")
        picker.cancelStaging()

        // A folder inside a drive a running transfer is writing to is left
        // out of the window's drop and Add Folders, as the rail refuses it.
        let pickerDest = root.appendingPathComponent("PICKER_DEST").path
        let pickerRaws = pickerDest + "/Raws"
        try fm.createDirectory(atPath: pickerRaws, withIntermediateDirectories: true)
        let writingJob = Job(label: "WRITING", sourcePath: pickerCopying, destinations: [pickerDest])
        writingJob.phase = .queued
        model.jobs = [writingJob]
        picker.addCandidates(paths: [pickerRaws, pickerFresh], appModel: model)
        require(picker.candidates.map(\.path) == [pickerFresh],
                "the folder being written is left out: \(picker.candidates.map(\.path))")
        require(picker.notice == "Raws is being written by a running transfer, so it was not added.",
                "the window says why it was left out: \(picker.notice ?? "nil")")
        picker.cancelStaging()
        model.jobs = []

        // ---- A 65th card would refuse the whole batch, so it is left out
        // with a notice and the first 64 stay.
        let capped = BatchSourceStagingModel()
        capped.addCandidates(paths: (0..<70).map { "/qa-cap/CARD_\($0)" }, appModel: model)
        require(capped.candidates.count == 64,
                "a batch holds at most 64 cards: \(capped.candidates.count)")
        require(capped.notice == "Only the first 64 cards were added; start these, then add the rest.",
                "the window says the rest were left out: \(capped.notice ?? "nil")")
        capped.cancelStaging()

        // ---- R3-05: the eject control's visibility predicate.
        let usbFixed = Volume(path: "/Volumes/QA_USB", name: "QA_USB", isEjectable: false,
                              isExternal: true, totalBytes: nil, freeBytes: nil)
        let internalPartition = Volume(path: "/Volumes/QA_INT", name: "QA_INT", isEjectable: false,
                                       isExternal: false, totalBytes: nil, freeBytes: nil)
        let imageVolume = Volume(path: "/test-image", name: "Image", isEjectable: true,
                                 isExternal: false, totalBytes: nil, freeBytes: nil)
        let networkVolume = Volume(path: "/test-network", name: "Network", isEjectable: true,
                                   isExternal: true, isLocal: false, totalBytes: nil, freeBytes: nil)
        require(model.offersEject(imageVolume), "local disk images retain eject")
        require(!model.offersEject(networkVolume), "network mounts do not offer an unsupported diskutil action")
        require(model.offersEject(usbFixed), "a USB hard drive offers eject without Cocoa's ejectable flag")
        require(!model.offersEject(internalPartition), "an internal partition with no jobs offers no eject")
        let internalSourceJob = Job(label: "INT", sourcePath: "/Volumes/QA_INT", destinations: ["/dest"])
        model.jobs = [internalSourceJob]
        require(model.offersEject(internalPartition), "a whole-volume source stays ejectable whatever the flags say")
        model.jobs = []

        // A read-only drive is named as a warning; Start is not gated on it.
        let readOnlyVolume = Volume(path: "/Volumes/QA_NTFS", name: "QA_NTFS", isEjectable: false,
                                    isExternal: true, isReadOnly: true, totalBytes: nil, freeBytes: nil)
        let readOnlyModel = AppModel(journal: JobJournal(
            url: root.appendingPathComponent("read-only-journal.json"), historyLimit: 10))
        readOnlyModel.volumes = [readOnlyVolume, usbFixed]
        readOnlyModel.destinationPaths = ["/Volumes/QA_NTFS/Day2", "/Volumes/QA_USB"]
        require(readOnlyModel.readOnlyDestinationPaths == ["/Volumes/QA_NTFS/Day2"],
                "a destination on a read-only drive is flagged: \(readOnlyModel.readOnlyDestinationPaths)")
        require(readOnlyModel.startBlockedReason?.contains("read-only") != true,
                "a read-only destination warns but does not gate Start")

        // The Connected shelf can still show a whole volume when its source
        // is a folder inside it. Its EjectControl must use the volume-wide
        // interlock, including older destination jobs and batch candidates.
        let shelfRoot = root.appendingPathComponent("SHELF_DRIVE").path
        let shelfSource = shelfRoot + "/SourceFolder"
        try fm.createDirectory(atPath: shelfSource, withIntermediateDirectories: true)
        let shelfVolume = Volume(path: shelfRoot, name: "Shelf drive", isEjectable: false,
                                 isExternal: true, totalBytes: nil, freeBytes: nil)
        let shelfModel = AppModel(journal: JobJournal(
            url: root.appendingPathComponent("shelf-eject-journal.json"), historyLimit: 10))
        shelfModel.volumes = [shelfVolume]
        shelfModel.sourcePath = shelfSource
        require(shelfEjectVolume(for: Endpoint(path: shelfRoot, kind: .volume),
                                 in: shelfModel.volumes) == shelfVolume,
                "whole-volume shelf tile finds its ejectable volume")
        require(shelfEjectVolume(for: Endpoint(path: shelfSource, kind: .folder),
                                 in: shelfModel.volumes) == nil,
                "folder shelf tile offers no containing-volume eject control")
        // A marquee from the shelf header only reaches tiles on screen.
        let shelfViewport = CGRect(x: 0, y: 30, width: 500, height: 190)
        let clipped = ConnectedShelfInteraction.visibleFrames(
            ["above": CGRect(x: 10, y: -60, width: 240, height: 76),
             "half": CGRect(x: 10, y: 180, width: 240, height: 76),
             "below": CGRect(x: 10, y: 260, width: 240, height: 76)], in: shelfViewport)
        require(clipped["above"] == nil && clipped["below"] == nil,
                "tiles scrolled out of the shelf are not marquee targets")
        require(clipped["half"] == CGRect(x: 10, y: 180, width: 240, height: 40),
                "a half-visible tile is trimmed to the visible shelf")
        require(shelfModel.sourceCandidatesSnapshot.contains { $0.path == shelfRoot && $0.kind == .volume },
                "whole volume with a staged folder source remains on the Connected shelf")
        let oldDestinationJob = Job(label: "OLD", sourcePath: source,
                                    destinations: [shelfRoot + "/OlderCopy"])
        oldDestinationJob.phase = .done
        shelfModel.jobs = [oldDestinationJob]
        require(!shelfModel.canEject(shelfVolume),
                "a staged folder source stays force-eject-only despite destination history")
        shelfModel.sourcePath = nil
        shelfModel.jobs = []
        shelfModel.batchStagingModel.candidates = [BatchSourceCandidate(path: shelfSource)]
        require(!shelfModel.canEject(shelfVolume),
                "a staged batch source stays force-eject-only on the Connected shelf")
        shelfModel.batchStagingModel.candidates = []
        require(shelfModel.offersEject(shelfVolume) && shelfModel.canEject(shelfVolume),
                "an unassigned external shelf drive keeps one-click eject")
        // With the job journal broken no verdict is durable, so even a SAFE
        // card asks first and the sheet says the journal is why.
        let brokenJournalURL = root.appendingPathComponent("broken-journal.json")
        try fm.createDirectory(at: brokenJournalURL, withIntermediateDirectories: false)
        let brokenModel = AppModel(journal: JobJournal(url: brokenJournalURL, historyLimit: 10))
        require(brokenModel.journalError != nil, "a directory in place of the journal did not disable it")
        brokenModel.volumes = [shelfVolume]
        let brokenSafe = Job(label: "BROKEN_SAFE", sourcePath: shelfSource, destinations: [dest])
        brokenSafe.phase = .done
        brokenSafe.fullyVerified = true
        brokenSafe.safeToWipe = true
        brokenSafe.wipeBlockers = []
        brokenModel.jobs = [brokenSafe]
        require(brokenSafe.verdict == .safeToWipe, "broken-journal fixture is SAFE")
        require(!brokenModel.canEject(shelfVolume),
                "a SAFE card kept one-click eject with the journal unavailable")
        require(!brokenModel.ejectIsHarmless(shelfVolume),
                "eject read as harmless with the journal unavailable")
        require(!brokenModel.isCurrentSourceVerdict(brokenSafe),
                "a verdict counted as current with the journal unavailable")
        if case .journalUnavailable = brokenModel.ejectHold(shelfVolume) {} else {
            require(false, "journal failure did not name itself on the eject sheet")
        }
        // flow-safety renamed the journal "job history" in operator text.
        require(brokenModel.ejectHold(shelfVolume)?.summary.contains("Job history") == true,
                "the eject tooltip does not mention the job history")
        // Eject-all only takes cards a settled job READ; a drive that merely
        // allows eject, or only received copies, is not "dumped".
        require(shelfModel.dumpedCardVolumes.isEmpty,
                "a drive with no settled source job is not a dumped card")
        shelfModel.jobs = [oldDestinationJob]
        require(shelfModel.dumpedCardVolumes.isEmpty,
                "destination-only history does not make a drive a dumped card")
        shelfModel.jobs = []
        let runningSource = Job(label: "RUN_SOURCE", sourcePath: shelfSource,
                                destinations: [dest])
        runningSource.phase = .copying
        shelfModel.jobs = [runningSource]
        require(!shelfModel.canEject(shelfVolume), "running nested source blocks shelf one-click eject")
        let runningDestination = Job(label: "RUN_DEST", sourcePath: source,
                                     destinations: [shelfRoot + "/ActiveCopy"])
        runningDestination.phase = .copying
        let unrelatedJob = Job(label: "OTHER", sourcePath: source, destinations: [dest])
        unrelatedJob.phase = .copying
        shelfModel.jobs = [unrelatedJob, runningDestination]
        require(!shelfModel.canEject(shelfVolume),
                "a later batch job using the drive blocks shelf one-click eject")

        // The warning sheet names WHY one-click eject was withheld. A card
        // verified to ONE drive fell through to "Eject an UNVERIFIED card?"
        // with Force Eject as the only way out (Joshua, 2026-09-28).
        if case .transferRunning(let job, false) = shelfModel.ejectHold(shelfVolume) {
            require(job === runningDestination, "the mid-job hold names the running destination job")
            require(!shelfModel.ejectIsHarmless(shelfVolume),
                    "ejecting a drive mid-job must still ask first")
        } else {
            require(false, "a destination receiving a job was not named as mid-transfer")
        }
        // Queued, paused and interrupted jobs also hold an eject, but none
        // of them is "being copied right now".
        let queuedHold = Job(label: "QUEUED", sourcePath: shelfSource, destinations: [dest])
        queuedHold.phase = .queued
        let pausedHold = Job(label: "PAUSED", sourcePath: shelfSource, destinations: [dest])
        pausedHold.phase = .copying
        pausedHold.markPaused()
        let orphanHold = Job(label: "ORPHAN", sourcePath: shelfSource, destinations: [dest])
        orphanHold.phase = .failed
        orphanHold.unresolvedRecoveryPhase = "copying"
        for (job, word) in [(queuedHold, "queued"), (pausedHold, "paused"), (orphanHold, "interrupted")] {
            for asSource in [true, false] {
                let text = EjectSheetText.plain(.transferRunning(job, asSource: asSource),
                                                volumeName: "CARD")
                require(!text.contains("being copied right now") && text.contains(word),
                        "the eject sheet for a \(word) job said: \(text)")
            }
        }
        // Cards share names. A turbo copy of an earlier card at this path must
        // not speak for the card mounted now (MixPre, Joshua 2026-11-20); a
        // run since this mount, or an unknown mount time, still does.
        let oldTurbo = Job(label: "OLD_TURBO", sourcePath: shelfSource, destinations: [dest],
                           createdDate: Date(timeIntervalSinceNow: -11 * 86_400))
        oldTurbo.phase = .done
        oldTurbo.fullyVerified = false
        shelfModel.jobs = [oldTurbo]
        var remounted = shelfVolume
        remounted.appearedAt = Date(timeIntervalSinceNow: -60)
        require(shelfModel.canEject(remounted) && shelfModel.ejectHold(remounted) == nil,
                "an earlier card's turbo copy called the card mounted now UNVERIFIED")
        shelfModel.volumes = [remounted]
        require(shelfModel.dumpedCardVolumes.isEmpty,
                "an earlier card's history made the card mounted now a dumped card")
        shelfModel.volumes = [shelfVolume]
        oldTurbo.phase = .copying
        if case .transferRunning = shelfModel.ejectHold(remounted) {} else {
            require(false, "a live transfer from before a replug no longer blocked eject")
        }
        oldTurbo.phase = .done
        if case .copiesUnverified = shelfModel.ejectHold(shelfVolume) {} else {
            require(false, "with no mount time the unverified run must still warn")
        }
        remounted.appearedAt = Date(timeIntervalSinceNow: -12 * 86_400)
        if case .copiesUnverified = shelfModel.ejectHold(remounted) {} else {
            require(false, "an unverified run of the card mounted now must still warn")
        }
        let oneDrive = Job(label: "ONE_DRIVE", sourcePath: shelfSource, destinations: [dest])
        oneDrive.phase = .done
        oneDrive.fullyVerified = true
        oneDrive.wipeBlockers = ["copies span only 1 known physical device(s); 2+ required"]
        shelfModel.jobs = [oneDrive]
        require(oneDrive.verdict == .verifiedKeepCard, "one-drive fixture is VERIFIED (keep card)")
        require(!shelfModel.canEject(shelfVolume),
                "a keep-card verdict still withholds one-click source eject")
        // A routine reason stays plain good news; anything else, including
        // a reason this build has never heard of, keeps KEEP CARD in amber.
        // Custody damage demotes SAFE to this same verdict, so this is what
        // stands between a damaged copy and a green badge.
        require(!oneDrive.verifiedNeedsAttention && oneDrive.verdictLine == "VERIFIED",
                "one drive is a clean VERIFIED")
        require(JobHeaderBand.offersCopyAgain(oneDrive), "a clean VERIFIED offers Copy Again, not a retry")
        for routine in ["picked files: this run copied chosen files, not a whole card",
                        "no consistent second source read this run",
                        "3 file(s) accepted on prior-generation trust on at least one destination without re-verification this run (--reverify-existing re-reads them)",
                        "SAFE TO WIPE needs verified copies on 2 separate drives; this run has 1. NAS doesn't count"] {
            oneDrive.wipeBlockers = [routine]
            require(!oneDrive.verifiedNeedsAttention, "routine reason read as a problem: \(routine)")
        }
        for serious in ["a later verification found damage in CARD: 1 failed",
                        "a previous custody check found damage; run Verify Existing Custody before wiping",
                        "a previous check found damage in a copy; run Verify Old Copies before clearing",
                        "source tree changed after the initial scan",
                        "2 source object(s) were not copied",
                        "full flush-to-media failed on at least one destination file",
                        "cache bypass failed on at least one destination write",
                        "no destination copy was fully read this run",
                        "a reason added by some later version"] {
            oneDrive.wipeBlockers = ["copies span only 1 known physical device(s); 2+ required", serious]
            require(oneDrive.verifiedNeedsAttention && oneDrive.verdictLine == "VERIFIED · KEEP CARD",
                    "a serious reason read as a clean VERIFIED: \(serious)")
            require(oneDrive.attentionBlockers == [serious], "the amber card must name \(serious)")
            require(!JobHeaderBand.offersCopyAgain(oneDrive), "a card needing attention keeps Retry: \(serious)")
        }
        oneDrive.wipeBlockers = ["copies span only 1 known physical device(s); 2+ required"]
        // The History row shows amber only for attention reasons.
        require(oneDrive.attentionBlockers.isEmpty, "a one-drive day must keep the History row quiet")
        require(Job.plainWipeBlocker(oneDrive.wipeBlockers[0]).hasPrefix("Only one separate drive"),
                "the one-drive reason reads in plain words")
        require(Job.plainWipeBlocker("2 source object(s) were not copied").hasPrefix("2 items"),
                "a count survives into the plain wording")
        require(Job.plainWipeBlocker("1 source object(s) were not copied").hasPrefix("1 item on"),
                "one item reads as one item")
        require(Job.plainWipeBlocker("a reason added by some later version") == "a reason added by some later version",
                "an unknown reason shows as written, never swallowed")
        // App-made reasons read in plain words too; the stored text is unchanged.
        require(Job.plainWipeBlocker("a later verification found damage in CARD: 1 failed")
                    == "A later check found damage in CARD. Keep the card.",
                "the later-damage reason names its folder in plain words")
        for earlier in ["a previous custody check found damage; run Verify Existing Custody before wiping",
                        "a previous check found damage in a copy; run Verify Old Copies before clearing"] {
            require(Job.plainWipeBlocker(earlier).hasPrefix("An earlier check found damage")
                        && Job.plainWipeBlocker(earlier).contains("Verify Old Copies"),
                    "the earlier-damage reason reads in plain words: \(earlier)")
        }
        for terminal in ["terminal verification did not authorize clearing",
                         "terminal verification did not authorize wiping"] {
            require(Job.plainWipeBlocker(terminal) == "This run's final checks didn't pass. Keep the card.",
                    "the terminal reason reads in plain words: \(terminal)")
        }
        require(Job.plainWipeBlocker("transfer interrupted before terminal verification").hasPrefix("Dumptruck quit"),
                "the interrupted reason reads in plain words")
        require(Job.plainWipeBlocker("picked files: this run copied chosen files, not a whole card")
                    == "Picked files, not a whole card.",
                "the picked-files reason reads in plain words")
        require(oneDrive.spokenResult == "ONE_DRIVE: verified",
                "VoiceOver reads the result in words, got \(oneDrive.spokenResult)")
        // The batch summary: one line once nothing is left running, and it
        // never reads as all-clear when a card didn't make it.
        func settled(_ label: String, verified: Bool, phase: JobPhase = .done,
                     blockers: [String] = []) -> Job {
            let job = Job(label: label, sourcePath: "/tmp/\(label)", destinations: [dest])
            job.phase = phase
            job.fullyVerified = verified
            job.wipeBlockers = blockers
            return job
        }
        let doneA = settled("DONE_A", verified: true)
        let doneB = settled("DONE_B", verified: true)
        doneB.phase = .copying
        shelfModel.jobs = [doneA, doneB]
        shelfModel.noteFinishedForAllDone(doneA)
        require(shelfModel.allDoneSummary == nil, "no summary while a card is still running")
        doneB.phase = .done
        shelfModel.noteFinishedForAllDone(doneB)
        require(shelfModel.allDoneSummary == AllDoneSummary(line: "Last run: 2 cards verified.", tone: .good),
                "two clean cards summarize as verified, got \(String(describing: shelfModel.allDoneSummary))")
        // Damage found later turns the same strip amber instead of leaving
        // an all-clear standing.
        doneA.custodyFailures["/Volumes/DEST"] = LaterVerification(
            date: Date(), folder: "/Volumes/DEST", passed: 0, failed: 1, missing: 0,
            new: 0, unverifiable: 0, chainProblems: 0)
        require(shelfModel.allDoneSummary?.tone == .attention,
                "later damage must change the batch line, got \(String(describing: shelfModel.allDoneSummary))")
        // One at a time: a queued card keeps the batch open, so the last
        // card's finish still reports the whole run.
        let serialA = settled("SERIAL_A", verified: true)
        let serialB = settled("SERIAL_B", verified: true, phase: .queued)
        shelfModel.jobs = [serialA, serialB]
        shelfModel.noteFinishedForAllDone(serialA)
        require(shelfModel.allDoneSummary == nil, "a queued card keeps the batch open")
        serialB.phase = .done
        shelfModel.noteFinishedForAllDone(serialB)
        require(shelfModel.allDoneSummary == AllDoneSummary(line: "Last run: 2 cards verified.", tone: .good),
                "a one-at-a-time batch still gets its summary")
        // Amber results reach the Dock and menu bar, and a clean retry of
        // the same card clears them.
        let amberRun = settled("AMBER_RUN", verified: true, blockers: ["source tree changed after the initial scan"])
        shelfModel.jobs = [amberRun]
        require(shelfModel.dockBadge(activeJobCount: 0) == "!"
                    && shelfModel.hudPresenceLine == "VERIFIED · KEEP CARD · AMBER_RUN",
                "an amber result must warn on the Dock and menu bar, got \(String(describing: shelfModel.hudPresenceLine))")
        let lone = settled("LONE", verified: true)
        shelfModel.jobs = [lone]
        shelfModel.noteFinishedForAllDone(lone)
        require(shelfModel.allDoneSummary == nil, "a single job gets no batch summary")
        let mixed = [settled("OK", verified: true),
                     settled("AMBER", verified: true, blockers: ["source tree changed after the initial scan"]),
                     settled("FAST", verified: false),
                     settled("BAD", verified: false, phase: .failed)]
        require(AllDoneSummary.from(mixed)
                    == AllDoneSummary(line: "Last run, 4 cards: 1 verified, 2 need a look, 1 failed.", tone: .failed),
                "got \(String(describing: AllDoneSummary.from(mixed)))")
        require(AllDoneSummary.from(Array(mixed.prefix(2)))?.tone == .attention,
                "an amber card keeps the summary amber")
        require(AppModel.showsNotificationsOffHint(off: true, notifyOnCompletion: true,
                                                   dismissed: false, hasLiveJobs: true),
                "denied notifications get the hint")
        for (on, dismissed, live) in [(false, false, true), (true, true, true), (true, false, false)] {
            require(!AppModel.showsNotificationsOffHint(off: true, notifyOnCompletion: on,
                                                        dismissed: dismissed, hasLiveJobs: live),
                    "the hint must stay quiet: \(on) \(dismissed) \(live)")
        }
        require(!AppModel.showsNotificationsOffHint(off: false, notifyOnCompletion: true,
                                                    dismissed: false, hasLiveJobs: true),
                "allowed notifications get no hint")
        // ejectState is the views' single read; it must give the same answer
        // as the gates it replaces, for every hold below.
        let ejectStateAgrees = { (what: String) in
            let state = shelfModel.ejectState(shelfVolume)
            require(state.oneClick == (shelfModel.canEject(shelfVolume)
                                       || shelfModel.ejectIsHarmless(shelfVolume))
                        && state.hold?.summary == shelfModel.ejectHold(shelfVolume)?.summary,
                    "ejectState disagrees with the eject gates for \(what)")
        }
        shelfModel.jobs = [oneDrive]
        ejectStateAgrees("a stale single-drive verdict")
        // Paths kept for drawing must never answer an eject: after a link
        // moves, the click resolves it again.
        let linkA = root.appendingPathComponent("link-target-a").path
        let link = root.appendingPathComponent("link-to-card").path
        try FileManager.default.createDirectory(atPath: linkA, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: linkA)
        require(!shelfModel.forDisplay { shelfModel.pathsOverlap(link, shelfRoot) }, "the link starts elsewhere")
        try FileManager.default.removeItem(atPath: link)
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: shelfRoot)
        require(shelfModel.pathsOverlap(link, shelfRoot), "an action must resolve the path again")
        shelfModel.refreshVolumes()
        require(shelfModel.forDisplay { shelfModel.pathsOverlap(link, shelfRoot) },
                "a drive change must drop the kept paths")
        shelfModel.volumes = [shelfVolume]
        // Ejecting after a verified copy only ends a read: one click, no
        // sheet (tester feedback, 2026-11-03).
        // This fixture has no live source session, so its verdict is stale:
        // the "keep the card" sheet stays. The current-verdict case is the
        // live one-click path.
        require(!shelfModel.isCurrentSourceVerdict(oneDrive)
                    && !shelfModel.ejectIsHarmless(shelfVolume),
                "a verified verdict that no longer covers the card keeps its eject sheet")
        if case .verifiedNotSafe(let job, true) = shelfModel.ejectHold(shelfVolume) {
            require(job === oneDrive, "the single-drive hold names the verified job")
            // A one-click eject of this card still says to keep it.
            require(shelfModel.ejectHold(shelfVolume)?.keepReminder
                        == "Verified to one drive only. Keep the card.",
                    "a one-drive card's eject tooltip lost its keep-the-card line")
        } else {
            require(false, "a card verified to one drive was not named as a single-drive hold")
        }
        oneDrive.wipeBlockers = ["no consistent second source read this run"]
        if case .verifiedNotSafe(_, false) = shelfModel.ejectHold(shelfVolume) {} else {
            require(false, "a verified card held for another blocker was not named as verified")
        }
        // Unknown topology ("span only 0") and a device count beside another
        // blocker are not "backed up to one drive".
        oneDrive.wipeBlockers = ["copies span only 0 known physical device(s); 2+ required"]
        if case .verifiedNotSafe(_, false) = shelfModel.ejectHold(shelfVolume) {} else {
            require(false, "unknown device topology was named a one-drive backup")
        }
        oneDrive.wipeBlockers = ["copies span only 1 known physical device(s); 2+ required",
                                 "full flush-to-media failed on at least one destination file"]
        if case .verifiedNotSafe(_, false) = shelfModel.ejectHold(shelfVolume) {} else {
            require(false, "a one-drive card with another blocker hid that blocker")
        }
        // The force-eject sheet lists these reasons in the card's plain words.
        for blocker in oneDrive.wipeBlockers + ["cache bypass failed on at least one destination verify read"] {
            let plain = Job.plainWipeBlocker(blocker)
            require(!plain.contains("flush-to-media") && !plain.contains("cache bypass")
                        && !plain.contains("physical device"),
                    "an eject-sheet reason kept the engine's words: \(plain)")
        }
        // Custody damage revokes SAFE but leaves fullyVerified standing; it
        // must never read as a proven copy with Eject on Return.
        oneDrive.wipeBlockers = ["copies span only 1 known physical device(s); 2+ required",
                                 "a later verification found damage in CARD: 1 failed"]
        ejectStateAgrees("custody damage")
        if case .custodyDamaged(let job) = shelfModel.ejectHold(shelfVolume) {
            require(job === oneDrive, "the custody hold names the damaged job")
        } else {
            require(false, "a copy found damaged later was named as verified")
        }
        // The blocker a later run carries forward is matched by its words too.
        oneDrive.wipeBlockers = ["copies span only 1 known physical device(s); 2+ required",
                                 "a previous check found damage in a copy; run Verify Old Copies before wiping"]
        if case .custodyDamaged = shelfModel.ejectHold(shelfVolume) {} else {
            require(false, "a carried-forward damage blocker was named as verified")
        }
        oneDrive.fullyVerified = false
        if case .copiesUnverified(_, true) = shelfModel.ejectHold(shelfVolume) {} else {
            require(false, "an UNVERIFIED source run lost its unverified warning")
        }
        require(!shelfModel.ejectIsHarmless(shelfVolume),
                "an unverified card must still ask before ejecting")
        ejectStateAgrees("an unverified card")
        oneDrive.fullyVerified = true
        oneDrive.safeToWipe = true
        oneDrive.wipeBlockers = []
        require(oneDrive.verdict == .safeToWipe, "stale-SAFE fixture is SAFE TO WIPE")
        if case .verdictNotCurrent = shelfModel.ejectHold(shelfVolume) {} else {
            require(false, "a SAFE verdict without live proof was not named as no longer current")
        }
        require(!shelfModel.ejectIsHarmless(shelfVolume),
                "a stale SAFE verdict keeps its eject warning")
        ejectStateAgrees("a stale SAFE verdict")
        // A SAFE whose post-verdict re-check of the copies is still running
        // is not "no longer covers this card" (Joshua, 2026-09-28).
        oneDrive.destinationCheckPending = true
        if case .destinationCheckPending(let job) = shelfModel.ejectHold(shelfVolume) {
            require(job === oneDrive, "the re-check hold names the SAFE job")
        } else {
            require(false, "a SAFE card still being re-checked was not named as pending")
        }
        require(!shelfModel.canEject(shelfVolume),
                "a pending re-check still withholds one-click source eject")
        oneDrive.destinationCheckPending = false
        shelfModel.jobs = []
        shelfModel.sourcePath = shelfSource
        if case .notOffloaded = shelfModel.ejectHold(shelfVolume) {} else {
            require(false, "a staged card that never ran was not named as not offloaded")
        }
        require(shelfModel.ejectHold(shelfVolume)?.keepReminder == nil,
                "a card never offloaded got a keep-the-card eject reminder")
        ejectStateAgrees("a card never offloaded")
        shelfModel.sourcePath = nil
        require(shelfModel.ejectHold(shelfVolume) == nil, "an ejectable drive carries no hold")
        ejectStateAgrees("an ejectable drive")

        // A retry queued behind waiting cards is inserted BELOW its own
        // older failure in display order. "Newest run" is creation order,
        // or the retry's SAFE could never become current (Joshua,
        // 2026-09-28).
        let olderFailure = Job(label: "ORDER", sourcePath: shelfSource, destinations: [dest])
        olderFailure.phase = .failed
        usleep(2_000)
        let newerRetry = Job(label: "ORDER", sourcePath: shelfSource, destinations: [dest])
        newerRetry.phase = .done
        shelfModel.jobs = [olderFailure, newerRetry]
        require(shelfModel.runsNewestFirst({ $0.sourcePath == shelfSource }).first === newerRetry,
                "a retry listed below its older failure must still count as the newest run")
        shelfModel.jobs = []

        // ---- R6-01: a receipt is discoverable with reports off (no HTML).
        let r6Dest = root.appendingPathComponent("R6_DEST").path
        let r6ReportDir = r6Dest + "/Reports/R6_NO_REPORT"
        try fm.createDirectory(atPath: r6ReportDir, withIntermediateDirectories: true)
        let r6Receipt = r6ReportDir + "/R6_NO_REPORT_offload_20260916_000000_000000_abcd1234.receipt.json"
        try Data("{}".utf8).write(to: URL(fileURLWithPath: r6Receipt))
        let r6Job = Job(label: "R6_NO_REPORT", sourcePath: source, destinations: [r6Dest])
        r6Job.laneRoots = [r6Dest + "/R6_NO_REPORT"]
        require(JobEvidenceParser.findReceiptURL(for: r6Job) == nil, "no pointer, no receipt")
        r6Job.receiptPath = r6Receipt
        require(JobEvidenceParser.findReceiptURL(for: r6Job)?.path == r6Receipt,
                "an engine-emitted receipt path is found without an HTML sibling")
        r6Job.receiptPath = root.appendingPathComponent("elsewhere.receipt.json").path
        require(JobEvidenceParser.findReceiptURL(for: r6Job) == nil,
                "a receipt pointer outside the job's report directories is refused")
        require(JobEvidenceParser.validatedReceiptPaths([r6Receipt], label: "R6_NO_REPORT",
                                                        destinations: [r6Dest], laneRoots: r6Job.laneRoots) == [r6Receipt],
                "receipt_paths from report_written validate")
        require(JobEvidenceParser.validatedReceiptPaths([r6ReportDir + "/x.html"], label: "R6_NO_REPORT",
                                                        destinations: [r6Dest], laneRoots: r6Job.laneRoots) == nil,
                "a non-receipt path is refused as a receipt")
        // ---- R7-01: a reports-off record survives the journal round trip.
        r6Job.receiptPath = r6Receipt
        r6Job.phase = .done
        r6Job.fullyVerified = true
        require(JobEvidenceParser.persistedArtifactPathsAreValid(
                    label: "R6_NO_REPORT", destinations: [r6Dest], laneRoots: r6Job.laneRoots,
                    reportPath: nil, reportPaths: [], manifestPaths: [], receiptPath: r6Receipt),
                "a standalone receipt inside the job's report directory is a valid persisted artifact")
        require(!JobEvidenceParser.persistedArtifactPathsAreValid(
                    label: "R6_NO_REPORT", destinations: [r6Dest], laneRoots: r6Job.laneRoots,
                    reportPath: nil, reportPaths: [], manifestPaths: [],
                    receiptPath: root.appendingPathComponent("elsewhere.receipt.json").path),
                "a receipt outside the report directories is still refused")
        let r7JournalURL = root.appendingPathComponent("r7-jobs.json")
        let r7Journal = JobJournal(url: r7JournalURL, historyLimit: 10)
        let r7Record = JobJournalRecord(job: r6Job, plan: nil)
        switch r7Journal.save(records: [r7Record]) {
        case .success: break
        case .failure(let error): fatalError("saving a reports-off record must succeed: \(error)")
        }
        guard case .loaded(let r7Doc) = JobJournal(url: r7JournalURL, historyLimit: 10).load() else {
            fatalError("a journal holding a reports-off record must load")
        }
        require(r7Doc.records.first?.receiptPath == r6Receipt && r7Doc.records.first?.reportPaths == nil,
                "the reloaded record keeps its receipt pointer and no report paths")
        let r7Restored = Job(label: "R6_NO_REPORT", sourcePath: source, destinations: [r6Dest])
        r7Restored.laneRoots = r6Job.laneRoots
        r7Restored.receiptPath = r7Doc.records.first?.receiptPath
        require(JobEvidenceParser.findReceiptURL(for: r7Restored)?.path == r6Receipt,
                "evidence is found again after the round trip")
        // ---- R7-02: a blocked recovery keeps the live phase in the journal.
        let r7Live = Job(label: "R7_LIVE", sourcePath: source, destinations: [r6Dest])
        r7Live.phase = .failed
        r7Live.markRestoredInterrupted()
        r7Live.unresolvedRecoveryPhase = JobPhase.reports.rawValue
        let r7LiveRecord = JobJournalRecord(job: r7Live, plan: nil)
        require(r7LiveRecord.phase == JobPhase.reports.rawValue && r7LiveRecord.interrupted == nil,
                "an unresolved recovery persists its live phase, not a terminal failure")
        r7Live.unresolvedRecoveryPhase = nil
        let r7SettledRecord = JobJournalRecord(job: r7Live, plan: nil)
        require(r7SettledRecord.phase == JobPhase.failed.rawValue && r7SettledRecord.interrupted == true,
                "a resolved interrupted record persists as failed")
        // A blocked recovery says what to do, and Check Again keeps it
        // blocked while a process carrying that run's token is alive, then
        // clears it once that process is gone. (A live record with no launch
        // plan cannot be saved or loaded, so it is not staged here.)
        let r7HeldJob = Job(label: "R7_HELD", sourcePath: source, destinations: [r6Dest])
        r7HeldJob.phase = .copying
        let r7HeldPlan = JournalLaunchPlan(
            src: source, rawRoots: [r6Dest], destinations: [r6Dest],
            args: ["-m", "dumptruck.cli", "offload", source, r6Dest, "--label", "R7_HELD", "--json"],
            enginePython: "/fixture-gone/.venv/bin/python", engineRoot: "/fixture-gone",
            sourceVolumeUUID: nil, rootVolumeUUIDs: [nil], sourceFileID: "1:2", rootFileIDs: ["3:4"],
            mirroredFolder: "", organizationFolder: "", cardLabel: "R7_HELD")
        let r7BlockedURL = root.appendingPathComponent("r7-blocked-jobs.json")
        switch JobJournal(url: r7BlockedURL, historyLimit: 10).save(records: [
            JobJournalRecord(job: r7HeldJob, plan: r7HeldPlan)]) {
        case .success: break
        case .failure(let error): fatalError("saving an interrupted record must succeed: \(error)")
        }
        // Not the engine, but it carries the run token, so recovery cannot
        // rule the run out. "; :" keeps sh from exec'ing sleep and dropping it.
        let r7Holder = Process()
        r7Holder.executableURL = URL(fileURLWithPath: "/bin/sh")
        r7Holder.arguments = ["-c", "sleep 60; :", "sh", "--gui-run-id", r7HeldJob.runID.uuidString]
        do { try r7Holder.run() } catch { fatalError("could not start the run-token holder: \(error)") }
        let r7Blocked = AppModel(journal: JobJournal(url: r7BlockedURL, historyLimit: 10))
        let r7Reason = r7Blocked.startBlockedReason ?? ""
        require(r7Reason.contains("R7_HELD") && r7Reason.contains("Check Again")
                    && !r7Reason.contains("resembled"),
                "a blocked recovery names the card and the next step: \(r7Reason)")
        r7Blocked.retryOrphanRecovery()
        let r7Held = r7Blocked.jobs.first { $0.label == "R7_HELD" }
        require(r7Blocked.orphanRecoveryError != nil && r7Held?.unresolvedRecoveryPhase != nil,
                "Check Again cleared a card it cannot rule out")
        require(r7Blocked.updateBlocker(verifying: false)?.contains("Check Again") == true,
                "an update cannot replace the engine of an unresolved transfer")
        r7Holder.terminate()
        r7Holder.waitUntilExit()
        r7Blocked.retryOrphanRecovery()
        require(r7Held?.unresolvedRecoveryPhase == nil && r7Blocked.orphanRecoveryError == nil,
                "Check Again did not clear a card whose engine is gone")
        require(r7Blocked.updateBlocker(verifying: false) == nil,
                "the update remains blocked after recovery resolved")
        require(r7Blocked.startBlockedReason?.contains("Check Again") != true,
                "Start still asked for Check Again after it cleared: "
                + String(describing: r7Blocked.startBlockedReason))

        // ---- R3-01: current wipe authority dies with its destinations.
        //      The job card keeps its SAFE receipt; the rail echo, one-click
        //      eject, Dock checkmark and notification action all read
        //      isCurrentSourceVerdict, which must fail closed once a lane
        //      unmounts (removed here) or a copied file under it changes.
        require(model.assign(r3Source, as: .source), "stage the round-3 source")
        model.inspectionError = nil
        func safeJob() -> Job {
            let job = Job(label: "R3_SAFE", sourcePath: r3Source, destinations: [r3DestA, r3DestB],
                          sourceAssignmentID: model.sourceAssignmentID)
            job.phase = .done
            job.fullyVerified = true
            job.safeToWipe = true
            job.physicalDevices = 2
            job.filesTotal = 1
            job.verifiedFileHashes = ["clip.mov": 0x05932ea46db59068]
            job.laneRoots = [r3DestA + "/R3_SAFE", r3DestB + "/R3_SAFE"]
            return job
        }
        let swappedCase = safeJob()
        swappedCase.launchPlanSnapshot = JournalLaunchPlan(
            src: r3Source, rawRoots: [r3DestA, r3DestB], destinations: [r3DestA, r3DestB],
            args: ["-m", "dumptruck.cli", "offload", r3Source, r3DestA, r3DestB, "--label", "R3_SAFE", "--json"],
            enginePython: "/fixture/.venv/bin/python", engineRoot: "/fixture", sourceVolumeUUID: nil,
            rootVolumeUUIDs: [nil, nil], sourceFileID: "1:2",
            rootFileIDs: ["3:4", "5:6"],
            mirroredFolder: "", organizationFolder: "", cardLabel: "R3_SAFE")
        model.jobs = [swappedCase]
        require(!model.armDestinationAuthority(for: swappedCase)
                && swappedCase.destinationAuthorityWithdrawn?.contains("a destination drive changed") == true,
                "a replaced destination must not become current even if its files match")
        let unmountCase = safeJob()
        model.jobs = [unmountCase]
        require(!model.isCurrentSourceVerdict(unmountCase), "a SAFE receipt alone grants no live destination authority")
        require(model.armDestinationAuthority(for: unmountCase), "destination watchers arm on both lanes")
        for _ in 0..<100 where unmountCase.destinationCheckPending || !model.destinationWatchersReady(for: unmountCase) {
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        require(model.isCurrentSourceVerdict(unmountCase), "checked destinations make the verdict current, ready=\(model.destinationWatchersReady(for: unmountCase)), withdrawn=\(unmountCase.destinationAuthorityWithdrawn ?? "nil"), assignment=\(String(describing: unmountCase.sourceAssignmentID))/\(String(describing: model.sourceAssignmentID)), journal=\(model.journalError ?? "nil")")
        require(model.latestCurrentSafeVerdict == .safeToWipe, "the Dock checkmark source sees the current SAFE verdict")
        require(model.latestCurrentSafeJob === unmountCase
                    && model.hudPresenceLine == "\(Job.Verdict.safeToWipe.displayLine) · \(unmountCase.label)",
                "the menu bar names the card behind a SAFE verdict")
        // Exercise the serialized eject's last check without running diskutil.
        let queuedVolume = Volume(path: r3Source, name: "R3", isEjectable: true, isExternal: true,
                                  isLocal: true, totalBytes: nil, freeBytes: nil)
        model.volumes = [queuedVolume]
        let queuedIdentity = AppModel.mountIdentity(queuedVolume)
        let queuedApproval = AppModel.EjectApproval.currentSource(unmountCase.id)
        require(model.queuedEjectRefusal(queuedVolume, identity: queuedIdentity, approval: queuedApproval) == nil,
                "automatic eject refused a current SAFE job")
        try fm.removeItem(atPath: r3DestB)   // the cable-pull stand-in
        model.refreshVolumes()
        model.volumes = [queuedVolume]
        require(model.queuedEjectRefusal(queuedVolume, identity: queuedIdentity, approval: queuedApproval) != nil,
                "automatic eject ignored a copy removed while waiting")
        require(!model.isCurrentSourceVerdict(unmountCase),
                "a destination that is gone withdraws current wipe authority")
        // The fixture deletes a folder on the boot disk: nothing was
        // ejected, so it is the red "missing" case, not the amber one.
        require(unmountCase.destinationAuthorityWithdrawn?.contains("missing after verification") == true,
                "the withdrawal names the missing destination: \(unmountCase.destinationAuthorityWithdrawn ?? "nil")")
        require(!unmountCase.destinationAuthorityWithdrawnByEjection
                    && unmountCase.ejectedDestinationName == nil,
                "a deleted lane folder is a change, not an ejected drive")
        require(unmountCase.verdictLine == VerdictBadge.attentionLine,
                "a missing copy still reads SAFE TO CLEAR: \(unmountCase.verdictLine)")
        require(unmountCase.verdict == .safeToWipe, "the historical verdict stays what the run proved")
        require(model.latestCurrentSafeVerdict == nil, "the Dock checkmark source reads no current SAFE verdict")
        require(unmountCase.messages.contains { $0.text.contains("current clearing permission withdrawn") },
                "the job records why authority went")
        try fm.createDirectory(atPath: r3DestB + "/R3_SAFE", withIntermediateDirectories: true)
        try Data("clip".utf8).write(to: URL(fileURLWithPath: r3DestB + "/R3_SAFE/clip.mov"))
        model.refreshVolumes()
        require(!model.isCurrentSourceVerdict(unmountCase), "a remount does not restore withdrawn authority")
        require(!model.armDestinationAuthority(for: unmountCase), "a withdrawn job cannot be re-armed")

        func armAndWait(_ job: Job, _ what: String) async throws {
            model.jobs = [job]
            require(model.armDestinationAuthority(for: job), "destination watchers arm for \(what)")
            for _ in 0..<50 where !model.destinationWatchersReady(for: job) {
                try await Task.sleep(nanoseconds: 100_000_000)
            }
            require(model.destinationWatchersReady(for: job),
                    "watchers take their baseline for \(what), withdrawn=\(job.destinationAuthorityWithdrawn ?? "nil"), sourceChanged=\(model.sourceChangedSinceVerification)")
            require(model.isCurrentSourceVerdict(job), "\(what) starts current")
        }
        func waitForWithdrawal(_ job: Job) async throws -> Bool {
            for _ in 0..<50 {   // FSEvents latency is 0.2 s; allow 10 s
                try await Task.sleep(nanoseconds: 200_000_000)
                if job.destinationAuthorityWithdrawn != nil { return true }
            }
            return false
        }
        let mutationCase = safeJob()
        try await armAndWait(mutationCase, "the mutation case")
        // Finder litter under a lane is not damage. These two waits are fixed,
        // so a late event can pass them; JUDGE_LANE above pins the same rules
        // without waiting.
        try Data("finder".utf8).write(to: URL(fileURLWithPath: r3DestA + "/R3_SAFE/.DS_Store"))
        try await Task.sleep(nanoseconds: 1_500_000_000)
        require(model.isCurrentSourceVerdict(mutationCase),
                "a .DS_Store written into a lane does not withdraw authority")
        // Opening a clip stamps a last-used xattr (ctime moves, bytes do not).
        let clipA = r3DestA + "/R3_SAFE/clip.mov"
        let stamp = Data("2026".utf8)
        let xattrResult = stamp.withUnsafeBytes { raw in
            setxattr(clipA, "com.apple.lastuseddate#PS", raw.baseAddress, raw.count, 0, 0)
        }
        require(xattrResult == 0, "fixture: xattr written")
        try await Task.sleep(nanoseconds: 1_500_000_000)
        require(model.isCurrentSourceVerdict(mutationCase),
                "a metadata-only xattr on a copied clip does not withdraw authority")
        // A copied file rewritten in place does.
        var oldStat = stat()
        require(lstat(clipA, &oldStat) == 0, "fixture stat")
        try Data("clop".utf8).write(to: URL(fileURLWithPath: clipA))
        var oldTimes = [oldStat.st_atimespec, oldStat.st_mtimespec]
        require(utimensat(AT_FDCWD, clipA, &oldTimes, 0) == 0, "fixture restores exact mtime")
        let rewriteWithdrawn = try await waitForWithdrawal(mutationCase)
        require(rewriteWithdrawn, "a rewritten copied file withdraws current wipe authority")
        require(mutationCase.destinationAuthorityWithdrawn?.contains("changed after verification") == true,
                "the withdrawal names the change: \(mutationCase.destinationAuthorityWithdrawn ?? "nil")")
        require(mutationCase.verdict == .safeToWipe, "the receipt is history, not permission")
        require(mutationCase.verdictLine == VerdictBadge.attentionLine,
                "a changed copy still reads SAFE TO CLEAR: \(mutationCase.verdictLine)")
        // A change between the verdict and baseline cannot become the new truth.
        let preBaselineCase = safeJob()
        model.jobs = [preBaselineCase]
        require(model.armDestinationAuthority(for: preBaselineCase), "arm over the corrupt copied file")
        let baselineWithdrawn = try await waitForWithdrawal(preBaselineCase)
        require(baselineWithdrawn, "the baseline must reject bytes that differ from engine evidence")
        try Data("clip".utf8).write(to: URL(fileURLWithPath: clipA))
        // A file that appears inside a lane is a change too.
        let additionCase = safeJob()
        try await armAndWait(additionCase, "the addition case")
        try Data("extra".utf8).write(to: URL(fileURLWithPath: r3DestB + "/R3_SAFE/extra.mov"))
        let additionWithdrawn = try await waitForWithdrawal(additionCase)
        require(additionWithdrawn, "a file appearing inside a lane withdraws current wipe authority")
        // A superseding run for the same card releases the older watchers.
        try fm.removeItem(atPath: r3DestB + "/R3_SAFE/extra.mov")
        let supersededCase = safeJob()
        try await armAndWait(supersededCase, "the superseded case")
        // Moving on from a finished SAFE card keeps its verdict: the watch
        // moves to a post-terminal session instead of being dropped, so an
        // untouched card never reads "verify again" (Joshua, 2026-09-28).
        model.clearSource()
        require(model.sourcePath == nil, "the rail is clear")
        require(model.destinationWatchersReady(for: supersededCase),
                "a handed-off SAFE card keeps its destination watchers")
        require(model.isCurrentSourceVerdict(supersededCase),
                "a SAFE card the operator moved on from stays current")
        require(model.ejectHold(Volume(path: r3Source, name: "R3", isEjectable: true,
                                       isExternal: true, totalBytes: nil, freeBytes: nil)) == nil,
                "and keeps its one-click eject")
        // The handed-off watch is still a watch: a write to the card ends it.
        let touched = r3Source + "/handoff-touch.txt"
        try Data("x".utf8).write(to: URL(fileURLWithPath: touched))
        var handoffRetired = false
        for _ in 0..<50 {   // FSEvents latency is 0.2 s; allow 10 s
            try await Task.sleep(nanoseconds: 200_000_000)
            if !model.isCurrentSourceVerdict(supersededCase) { handoffRetired = true; break }
        }
        require(handoffRetired, "a write to a handed-off card retires its verdict")
        require(VerdictBadge(job: supersededCase,
                             liveClearanceNote: model.liveClearanceNote(for: supersededCase)).line
                    == VerdictBadge.attentionLine,
                "the job and arcade badge must withdraw SAFE after a write to the card")
        require(!model.destinationWatchersReady(for: supersededCase),
                "retiring the handed-off verdict releases its destination watchers")
        try fm.removeItem(atPath: touched)
        // Let the cleanup event settle before staging this fixture again.
        // Otherwise its delayed delivery invalidates the next assignment.
        try await Task.sleep(nanoseconds: 1_500_000_000)

        // Ejected vs changed decides wording only. A lane under /Volumes whose
        // drive is no longer mounted was ejected; a lane folder missing from a
        // drive that is still mounted, or anywhere off /Volumes, changed.
        require(AppModel.destinationDriveIsGone("/Volumes/BACKUP_B/A001",
                                                mountedVolumePaths: ["/", "/Volumes/CARD"]),
                "a lane on an unmounted drive reads as ejected")
        require(!AppModel.destinationDriveIsGone("/Volumes/BACKUP_B/A001",
                                                 mountedVolumePaths: ["/", "/Volumes/BACKUP_B"]),
                "a lane missing from a mounted drive is not an ejection")
        require(AppModel.destinationDriveIsGone("/Volumes/BACKUP_B_2/A001",
                                                mountedVolumePaths: ["/Volumes/BACKUP_B"]),
                "a mounted drive whose name only shares a prefix does not count")
        require(!AppModel.destinationDriveIsGone(r3DestA + "/R3_SAFE", mountedVolumePaths: []),
                "a folder off /Volumes is never an ejected drive")
        let ejectedJob = safeJob()
        ejectedJob.withdrawDestinationAuthority("destination BACKUP_B/R3_SAFE is no longer mounted",
                                                root: "/Volumes/BACKUP_B/R3_SAFE", ejected: true)
        require(ejectedJob.ejectedDestinationName == "BACKUP_B",
                "the ejected-drive wording names the drive")
        require(ejectedJob.verdict == .safeToWipe && ejectedJob.destinationAuthorityWithdrawn != nil,
                "an ejection withdraws authority exactly like a change")
        // A wrap-time eject keeps the historical words beside the amber line.
        require(ejectedJob.verdictLine == Job.Verdict.safeToWipe.displayLine,
                "an ejected drive turned the historical SAFE words into KEEP CARD")
        checkTextSizes()
        checkArcadeControls()
        // The Dump Yard sheet covers the job card, so it repeats the keep-card
        // qualifiers. A routine eject stays a quiet line, not an alarm row.
        let arcadeClean = safeJob()
        let arcadeFolders = safeJob()
        arcadeFolders.safeToWipe = false
        arcadeFolders.physicalDevices = 0
        arcadeFolders.copiesOnSourceDisk = 2
        require(ArcadeJobStatus.qualifier(arcadeFolders) == "Keep the card. Both folders are on the source disk.",
                "the arcade must warn when neither copy is independent of the source")
        let staleNote = model.liveClearanceNote(for: supersededCase)
        require(staleNote != nil
                && ArcadeJobStatus.qualifier(supersededCase, liveClearanceNote: staleNote) == staleNote,
                "the arcade must explain a changed source just like its job card")
        require(!ArcadeJobStatus.needsAlarmRow(arcadeClean) && ArcadeJobStatus.qualifier(arcadeClean) == nil,
                "a clean SAFE job needs no arcade alarm row or qualifier")
        arcadeClean.destinationCheckPending = true
        require(ArcadeJobStatus.qualifier(arcadeClean) == VerdictBadge.checkingLine,
                "the arcade says keep the card while the copies are re-checked")
        arcadeClean.withdrawDestinationAuthority("a copied file changed")
        require(ArcadeJobStatus.needsAlarmRow(arcadeClean)
                && ArcadeJobStatus.qualifier(arcadeClean)?.hasPrefix("Clearing is no longer safe") == true,
                "a withdrawn SAFE gets an arcade alarm row and a keep-card line")
        require(!ArcadeJobStatus.needsAlarmRow(ejectedJob)
                && ArcadeJobStatus.qualifier(ejectedJob)?.hasPrefix("BACKUP_B was ejected") == true,
                "a routine eject is a quiet qualifier, not an alarm row")
        let arcadeDamaged = safeJob()
        arcadeDamaged.safeToWipe = false
        arcadeDamaged.custodyFailures[arcadeDamaged.laneRoots[0]] = LaterVerification(
            date: Date(), folder: arcadeDamaged.laneRoots[0], passed: 0, failed: 1,
            missing: 0, new: 0, unverifiable: 0, chainProblems: 0)
        require(ArcadeJobStatus.needsAlarmRow(arcadeDamaged)
                && ArcadeJobStatus.qualifier(arcadeDamaged)?.hasPrefix("A later check found a damaged copy") == true,
                "a custody failure gets an arcade alarm row and a keep-card line")
        let arcadeFailed = safeJob()
        arcadeFailed.phase = .failed
        require(ArcadeJobStatus.alarmPick([arcadeDamaged, arcadeFailed], statusID: nil) === arcadeFailed,
                "an older failure outranks a newer keep-card note in the arcade alarm row")
        require(ArcadeJobStatus.alarmPick([arcadeFailed, arcadeDamaged], statusID: arcadeFailed.id) === arcadeDamaged,
                "the arcade alarm row skips the job already in the status row")

        // A staged card that unmounts takes its destination watchers with
        // it. A leftover watcher withdrew authority later, when the backup
        // drives were ejected at wrap, and painted the earlier SAFE card red
        // (Joshua, 2026-09-28).
        require(model.assign(r3Source, as: .source), "re-stage the round-3 source")
        model.inspectionError = nil
        let unmountedCardCase = safeJob()
        try await armAndWait(unmountedCardCase, "the unmounted-card case")
        let r3SourceAside = r3Root + "/R3_CARD_ASIDE"
        model.inspecting = true
        model.lastSetupError = "Cannot use this source: x"
        try fm.moveItem(atPath: r3Source, toPath: r3SourceAside)   // the card unmounts
        model.refreshVolumes()
        require(model.sourcePath == nil, "an unmounted card leaves the source rail")
        require(!model.inspecting && model.lastSetupError == nil && model.label.isEmpty,
                "an unmounted card left its read flag, refusal or name on the bench")
        require(!model.destinationWatchersReady(for: unmountedCardCase),
                "an unmounted card releases its destination watchers")
        let r3DestAAside = r3Root + "/R3_DEST_A_ASIDE"
        try fm.moveItem(atPath: r3DestA, toPath: r3DestAAside)     // then a backup drive goes
        model.refreshVolumes()
        // A bounded wait: once a watcher is released there is no event to
        // wait for, so this only catches a callback within a second.
        try await Task.sleep(nanoseconds: 1_000_000_000)          // any late FSEvents callback
        require(unmountedCardCase.destinationAuthorityWithdrawn == nil,
                "a released watcher cannot withdraw a gone card's verdict: \(unmountedCardCase.destinationAuthorityWithdrawn ?? "nil")")
        try fm.moveItem(atPath: r3DestAAside, toPath: r3DestA)
        try fm.moveItem(atPath: r3SourceAside, toPath: r3Source)
        model.terminateAllEngines()
    }
}
