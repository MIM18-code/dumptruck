import Foundation

enum TerminalJournalCheck {

@inline(__always)
static func require(_ condition: @autoclosure () -> Bool, _ message: String) {
    guard condition() else { fatalError(message) }
}

    /// Overlapped verify: file B starts copying before file A's file_done.
    /// The displayed total must never fall at that boundary (round 9, F1).
    @MainActor
    static func checkOverlapProgressNeverFalls() {
        let job = Job(label: "OVERLAP", sourcePath: "/tmp/overlap-card",
                      destinations: ["/tmp/overlap-a", "/tmp/overlap-b"])
        var shown: [Int64] = []
        func feed(_ event: [String: Any]) {
            require(AppModel.apply(event: event, to: job), "\(event["event"] ?? "?") was rejected")
            shown.append(job.displayedBytesDone)
        }
        feed(["event": "job_started", "bytes": 300, "files": 2,
              "destinations": ["/tmp/overlap-a", "/tmp/overlap-b"]])
        feed(["event": "file_started", "path": "A.mov"])
        feed(["event": "file_progress", "path": "A.mov", "done": 200])
        feed(["event": "file_started", "path": "B.mov"])
        feed(["event": "file_progress", "path": "B.mov", "done": 10])
        feed(["event": "file_done", "path": "A.mov", "bytes": 200, "outcome": "verified",
              "status": ["/tmp/overlap-a": "verified", "/tmp/overlap-b": "verified"]])
        feed(["event": "file_progress", "path": "B.mov", "done": 100])
        feed(["event": "file_done", "path": "B.mov", "bytes": 100, "outcome": "verified",
              "status": ["/tmp/overlap-a": "verified", "/tmp/overlap-b": "verified"]])
        require(zip(shown, shown.dropFirst()).allSatisfy { $0 <= $1 },
                "displayed progress fell at a file boundary: \(shown)")
        require(shown[4] == 210, "A's copied bytes must still count while it verifies: \(shown)")
        require(job.displayedBytesDone == 300 && job.fraction == 1.0,
                "finished job must show every byte: \(shown)")
    }

    @MainActor
    static func checkWithdrawalAfterFileDone() {
        let a = "/tmp/a/CARD", b = "/tmp/b/CARD"
        let job = Job(label: "CARD", sourcePath: "/tmp/card", destinations: ["/tmp/a", "/tmp/b"])
        func apply(_ event: [String: Any]) -> Bool { AppModel.apply(event: event, to: job) }
        require(apply(["event": "job_started", "bytes": 10, "files": 2,
                       "destinations": [a, b]]), "job start")
        for path in ["A.mov", "B.mov"] {
            require(apply(["event": "file_done", "path": path, "bytes": 5, "outcome": "verified",
                           "status": [a: "verified", b: "verified"]]), "file done")
        }
        require(job.filesCopied == 2 && job.destProgress[a]?.filesVerified == 2, "initial counts")
        for (root, outcome) in [(a, "verified"), (b, "failed")] {
            require(apply(["event": "file_failed", "path": "A.mov", "error": "missing",
                           "withdrawn": ["root": root, "status": "verified", "bytes": Int64(5), "outcome": outcome]]),
                    "loss of one file was rejected")
        }
        require(job.filesCopied == 1 && job.filesFailed == 1 && job.destProgress[b]?.filesFailed == 1,
                "one file lost on two drives must only count once")
        var end: [String: Any] = ["event": "offload_complete", "protocol": 3, "ok": false,
                                  "fully_verified": false, "safe_to_wipe_source": false,
                                  "invalidated_destinations": ["/tmp/unknown"]]
        require(!apply(end) && !job.sawOffloadComplete, "foreign lane accepted")
        end["invalidated_destinations"] = [a]
        require(apply(end), "late withdrawal rejected")
        let saved = JobJournalRecord(job: job, plan: nil)
        require(saved.filesCopied == 0 && saved.filesSkipped == 0 && saved.filesFailed == 2,
                "saved progress kept withdrawn files")
        require(saved.destinationSummary[a]?.filesFailed == 2 && saved.destinationSummary[a]?.bytesVerified == 0
                && saved.destinationSummary[b]?.filesVerified == 1 && saved.destinationSummary[b]?.bytesVerified == 5,
                "late withdrawal should affect only the damaged volume")
    }

    /// job_done carries only the first errors of a large failing card; the
    /// app says how many more the receipt holds.
    @MainActor
    static func checkCappedJobDoneSaysHowManyMore() {
        let job = Job(label: "CAPPED", sourcePath: "/tmp/capped-card",
                      destinations: ["/tmp/capped-a"])
        require(AppModel.apply(event: ["event": "job_done", "fully_verified": false,
                                       "errors": ["A.mov failed", "B.mov failed"],
                                       "errors_total": 5000,
                                       "warnings": ["W1"], "warnings_total": 3], to: job),
                "capped job_done was rejected")
        let texts = job.messages.map(\.text)
        require(texts.contains("4998 more errors are listed in the receipt.")
                    && texts.contains("2 more warnings are listed in the receipt."),
                "capped job_done did not say how many more: \(texts)")
        let plain = Job(label: "PLAIN", sourcePath: "/tmp/plain-card",
                        destinations: ["/tmp/plain-a"])
        require(AppModel.apply(event: ["event": "job_done", "fully_verified": false,
                                       "errors": ["A.mov failed"], "errors_total": 1,
                                       "warnings": []], to: plain),
                "uncapped job_done was rejected")
        require(!plain.messages.contains { $0.text.contains("listed in the receipt") },
                "an uncapped job_done added a 'more' line")
    }

    /// A drive that cannot be read back is not a checksum mismatch, and a
    /// name collision says which of its causes happened.
    @MainActor
    static func checkFileProblemLinesNameTheCause() {
        let readFault = AppModel.fileProblemLine(event: "verification_failed", path: "A.mov",
                                                 destination: "/d", detail: "Input/output error")
        require(readFault.contains("couldn't read back") && !readFault.contains("did not match"),
                "a read-back fault read as a mismatch: \(readFault)")
        let mismatch = AppModel.fileProblemLine(event: "verification_failed", path: "A.mov",
                                                destination: "/d", detail: nil)
        require(mismatch.contains("did not match the card"), "mismatch wording lost: \(mismatch)")
        let race = AppModel.fileProblemLine(event: "name_collision", path: "A.mov",
                                            destination: "/d", detail: nil, reason: "race")
        let unreadable = AppModel.fileProblemLine(event: "name_collision", path: "A.mov",
                                                  destination: "/d", detail: nil,
                                                  reason: "unreadable")
        let noName = AppModel.fileProblemLine(event: "name_collision", path: "A.mov",
                                              destination: "/d", detail: nil)
        require(race.contains("appeared there") && unreadable.contains("could not be read")
                    && noName.contains("could not be saved beside it")
                    && !race.contains("beside") && !unreadable.contains("beside"),
                "name collision lines do not match their cause: \([race, unreadable, noName])")
        let changed = AppModel.fileProblemLine(
            event: "file_failed", path: "A.mov", destination: nil,
            detail: "A.mov changed on the card after Dumptruck listed it (still recording, "
                + "or rewritten by the camera). Run the offload again once the camera is done.")
        require(changed.hasPrefix("A.mov changed on the card") && !changed.contains("could not be copied"),
                "a file still changing on the card was not shown as the engine said it: \(changed)")
    }

    /// The SAFE proof line states the engine's read count, never a fixed
    /// "read twice": the default run reads the card once (K015).
    @MainActor
    static func checkSourceReadCountFromAttestation() {
        for count in [1, 2, nil] as [Int?] {
            let job = Job(label: "READS", sourcePath: "/tmp/reads-card",
                          destinations: ["/tmp/reads-a", "/tmp/reads-b"])
            var event: [String: Any] = ["event": "attestation", "safe_to_wipe_source": true,
                                        "source_scope": "whole_volume",
                                        "eligible_for_approval": true,
                                        "source_disk_identified": true, "source_fd_nocache": true,
                                        "write_fd_nocache": true, "verify_fd_nocache": true,
                                        "destination_readback": true,
                                        "safe_to_wipe_blockers": [] as [String],
                                        "distinct_physical_devices": 2]
            if let count { event["source_read_count"] = count }
            require(AppModel.apply(event: event, to: job), "attestation was rejected")
            require(job.sourceReadCount == count,
                    "source_read_count \(String(describing: count)) decoded as \(String(describing: job.sourceReadCount))")
        }
        let flush = "flushed to media"
        require(JobHeaderBand.proofLine(devices: 2, readCount: 1, flush: flush)
                    == "2 physical devices, card read once, flushed to media",
                "one read was not shown as once")
        require(JobHeaderBand.proofLine(devices: 2, readCount: 2, flush: flush)
                    == "2 physical devices, card read twice, flushed to media",
                "two reads were not shown as twice")
        for unknown in [nil, 0] as [Int?] {
            let line = JobHeaderBand.proofLine(devices: 2, readCount: unknown, flush: flush)
            require(!line.contains("read"), "an unknown read count made a claim: \(line)")
        }
    }

    @MainActor
    static func checkSourceScope() {
        let job = Job(label: "DCIM", sourcePath: "/tmp/CARD/DCIM", destinations: ["/tmp/A", "/tmp/B"])
        let proof: [String: Any] = [
            "event": "attestation", "safe_to_wipe_source": true,
            "source_scope": "whole_volume", "eligible_for_approval": true,
            "source_disk_identified": true, "source_fd_nocache": true,
            "write_fd_nocache": true, "verify_fd_nocache": true, "destination_readback": true,
            "safe_to_wipe_blockers": [] as [String], "distinct_physical_devices": 2,
        ]
        for scope in [nil, "folder", "picked_files", "unknown"] as [String?] {
            var event = proof
            event["source_scope"] = scope
            require(!AppModel.apply(event: event, to: job), "a partial or unknown scope granted clearance")
        }
        for key in ["source_fd_nocache", "source_disk_identified", "write_fd_nocache",
                    "verify_fd_nocache", "destination_readback", "eligible_for_approval"] {
            for invalid in [nil, false, 1] as [Any?] {
                var event = proof
                event[key] = invalid
                require(!AppModel.apply(event: event, to: job) && !job.sawAttestation,
                        "a missing or invalid proof field granted clearance: \(key)")
            }
        }
        require(Job.plainWipeBlocker("cache bypass failed on at least one source read")
                    .contains("reconnect it"), "the source read failure was blamed on a backup drive")
        let card = Job(label: "CARD", sourcePath: "/tmp/CARD", destinations: ["/tmp/A", "/tmp/B"])
        require(AppModel.apply(event: proof, to: card) && !card.safeToWipe,
                "an attestation must wait for the transfer to finish")
        var withdrawn = proof
        withdrawn["safe_to_wipe_source"] = false
        withdrawn["eligible_for_approval"] = false
        withdrawn["safe_to_wipe_blockers"] = ["source tree changed after the initial scan"]
        require(AppModel.apply(event: withdrawn, to: card)
                && !AppModel.apply(event: proof, to: card)
                && AppModel.apply(event: ["event": "offload_complete", "ok": true,
                                          "fully_verified": true, "safe_to_wipe_source": false,
                                          "protocol": 3], to: card)
                && card.pendingSafeToWipe == false,
                "the last manifest or report check must be able to withdraw clearance permanently")
        let shared = Job(label: "CARD", sourcePath: "/tmp/CARD", destinations: ["/tmp/A", "/tmp/B", "/tmp/C"])
        var three = proof
        three["distinct_physical_devices"] = 3
        var end: [String: Any] = ["event": "offload_complete", "ok": true, "fully_verified": true,
                                  "safe_to_wipe_source": true, "protocol": 3, "distinct_physical_devices": 1]
        require(AppModel.apply(event: three, to: shared) && !AppModel.apply(event: end, to: shared),
                "one remaining drive must not clear a card")
        end["distinct_physical_devices"] = 2
        require(AppModel.apply(event: end, to: shared) && shared.physicalDevices == 2,
                "a share that stopped counting still showed as an independent backup")
        let blocker = "selected folder: this run copied a folder, not a whole card"
        require(AppModel.apply(event: ["event": "attestation", "safe_to_wipe_source": false,
                                       "source_scope": "folder", "safe_to_wipe_blockers": [blocker],
                                       "copies_on_source_disk": 1, "distinct_physical_devices": 1], to: job),
                "the folder result was rejected")
        job.phase = .done
        job.fullyVerified = true
        require(job.verdict == .verifiedKeepCard && job.isFolderOffload && !job.verifiedNeedsAttention
                && job.verdictLine == Job.folderVerifiedLine && job.copiesOnSourceDisk == 1,
                "a verified folder must keep the card without reporting damage")
        require(Job.plainWipeBlocker(blocker) == "Only the selected folder was copied. Keep the card.",
                "the folder reason did not identify the scope")
        let record = JobJournalRecord(job: job, plan: nil)
        require(HistoryExport.fields(for: record)[8] == Job.folderVerifiedLine
                && HistoryExport.fields(for: record)[9] == "false" && record.copiesOnSourceDisk == 1,
                "folder scope or source-disk count disappeared in history")
    }

    @MainActor
    static func run() throws {
        checkOverlapProgressNeverFalls()
        checkWithdrawalAfterFileDone()
        checkCappedJobDoneSaysHowManyMore()
        checkFileProblemLinesNameTheCause()
        checkSourceReadCountFromAttestation()
        checkSourceScope()
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("dumptruck-terminal-journal-check-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let source = root.appendingPathComponent("CARD").path
        let rawA = root.appendingPathComponent("DEST_A").path
        let rawB = root.appendingPathComponent("DEST_B").path
        let destinationA = rawA + "/SHOW/Raws/DUMPTRUCK_TEST/Raws"
        let destinationB = rawB + "/SHOW/Raws/DUMPTRUCK_TEST/Raws"
        try FileManager.default.createDirectory(atPath: source, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: rawA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: rawB, withIntermediateDirectories: true)
        let engineRoot = root.appendingPathComponent("engine").path
        try FileManager.default.createDirectory(atPath: engineRoot + "/.venv/bin",
                                                 withIntermediateDirectories: true)

        let job = Job(label: "DCIM", sourcePath: source,
                      destinations: [destinationA, destinationB])
        let plan = JournalLaunchPlan(
            src: source,
            rawRoots: [rawA, rawB],
            destinations: [destinationA, destinationB],
            args: ["-m", "dumptruck.cli", "offload", source, destinationA, destinationB,
                   "--label", "DCIM", "--json"],
            enginePython: engineRoot + "/.venv/bin/python",
            engineRoot: engineRoot,
            sourceVolumeUUID: "source-uuid",
            rootVolumeUUIDs: ["a-uuid", "b-uuid"],
            sourceFileID: "1:2",
            rootFileIDs: ["3:4", "5:6"],
            mirroredFolder: "SHOW",
            organizationFolder: "Raws/DUMPTRUCK_TEST/Raws",
            cardLabel: "DCIM")
        job.launchPlanSnapshot = plan

        let laneA = destinationA + "/DCIM"
        let laneB = destinationB + "/DCIM"
        let manifestPaths = [
            laneA + "/ascmhl/0001_DCIM_20260822_032828Z.mhl",
            laneA + "/DCIM_20260822_032828.mhl",
            laneB + "/ascmhl/0001_DCIM_20260822_032828Z.mhl",
            laneB + "/DCIM_20260822_032828.mhl"
        ]
        // Keep this fixture in lockstep with JobEvidenceParser's production
        // default.  A temporary fallback here makes the otherwise-valid
        // engine event look unsafe because the parser deliberately accepts
        // only the real Application Support report root (or DUMPTRUCK_HOME).
        let localReportRoot = ProcessInfo.processInfo.environment["DUMPTRUCK_HOME"]
            ?? URL(fileURLWithPath: NSHomeDirectory())
                .appendingPathComponent("Library/Application Support/Dumptruck").path
        let reportName = "DCIM_offload_20260821_232828_915930_ffee419c"
        let reportPaths = [
            destinationA + "/Reports/DCIM/\(reportName).html",
            destinationB + "/Reports/DCIM/\(reportName).html",
            localReportRoot + "/reports/DCIM/\(reportName).html",
            destinationA + "/Reports/DCIM/\(reportName).pdf"
        ]

        // Apply the same event sequence emitted by the live engine. The
        // terminal event is held pending until the process exit is accepted.
        require(AppModel.apply(event: ["event": "job_started", "bytes": 3,
                                       "files": 1, "destinations": [laneA, laneB]], to: job),
                "job_started was rejected")
        require(AppModel.apply(event: ["event": "file_started", "path": "DCIM/A.mov"], to: job),
                "file_started was rejected")
        require(AppModel.apply(event: ["event": "file_progress", "path": "DCIM/A.mov",
                                       "done": 3], to: job),
                "file_progress was rejected")
        require(AppModel.apply(event: ["event": "file_done", "path": "DCIM/A.mov",
                                       "bytes": 3, "outcome": "verified",
                                       "status": [laneA: "verified", laneB: "verified"]], to: job),
                "file_done was rejected")
        require(AppModel.apply(event: ["event": "finalizing"], to: job),
                "finalizing was rejected")
        require(AppModel.apply(event: ["event": "source_reread_started", "total": 3], to: job),
                "source_reread_started was rejected")
        require(AppModel.apply(event: ["event": "source_reread_progress", "done": 3,
                                       "total": 3], to: job),
                "source_reread_progress was rejected")
        require(AppModel.apply(event: ["event": "job_done", "fully_verified": true,
                                       "errors": [], "warnings": []], to: job),
                "job_done was rejected")
        require(AppModel.apply(event: ["event": "attestation", "safe_to_wipe_source": true,
                                       "source_scope": "whole_volume",
                                       "eligible_for_approval": true,
                                       "source_disk_identified": true, "source_fd_nocache": true,
                                       "write_fd_nocache": true, "verify_fd_nocache": true,
                                       "destination_readback": true,
                                       "safe_to_wipe_blockers": [],
                                       "distinct_physical_devices": 2,
                                       "files_trusted_from_prior_generations": 0], to: job),
                "attestation was rejected")
        require(!job.safeToWipe,
                "mid-run attestation published wipe authority before clean process exit")
        let attestationJournal = JobJournal(
            url: root.appendingPathComponent("attestation-jobs.json"))
        require(attestationJournal.save(
            records: [JobJournalRecord(job: job, plan: plan)]).isSuccess,
            "safe attestation poisoned the still-running journal record")
        require(AppModel.apply(event: ["event": "manifests_written", "paths": manifestPaths], to: job),
                "manifests_written was rejected")
        require(AppModel.apply(event: ["event": "report_written", "paths": reportPaths], to: job),
                "report_written was rejected")
        require(AppModel.apply(event: ["event": "offload_complete", "ok": true,
                                       "protocol": 3, "fully_verified": true,
                                       "safe_to_wipe_source": true], to: job),
                "offload_complete was rejected")

        require(job.pendingTerminalOk && job.pendingFullyVerified == true
                    && job.pendingSafeToWipe == true,
                "terminal result was not held as pending")
        // Publish through the real exit-status gate, not a hand copy of it.
        // These events were applied directly, so mark the handshake as seen.
        job.sawEngineHello = true
        job.engineProtocolOK = true
        require(AppModel.settleTermination(job, exitStatus: 0, uncaughtSignal: false,
                                           streamFailed: false, stderr: ""),
                "a clean exit did not settle the pending terminal result")

        let journal = JobJournal(url: root.appendingPathComponent("jobs.json"))
        let record = JobJournalRecord(job: job, plan: plan)
        require(journal.save(records: [record]).isSuccess,
                "terminal event application could not persist its journal record")
        require(job.verdict == .safeToWipe,
                "clean terminal event did not produce SAFE TO WIPE")

        if case .loaded(let document) = journal.load() {
            require(document.records.count == 1, "terminal record did not round-trip")
            require(document.records[0].reportPaths == reportPaths,
                    "terminal report paths were not persisted")
            require(document.records[0].manifestPaths == manifestPaths,
                    "terminal manifest paths were not persisted")
        } else {
            fatalError("terminal record failed to load after persistence")
        }

        print("TerminalJournalCheck: all assertions passed")
    }
}
