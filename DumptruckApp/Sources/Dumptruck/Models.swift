import Foundation
import DiskArbitration

enum EngineContract {
    static let protocolVersion = 3
}

/// Identity for one live recursive source watcher. The source assignment UUID
/// changes after every mutation; this separate token stays stable so the same
/// watcher can report later mutations, while callbacks queued by a stopped
/// same-path watcher are rejected after reassignment.
struct SourceMonitorSession {
    private(set) var id: UUID?

    mutating func begin() -> UUID {
        let id = UUID()
        self.id = id
        return id
    }

    mutating func end() {
        id = nil
    }

    func accepts(_ candidate: UUID) -> Bool {
        id == candidate
    }
}

struct Volume: Identifiable, Equatable {
    let path: String
    let name: String
    let isEjectable: Bool
    /// macOS reports a USB hard drive as NOT `volumeIsEjectable` (that key
    /// means removable media such as optical discs), so the eject control
    /// never rendered for the destination drives a DIT actually unplugs
    /// (desktop QA round 3, R3-05). `volumeIsInternal == false` is the
    /// signal that matches diskutil's "Device Location: External".
    var isExternal: Bool = false
    var isLocal: Bool = true
    /// macOS mounts NTFS and locked drives read-only; a copy there can only fail.
    var isReadOnly: Bool = false
    // Capacity gauge data (agy GUI audit rank 2): a DIT must SEE free space
    // before starting a 1.4 TB offload, not discover it from a refusal.
    let totalBytes: Int64?
    let freeBytes: Int64?
    /// When macOS attached this volume's disk: the start of "now" for a
    /// card. nil when DiskArbitration has no answer (network shares).
    var appearedAt: Date? = nil
    var id: String { path }

    /// Folders cameras make at the top of a card. Asks about exact names
    /// instead of listing the volume, which would raise macOS's removable
    /// volume prompt before anyone chose a card.
    static func looksLikeCameraCard(_ path: String) -> Bool {
        ["DCIM", "PRIVATE/M4ROOT", "PRIVATE/AVCHD", "PRIVATE/XDROOT", "PRIVATE/PXROOT",
         "M4ROOT", "XDROOT", "BPAV", "CONTENTS/CLIP", "CONTENTS/VIDEO", "CONTENTS/CLIPS001"].contains {
            var isFolder: ObjCBool = false
            return FileManager.default.fileExists(atPath: path + "/" + $0, isDirectory: &isFolder) && isFolder.boolValue
        }
    }

    static func appearanceDate(ofPath path: String) -> Date? {
        guard let from = mountSource(ofPath: path) else { return nil }
        return appearanceDate(mountSource: from)
    }

    /// The device a path is mounted from, for example /dev/disk4s1.
    static func mountSource(ofPath path: String) -> String? {
        var fs = statfs()
        guard statfs(path, &fs) == 0 else { return nil }
        return withUnsafeBytes(of: fs.f_mntfromname) {
            String(cString: $0.bindMemory(to: CChar.self).baseAddress!)
        }
    }

    /// Reuses the appearance time already read for this mount, so a volume
    /// refresh asks DiskArbitration only for mounts it has not seen. The
    /// caller drops a path's entry on every mount and unmount event: a new
    /// card in the same reader can get the same path and device name.
    static func cachedAppearanceDate(path: String, source: String?,
                                     cache: inout [String: (source: String, appeared: Date?)],
                                     probe: (String) -> Date?) -> Date? {
        guard let source else { return nil }
        if let hit = cache[path], hit.source == source { return hit.appeared }
        let appeared = probe(source)
        cache[path] = (source, appeared)
        return appeared
    }

    static func appearanceDate(mountSource from: String) -> Date? {
        guard from.hasPrefix("/dev/"),
              let session = DASessionCreate(kCFAllocatorDefault),
              let disk = DADiskCreateFromBSDName(kCFAllocatorDefault, session,
                                                 String(from.dropFirst(5))),
              let desc = DADiskCopyDescription(disk) as? [String: Any],
              let seconds = desc["DAAppearanceTime"] as? Double else { return nil }
        return Date(timeIntervalSinceReferenceDate: seconds)
    }

    /// Free/total for any path's volume (destinations may be plain folders,
    /// not /Volumes roots). nil when the path is unreadable.
    ///
    /// statfs, deliberately — NOT volumeAvailableCapacityForImportantUsage.
    /// The purgeable-aware key does synchronous XPC to the CacheDelete
    /// daemon, which can stall for MINUTES while it grinds getattrlist over
    /// busy external drives; this is called on the main actor (and from a
    /// rail view body), and it froze the whole app in the first alpha field
    /// session. statfs answers in microseconds — and its smaller, honest
    /// number is the right one for a copy planner anyway: space that needs
    /// macOS to purge caches first is not space the engine can count on.
    static func capacity(ofPath path: String) -> (free: Int64, total: Int64)? {
        var s = statfs()
        guard statfs(path, &s) == 0 else { return nil }
        let blockSize = Int64(s.f_bsize)
        return (Int64(s.f_bavail) * blockSize, Int64(s.f_blocks) * blockSize)
    }
}

/// A place bytes can come from or go to: a mounted volume or a chosen folder.
/// Folders get real rows in the rails (they used to vanish after selection).
struct Endpoint: Identifiable, Hashable {
    enum Kind { case volume, folder }
    let path: String
    let kind: Kind
    var id: String { path }
}

enum EndpointRole {
    case source, destination
}

/// Frozen transfer context shared by the in-memory Job and the durable
/// journal. Keeping this value type in Models.swift lets the standalone model
/// regression harness compile without pulling in the AppKit journal writer.
struct JournalLaunchPlan: Codable, Hashable {
    let src: String
    let rawRoots: [String]
    let destinations: [String]
    let args: [String]
    let enginePython: String
    let engineRoot: String
    let sourceVolumeUUID: String?
    let rootVolumeUUIDs: [String?]
    var sourceFileID: String?
    var rootFileIDs: [String?]
    let mirroredFolder: String
    let organizationFolder: String
    let cardLabel: String
    /// Extra folders on a drive that is already a destination. They are used
    /// as picked: the shared mirrored folder is not applied below them.
    /// nil in every record written before this existed.
    var exactRoots: [String]? = nil
    var shoot: ShootContext? = nil
}

/// One destination-folder choice, projected onto every selected destination
/// anchor.  The anchors stay as existing folders/volume roots so queued-job
/// identity pins and free-space checks remain meaningful; the projected path
/// is materialized only when the job actually launches.
enum DestinationFolderProjection {
    /// Returns the selected folder's component-safe path below `root`, or nil
    /// when the selection is outside that root. Exact-root selection clears
    /// the mirrored folder and therefore returns an empty string.
    static func relativePath(selected: String, under root: String) -> String? {
        let selectedPath = URL(fileURLWithPath: selected).standardizedFileURL.path
        let rootPath = URL(fileURLWithPath: root).standardizedFileURL.path
        guard selectedPath == rootPath || selectedPath.hasPrefix(rootPath + "/") else {
            return nil
        }
        guard selectedPath != rootPath else { return "" }
        return String(selectedPath.dropFirst(rootPath.count + 1))
    }

    /// Destination ordering is intentional and matches the UI preview:
    /// anchor / mirrored folder / organization template. The engine appends
    /// the card-name continuation folder after this base.
    /// The mirrored folder that applies below `root`: none for an extra
    /// folder, which is already the exact place the operator picked.
    static func mirroredFolder(_ mirrored: String, for root: String,
                               exactRoots: [String]?) -> String {
        (exactRoots ?? []).contains(root) ? "" : mirrored
    }

    /// The Organize template folder that applies below `root`: none for an
    /// extra folder either, so the card lands directly in the folder the
    /// operator picked (Codex GUI review of 0.5.9: Extra/Raws/CARD instead
    /// of Extra/CARD).
    static func organizationFolder(_ organization: String, for root: String,
                                   exactRoots: [String]?) -> String {
        (exactRoots ?? []).contains(root) ? "" : organization
    }

    static func project(root: String, mirroredFolder: String,
                        organizationFolder: String) -> String {
        [mirroredFolder, organizationFolder]
            .filter { !$0.isEmpty }
            .reduce(root) { ($0 as NSString).appendingPathComponent($1) }
    }
}

/// Per-destination VERIFIED progress, accumulated from file_done's per-root
/// status map (the engine already emits it — zero engine changes). Lanes may
/// only show what was verified-and-committed; source-read progress belongs to
/// the job header, never to a lane.
struct DestProgress {
    var bytesVerified: Int64 = 0
    var bytesTrusted: Int64 = 0
    var bytesSizeOnly: Int64 = 0
    var filesVerified = 0
    var filesTrusted = 0
    var filesFailed = 0
    var sizeOnly = 0   // fast mode: never rendered green

    var completionBytes: Int64 {
        [bytesVerified, bytesTrusted, bytesSizeOnly].reduce(0) { total, bytes in
            let (sum, overflow) = total.addingReportingOverflow(bytes)
            return overflow ? Int64.max : sum
        }
    }
}

struct CardInspection {
    var format = ""
    var formatName = ""
    /// The detected camera, or nil when the files match no known card layout.
    var cameraName: String? { ["", "?", "Generic data"].contains(formatName) ? nil : formatName }
    var reelName = ""
    var suggestedLabel = ""
    var known = false
    /// The engine's record id for a known card, nil otherwise. Tells this
    /// card's own folder from another card's (CardFolderClaims).
    var datasetID: String?
    var mounts = 0
    var files = 0
    var bytes: Int64 = 0
    var previousDestinations: [String] = []
    /// The card matches more than one card on record.
    var ambiguous = false
    /// Links and special files the scan skipped. Start stays enabled; the
    /// card just cannot be marked safe to clear while any are left behind.
    var skippedItems = 0
    /// Set when the engine had to start its list of known cards over.
    var registryNotice: String?

    /// Plain-words notes shown before Start. Warnings only, never a gate.
    var notes: [String] {
        var out: [String] = []
        if let registryNotice, !registryNotice.isEmpty { out.append(registryNotice) }
        if ambiguous {
            out.append("This card looks like more than one card on record. Check its name before starting.")
        }
        if skippedItems > 0 {
            out.append("\(skippedItems) \(skippedItems == 1 ? "item" : "items") on this card can't be copied (such as links or special files). The card won't be marked safe to clear.")
        }
        return out
    }
}

/// Result of a Verify Old Copies run matched to a job's lane.
struct LaterVerification: Codable, Hashable {
    let date: Date
    let folder: String
    let passed: Int
    let failed: Int
    let missing: Int
    let new: Int
    let unverifiable: Int
    let chainProblems: Int

    var isClean: Bool {
        failed == 0 && missing == 0 && new == 0 && unverifiable == 0 && chainProblems == 0
    }

    /// This result reports at least as many problems of every kind.
    func covers(_ earlier: LaterVerification) -> Bool {
        failed >= earlier.failed && missing >= earlier.missing && new >= earlier.new
            && unverifiable >= earlier.unverifiable && chainProblems >= earlier.chainProblems
    }

    /// The same result filed under another spelling of the same folder.
    func relabeled(folder: String) -> LaterVerification {
        LaterVerification(date: date, folder: folder, passed: passed, failed: failed,
                          missing: missing, new: new, unverifiable: unverifiable,
                          chainProblems: chainProblems)
    }

    /// One line for the card and the journal blocker.
    var line: String {
        let when = DateFormatter.localizedString(from: date, dateStyle: .medium, timeStyle: .short)
        if isClean { return "Checked again \(when): \(passed) files still verified" }
        var parts = ["\(passed) passed"]
        if failed > 0 { parts.append("\(failed) failed") }
        if missing > 0 { parts.append("\(missing) missing") }
        if new > 0 { parts.append("\(new) new") }
        if unverifiable > 0 { parts.append("\(unverifiable) unverifiable") }
        if chainProblems > 0 { parts.append("\(chainProblems) checksum-list problems") }
        return "Checked again \(when): " + parts.joined(separator: ", ")
    }
}

enum JobPhase: String {
    case queued = "Queued"
    case starting = "Starting"
    case copying = "Copying + verifying"
    case sourceVerify = "Confirming card read"
    case reports = "Sealing manifests + report"
    case done = "Done"
    case failed = "FAILED"
    case refused = "REFUSED"
}

extension JobPhase {
    /// Words for the card. rawValue stays the stored key (journal, CSV, webhook).
    var displayName: String {
        switch self {
        case .copying: return "Copying and checking"
        case .sourceVerify: return "Reading the card again"
        case .reports: return "Writing checksums and report"
        default: return rawValue
        }
    }
}

/// Severity-typed message with a stable identity — duplicate strings must
/// never collide (a failure list that can eat entries defeats the app).
extension JobMessage {
    /// Writes every message to a text file. Returns why it could not. Without
    /// overwrite, a file that appears before the final rename is kept.
    static func export(_ messages: [JobMessage], to url: URL, overwrite: Bool) async -> String? {
        await Task.detached(priority: .utility) { () -> String? in
            do {
                // Stream to a sibling temporary file, then replace atomically.
                let temp = url.deletingLastPathComponent().appendingPathComponent(".dumptruck-\(UUID().uuidString).txt")
                defer { try? FileManager.default.removeItem(at: temp) }
                guard FileManager.default.createFile(atPath: temp.path, contents: nil) else {
                    throw CocoaError(.fileWriteUnknown)
                }
                let file = try FileHandle(forWritingTo: temp)
                defer { try? file.close() }
                for message in messages {
                    try file.write(contentsOf: Data("[\(message.severity)] \(message.text)\n".utf8))
                }
                try file.synchronize()
                if overwrite, FileManager.default.fileExists(atPath: url.path) {
                    _ = try FileManager.default.replaceItemAt(url, withItemAt: temp)
                } else { try FileManager.default.moveItem(at: temp, to: url) }
                return nil
            } catch { return "Message export failed: \(error.localizedDescription)" }
        }.value
    }
}

struct JobMessage: Identifiable, Hashable {
    enum Severity { case warning, error }
    let id = UUID()
    let severity: Severity
    let text: String
}

/// A later change to a verified copy is a separate fact from the original
/// engine verdict. Ejecting a backup drive ends the watch without implying damage.
struct DestinationWithdrawal: Codable, Hashable {
    let reason: String
    let root: String?
    let ejected: Bool
}

final class Job: ObservableObject, Identifiable {
    let id: UUID
    /// Unique run token passed to the GUI engine. Recovery matches this token
    /// in the live argv before terminating anything, so a recycled PID can
    /// never be mistaken for our orphan.
    let runID: UUID
    let createdDate: Date
    /// Monotonic creation order within this app session. Queued jobs are not
    /// kept newest-first in `jobs` (a retry queues behind the waiting cards),
    /// and the wall clock can step backwards, so "a later run of this card"
    /// is decided on this instead (Joshua, 2026-09-28).
    let createdUptime = ProcessInfo.processInfo.systemUptime
    let label: String
    let sourcePath: String
    let destinations: [String]
    /// Identifies the exact staging session that launched this job. A path is
    /// not fresh evidence: the same card can be ejected, record new footage,
    /// and remount at the same `/Volumes/...` path. Rail safety echoes may
    /// only reuse a verdict from the current assignment session.
    let sourceAssignmentID: UUID?
    /// Set only for records reconstructed after an app relaunch. Historical
    /// evidence remains useful in the job history, but it is never a current
    /// source assignment and therefore can never authorize a generic eject.
    private(set) var restoredFromJournal = false
    /// True for a restored record that was LIVE when the app died: its
    /// finishedDate is the recovery stamp (relaunch time), not a real end —
    /// receipt rows must not present or sort by that stamp as if it were.
    private(set) var restoredInterrupted = false
    /// The live phase a journal record still carried when orphan recovery
    /// was BLOCKED (process scan refused, ambiguous match). The card shows
    /// as interrupted, but the journal keeps this phase so the next launch
    /// tries recovery again instead of skipping a record that was never
    /// ruled out (desktop QA round 7, R7-02).
    var unresolvedRecoveryPhase: String?
    /// When recovery happened, for interrupted restores — kept SEPARATE from
    /// finishedDate, which stays nil: the relaunch instant is not a
    /// completion, and History/CSV must never present it as one (codex
    /// verify F5). Persisted, so the marker survives later relaunches.
    var recoveredAt: Date?
    /// Frozen at Start; persisted with the journal so a later retry can stage
    /// the same roots, mirror suffix, and rendered organization path.
    var launchPlanSnapshot: JournalLaunchPlan?
    /// Independent GUI-side evidence that the source changed after Start.
    /// The engine has its own stability gates; either one is sufficient to
    /// fail the run, and neither may be upgraded by a later terminal event.
    var sourceMutatedAfterStart = false
    /// Stop is a request until the process termination handler has drained all
    /// protocol bytes. Persisting it keeps a relaunch fail-closed mid-stop.
    var stopRequested = false

    @Published var phase: JobPhase = .starting {
        didSet {
            if phase != oldValue { resetEscalators() }
        }
    }

    /// The operator paused this transfer: its engine process is suspended,
    /// so nothing is read or written until Resume. The job is still in
    /// flight. Its phase, its files and its hold on the card and drives are
    /// all unchanged, which is why this is a flag and not a phase.
    @Published private(set) var isPaused = false
    private var pausedAt: Date?

    /// What the card says it is doing right now.
    var activityText: String { isPaused ? "Paused" : phase.displayName }

    func markPaused(at now: Date = Date()) {
        guard !isPaused else { return }
        isPaused = true
        pausedAt = now
        // A pause is not a stall and not a slowdown.
        currentSpeed = 0
        stallCarry = 0
        if stallSeconds != 0 { stallSeconds = 0 }
        if verifyingCopies { verifyingCopies = false }
        clearThrottle()
    }

    /// Paused time is not transfer time. The rate anchors move forward by
    /// the length of the pause, so the ETA and the average speed pick up
    /// where they left off instead of counting the wait as a slow stretch.
    func markResumed(at now: Date = Date()) {
        guard isPaused else { return }
        isPaused = false
        let began = pausedAt ?? now
        pausedAt = nil
        let gap = max(0, now.timeIntervalSince(began))
        if let start = phaseStartTime {
            // A phase that began from a buffered event during the pause
            // starts its clock now.
            phaseStartTime = start <= began ? start.addingTimeInterval(gap) : now
        }
        for (root, start) in readBackStart {
            readBackStart[root] = (start.time <= began ? start.time.addingTimeInterval(gap) : now,
                                   start.bytes)
        }
        if speedBaselineTime != nil {
            speedBaselineTime = now
            speedBaselineBytes = speedCounterBytes
        }
        lastPipelineActivity = nil
    }
    var currentFile = ""
    var bytesTotal: Int64 = 0
    var bytesFinished: Int64 = 0   // completed + skipped files
    var currentFileDone: Int64 = 0
    var filesTotal = 0
    var filesCopied = 0
    var filesSkipped = 0
    var filesFailed = 0
    @Published var trustedPrior = 0  // files NOT re-read this run (prior generations)
    @Published var fullyVerified = false
    @Published var safeToWipe = false
    @Published var approvals: [CardApproval] = []
    // Set only from a live engine attestation. Never rehydrate authority.
    var eligibleForApproval = false
    var pendingApprovals: [ApprovalKind] {
        (launchPlanSnapshot?.shoot?.rules.approvals ?? []).filter { kind in
            !approvals.contains { $0.kind == kind && $0.runID == runID }
        }
    }
    var transferScope: TransferScope?
    /// The offload proved everything and only sign-offs are missing. This
    /// describes the record. It says nothing about the card or drives now.
    var onlyApprovalsPending: Bool {
        guard fullyVerified, phase == .done, filesFailed == 0, !restoredInterrupted,
              !hasCustodyFailure, !sourceMutatedAfterStart, !stopRequested, !safeToWipe,
              let shoot = launchPlanSnapshot?.shoot, shoot.parentRun == nil,
              transferScope == .wholeCard, shoot.rulesUnavailable != true,
              physicalDevices >= shoot.rules.copies, !pendingApprovals.isEmpty else { return false }
        return Set(wipeBlockers) == Set(pendingApprovals.map(\.blocker))
    }
    var awaitingApproval: Bool {
        eligibleForApproval && !restoredFromJournal && onlyApprovalsPending
    }
    /// The card's files when this run was proven, kept only while the app is
    /// open and only for a run that waits for approval.
    var cardListing: CardListing?
    /// When the card and copies were read again to resume a review. The
    /// original finish time stays what it was.
    var recheckedAt: Date?
    var needsReleaseWatch: Bool { verdict == .safeToWipe || awaitingApproval }
    @Published var physicalDevices = 0
    @Published var copiesOnSourceDisk = 0
    /// The engine's full_flush_before_close; false when a network share
    /// synced through its server instead (nil: not reported).
    @Published var mediaFlushConfirmed: Bool?
    /// The engine's source_read_count (nil: not reported, e.g. older journals).
    @Published var sourceReadCount: Int?
    @Published var wipeBlockers: [String] = []
    private(set) var messages: [JobMessage] = []
    /// Starts of the engine's own wording for files that already got a plain
    /// line from a per-file event, so job_done does not list them twice.
    var reportedProblemPrefixes: Set<String> = []
    /// This archive already withdrew clearance over damage in the backup it reads.
    var archiveDamageRecorded = false
    /// Destinations the engine stopped writing to partway, from its warning.
    private(set) var droppedDestinations: [String: DroppedDestination] = [:]
    private(set) var errorCount = 0
    private(set) var warningCount = 0

    /// A matching copy of an empty clip is still empty. Leave the original for inspection.
    @Published var emptyClipCount = 0
    var emptyClipWarning: String? {
        guard emptyClipCount > 0 else { return nil }
        let clips = emptyClipCount == 1 ? "1 empty clip" : "\(emptyClipCount) empty clips"
        return "\(clips). Check with the camera team before clearing the card."
    }
    @Published var reportPath: String?
    @Published var reportFailed = false
    @Published var reportPaths: [String] = []
    @Published var manifestPaths: [String] = []
    @Published var receiptPath: String?
    // Lane model (two-sided workbench): ordered card roots from job_started,
    // and verified-progress per root from file_done's status map.
    @Published var laneRoots: [String] = []
    var archiveSources: [String: ArchiveReading]?
    var destProgress: [String: DestProgress] = [:]
    /// A later Verify Old Copies run over one of this job's lanes. The
    /// offload verdict stays what the offload proved; this is a separate,
    /// dated result, so the workbench can never show only the happy earlier
    /// one after a newer check found damage (Codex desktop QA 2026-09-15,
    /// DT-QA-04). A damaged result also revokes SAFE TO WIPE.
    @Published var laterVerification: LaterVerification?
    @Published var custodyFailures: [String: LaterVerification] = [:]
    var hasCustodyFailure: Bool { !custodyFailures.isEmpty }
    var currentCustodyEcho: String? {
        if hasCustodyFailure { return "damaged copy found, keep the card" }
        if let line = archiveLine { return line.lowercased() }
        if stoppedByOperator { return "stopped, keep the card" }
        if verdict == .verifiedKeepCard, isFolderOffload { return "folder verified, keep the card" }
        if verdict == .verifiedKeepCard, !verifiedNeedsAttention,
           wipeBlockers.contains(where: { $0.hasPrefix("picked files:") }) {
            return "verified, keep the originals"
        }
        return verifiedNeedsAttention ? "verified, keep the card" : verdict.railEcho
    }

    /// Reasons a verified card can't be cleared that only describe how the
    /// run went: nothing is wrong with the copy, so the card stays green and
    /// the reason stays one click away (tester feedback, 2026-11-03). Matched
    /// narrowly on purpose: any other reason, including one added later,
    /// keeps the amber KEEP CARD treatment. "no destination copy was fully
    /// read" is not here: green must never mean nothing was read.
    nonisolated static func isRoutineWipeBlocker(_ blocker: String) -> Bool {
        blocker.hasPrefix("picked files:")
            || blocker.hasPrefix("selected folder:")
            || blocker.hasPrefix("Pending approval:")
            || blocker.hasPrefix("Project requires 3 independent copies.")
            || blocker.hasPrefix("copies span only ")
            || blocker.hasPrefix("SAFE TO WIPE needs verified copies on 2 separate drives")
            || blocker == "no consistent second source read this run"
            || blocker.hasSuffix("(--reverify-existing re-reads them)")
    }

    var attentionBlockers: [String] {
        wipeBlockers.filter { !Self.isRoutineWipeBlocker($0) }
    }

    /// A verified verdict that must not read as plain good news: a later
    /// check found damage (which demotes SAFE to this verdict), the source
    /// changed mid-copy, a file was left behind, a flush failed.
    var verifiedNeedsAttention: Bool {
        verdict == .verifiedKeepCard && (emptyClipCount > 0 || hasCustodyFailure || destinationWithdrawal?.ejected == false
                                        || !attentionBlockers.isEmpty)
    }

    var isFolderOffload: Bool { wipeBlockers.contains { $0.hasPrefix("selected folder:") } }
    /// A backup of a finished offload, copied from a drive. It never clears a
    /// card, but "folder verified, keep card" beside that card's own SAFE
    /// result read as if the two disagreed.
    var isVerifiedArchive: Bool {
        verdict == .verifiedKeepCard && !verifiedNeedsAttention && isArchive
    }
    var isArchive: Bool { launchPlanSnapshot?.shoot?.parentRun != nil }
    static let archiveVerifiedLine = "ARCHIVE COPY VERIFIED"
    static let archiveFailedLine = "ARCHIVE COPY FAILED"
    static let archiveStoppedLine = "ARCHIVE COPY STOPPED"
    /// A full or unplugged archive drive is no reason to doubt a card that is
    /// safe to clear. Any other failure may come from the backup it read.
    private var archiveLine: String? {
        guard isArchive, !hasCustodyFailure, !sourceMutatedAfterStart else { return nil }
        if isVerifiedArchive { return Self.archiveVerifiedLine }
        if stoppedByOperator { return Self.archiveStoppedLine }
        return onlyDestinationsFailed ? Self.archiveFailedLine : nil
    }
    static let folderVerifiedLine = "FOLDER VERIFIED · KEEP CARD"
    static let pendingVerificationLine = "CHECKING · KEEP CARD"

    /// The verdict words for this job on every surface that names one job.
    var verdictLine: String {
        if verifiedNeedsAttention || safeWithdrawnByCopyChange { return VerdictBadge.attentionLine }
        if verdict == .safeToWipe, destinationCheckPending, destinationWithdrawal == nil {
            return Self.pendingVerificationLine
        }
        if verdict == .verifiedKeepCard, isFolderOffload { return Self.folderVerifiedLine }
        return verdict.displayLine
    }

    /// SAFE was withdrawn because a copy changed or went missing, not because
    /// a drive was ejected at wrap: the verdict words must stop saying clear.
    var safeWithdrawnByCopyChange: Bool {
        verdict == .safeToWipe && destinationAuthorityWithdrawn != nil
            && !destinationAuthorityWithdrawnByEjection
    }

    /// Verdict words for surfaces that name one job: an operator stop reads
    /// as a stop, not an alarm. Exports keep verdictLine.
    var displayVerdictLine: String {
        archiveLine ?? (stoppedByOperator ? VerdictBadge.stoppedLine : verdictLine)
    }

    /// What VoiceOver says when this job finishes.
    var spokenResult: String {
        let verdict = displayVerdictLine.lowercased().replacingOccurrences(of: " · ", with: ", ")
        return "\(label): " + verdict + (emptyClipWarning.map { ". " + $0 } ?? "")
    }

    /// A routine reason in plain words. The engine's wording stays in the
    /// receipt; anything unrecognized shows as written. report.py
    /// _plain_blocker mirrors this for the HTML report; change the two together.
    /// Only the uncopied-items line differs: the report lists them right below.
    nonisolated static func plainWipeBlocker(_ blocker: String) -> String {
        if blocker.hasPrefix("selected folder:") {
            return "Only the selected folder was copied. Keep the card."
        }
        if blocker.hasPrefix("copies span only 1 known physical device(s); 2+ required") {
            return "Only one separate drive has a verified copy. Clearing a card requires two."
        }
        if blocker.hasPrefix("copies span only 0 ") {
            return "Dumptruck couldn't confirm these drives are separate disks."
        }
        if blocker == "no consistent second source read this run" {
            return "A second read of the card didn't confirm it this run: it didn't run, didn't finish, or didn't match."
        }
        if blocker.hasSuffix("(--reverify-existing re-reads them)") {
            return "Files from earlier offloads weren't re-read. Maximum verification (Settings > Transfers) reads them again."
        }
        if blocker == "source tree changed after the initial scan" {
            return "The card changed while it was being copied. Offload it again before clearing it."
        }
        if blocker.hasSuffix(" source object(s) were not copied") {
            let count = blocker.prefix { $0.isNumber }
            return count == "1"
                ? "1 item on the card wasn't copied. The job's messages and report say which."
                : "\(count) items on the card weren't copied. The job's messages and report say which."
        }
        if blocker.hasPrefix("full flush-to-media failed") {
            return "A drive didn't confirm everything reached the disk. Keep the card, or try another drive."
        }
        if blocker == "cache bypass failed on at least one source read" {
            return "The Mac may have read a file from memory. Keep the card, reconnect it and offload again."
        }
        if blocker.hasPrefix("cache bypass failed") {
            return "A drive couldn't be read back directly, so its check is weaker. Keep the card, or try another drive."
        }
        if blocker == "no destination copy was fully read this run" {
            return "Nothing was read back this run. Keep the card, or use Maximum verification (Settings > Transfers)."
        }
        if blocker == "camera-written MHL custody was not preserved consistently" {
            return "The camera's own checksum records didn't copy cleanly. Keep the card."
        }
        // App-made reasons, matched by their stored text (journals keep it).
        if blocker.hasPrefix("a previous custody check found damage")
            || blocker.hasPrefix("a previous check found damage in a copy") {
            return "An earlier check found damage in a copy of this card. Run Verify Old Copies on that drive. Keep the card until it passes."
        }
        if blocker.hasPrefix("a later verification found damage in ") {
            let rest = blocker.dropFirst("a later verification found damage in ".count)
            let folder = rest.split(separator: ":", maxSplits: 1).first.map(String.init) ?? "a copy"
            return "A later check found damage in \(folder). Keep the card."
        }
        if blocker == "terminal verification did not authorize clearing"
            || blocker == "terminal verification did not authorize wiping" {
            return "This run's final checks didn't pass. Keep the card."
        }
        if blocker == "transfer interrupted before terminal verification" {
            return "Dumptruck quit before this transfer finished its checks. Keep the card."
        }
        if blocker.hasPrefix("picked files:") {
            return "Picked files, not a whole card."
        }
        return blocker.replacingOccurrences(of: "SAFE TO WIPE needs", with: "Clearing a card needs")
    }
    func custodyFailure(for root: String) -> LaterVerification? {
        custodyFailures.first { pathIsAtOrInsideLexically($0.key, root: root)
            || pathIsAtOrInsideLexically(root, root: $0.key) }?.value
    }
    var startedDate: Date?
    var finishedDate: Date?
    var rereadDone: Int64 = 0
    var rereadTotal: Int64 = 0
    // Clips analysed for the report, so a long report phase shows a count.
    var reportDone = 0
    var reportTotal = 0
    // Live throughput (agy GUI audit rank 1): a blank bar can't distinguish
    // 1,200 MB/s from a dying cable at 4 MB/s. Sampled ~1 Hz from progress
    // events; history feeds the sparkline.
    @Published var currentSpeed: Double = 0       // bytes/sec, rolling
    @Published var speedHistory: [Double] = []    // 1 Hz samples, capped
    // Observed-fact escalators. Both report what the byte counters did — a
    // stall is "no bytes arrived for N seconds", not "the cable is bad", and
    // the advisory is "the rate stayed under a quarter of this phase's own
    // average", not a thermal diagnosis. Neither may ever be inferred from
    // phase alone: only a real sample moves them.
    @Published var stallSeconds: Int = 0
    @Published var throttleAdvisory: Bool = false
    /// Source reads are paused but the engine is reading copies back to
    /// verify them. The speed readout says so instead of "waiting for I/O".
    @Published var verifyingCopies: Bool = false
    /// Bytes read back so far for files whose check hasn't finished, per
    /// lane: [card root: [path: bytes]], from verify_progress. Display only:
    /// it moves the lane bar, its caption and the estimate, and never a
    /// verdict or a verified count. A 54 GB clip showed "0 of 1 file done",
    /// empty lanes and "waiting…" for 20 minutes while both drives read it
    /// back (Joshua, 2026-11-17).
    // AppModel.apply publishes these edits through the same 10 Hz timer as copy progress.
    private(set) var readBackInFlight: [String: [String: Int64]] = [:]
    private var readBackStart: [String: (time: Date, bytes: Int64)] = [:]
    private var readBackSizes: [String: Int64] = [:]
    private var lastPipelineActivity: Date?
    private var stallCarry: TimeInterval = 0
    private var throttleCarry: TimeInterval = 0
    private var throttleRecoveryCarry: TimeInterval = 0
    private var speedCounterBytes: Int64 = 0
    private var speedBaselineBytes: Int64 = 0
    private var speedBaselineTime: Date?
    private var speedPhaseTag = ""
    private var phaseStartBytes: Int64 = 0
    private var phaseStartTime: Date?
    private var phaseStartFiles = 0
    // Runtime evidence from file_done, never restored as current authority.
    var verifiedFileHashes: [String: UInt64] = [:]
    /// Card folder -> card path -> the path the file has in that folder,
    /// for files the engine saved beside a different file of the same name
    /// (file_done "saved_as"). Runtime evidence like the hashes above.
    var savedAsPaths: [String: [String: String]] = [:]
    /// Card folder -> card path -> the stat identity the engine took right
    /// after committing that verified copy (file_done "identity").
    var verifiedFileIdentities: [String: [String: DestinationFileIdentity]] = [:]

    /// The verified hashes keyed by where each file sits under `root`. A
    /// file saved beside another is checked at the name it was saved as:
    /// the file at its card path there is the older one, left untouched.
    func expectedHashes(forRoot root: String) -> [String: UInt64] {
        guard let renamed = savedAsPaths[root], !renamed.isEmpty else { return verifiedFileHashes }
        var out: [String: UInt64] = [:]
        for (path, hash) in verifiedFileHashes { out[renamed[path] ?? path] = hash }
        return out
    }
    /// The engine-recorded identities keyed like `expectedHashes(forRoot:)`.
    func expectedIdentities(forRoot root: String) -> [String: DestinationFileIdentity] {
        guard let byPath = verifiedFileIdentities[root] else { return [:] }
        let renamed = savedAsPaths[root] ?? [:]
        var out: [String: DestinationFileIdentity] = [:]
        for (path, identity) in byPath { out[renamed[path] ?? path] = identity }
        return out
    }
    @Published var destinationCheckPending = false
    /// The copy check was dropped before it finished: the card left the workbench.
    var destinationCheckAbandoned = false
    private var copyProgressByPath: [String: Int64] = [:]
    private(set) var copyBytesRead: Int64 = 0
    private(set) var trustedBytesNotRead: Int64 = 0

    /// Add only bytes actually observed in source-read progress events. Logical
    /// completion counters include trusted skips and late verify completions;
    /// neither is throughput and both used to manufacture speed spikes.
    func recordCopyProgress(path: String, done: Int64) {
        guard done >= 0 else { return }
        let prior = copyProgressByPath[path] ?? 0
        guard done >= prior else { return }
        let delta = done - prior
        copyProgressByPath[path] = done
        let (next, overflow) = copyBytesRead.addingReportingOverflow(delta)
        if !overflow { copyBytesRead = next }
    }

    /// Feed the current phase's monotonic byte counter. Sampling is performed
    /// by AppModel's real 1 Hz timer so a stalled transfer decays to 0 B/s even
    /// when the engine emits no further progress events.
    func recordThroughput(_ totalBytes: Int64, phase tag: String, at now: Date = Date()) {
        if speedPhaseTag != tag || speedBaselineTime == nil {
            speedPhaseTag = tag
            speedCounterBytes = totalBytes
            speedBaselineBytes = totalBytes
            speedBaselineTime = now
            phaseStartBytes = totalBytes
            phaseStartTime = now
            phaseStartFiles = filesReadOffCard
            currentSpeed = 0
            speedHistory.removeAll(keepingCapacity: true)
            resetEscalators()
            return
        }
        if totalBytes < speedCounterBytes {
            // Re-baseline a counter reset without turning the later recovery
            // into an artificial spike. The PHASE anchors re-baseline too —
            // otherwise moved goes negative, the ETA disappears until the
            // counter regains its old peak, and the throttle average reads
            // stale data (Ox review, F4).
            speedCounterBytes = totalBytes
            speedBaselineBytes = totalBytes
            speedBaselineTime = now
            phaseStartBytes = totalBytes
            phaseStartTime = now
            phaseStartFiles = filesReadOffCard
            currentSpeed = 0
            return
        }
        if totalBytes > speedCounterBytes {
            // A progress event is stronger and earlier evidence than the next
            // one-second sampler tick. Remove both stall tiers as soon as the
            // monotonic phase counter moves.
            stallCarry = 0
            if stallSeconds != 0 { stallSeconds = 0 }
        }
        speedCounterBytes = totalBytes
    }

    func sampleThroughput(at now: Date = Date()) {
        // A suspended engine moves no bytes by design: no sample, no stall.
        guard !isPaused else { return }
        guard let baselineTime = speedBaselineTime else { return }
        let dt = now.timeIntervalSince(baselineTime)
        guard dt >= 0.5 else { return }
        let delta = speedCounterBytes - speedBaselineBytes
        speedBaselineBytes = speedCounterBytes
        speedBaselineTime = now
        guard delta >= 0 else {
            currentSpeed = 0
            updateEscalators(rate: 0, dt: dt, at: now)
            return
        }
        let rate = Double(delta) / dt
        currentSpeed = rate
        speedHistory.append(rate)
        if speedHistory.count > 60 { speedHistory.removeFirst(speedHistory.count - 60) }
        updateEscalators(rate: rate, dt: dt, at: now)
    }

    /// Stall + throttle accounting, driven ONLY by real samples of the phase's
    /// own byte counter. Both reset on a phase change and whenever the job is
    /// not actually moving bytes (sealing manifests at 0 B/s is not a stall).
    private func updateEscalators(rate: Double, dt: TimeInterval, at now: Date) {
        guard phase == .copying || phase == .sourceVerify else {
            resetEscalators()
            return
        }
        guard phaseSawFileActivity else { return }
        // Whole consecutive seconds with a zero sample. The epsilon absorbs
        // Date arithmetic drift so a 0.9999s tick still counts as its second.
        if rate > 0 {
            stallCarry = 0
            if stallSeconds != 0 { stallSeconds = 0 }
            if verifyingCopies { verifyingCopies = false }
        } else if let last = lastPipelineActivity,
                  now.timeIntervalSince(last) < Self.pipelineQuietWindow {
            // No source bytes, but the pipeline moved: not a stall.
            stallCarry = 0
            if stallSeconds != 0 { stallSeconds = 0 }
        } else {
            if verifyingCopies { verifyingCopies = false }
            stallCarry += dt
            let whole = Int(stallCarry + 0.001)
            if whole != stallSeconds { stallSeconds = whole }
        }
        // Sustained drop vs THIS phase's cumulative average. Guards keep the
        // advisory off during spin-up and off slow media where a quarter of a
        // small average is meaningless.
        guard let start = phaseStartTime else { clearThrottle(); return }
        let elapsed = now.timeIntervalSince(start)
        let moved = speedCounterBytes - phaseStartBytes
        guard elapsed > 60, moved > 0 else { clearThrottle(); return }
        let average = Double(moved) / elapsed
        guard average > 10_000_000 else { clearThrottle(); return }
        // rate == 0 is a STALL (its own escalator) — only a nonzero crawl
        // below a quarter of the average reads as throttling (agy audit 6).
        if throttleAdvisory {
            // Once raised, a single sample near the 25% boundary must not
            // erase the observation. Only ten consecutive seconds above a
            // separate 40% recovery line clear it.
            if rate > average * 0.40 {
                throttleRecoveryCarry += dt
                if throttleRecoveryCarry + 0.001 >= 10 { clearThrottle() }
            } else {
                throttleRecoveryCarry = 0
            }
            return
        }
        throttleRecoveryCarry = 0
        if rate > 0, rate < average * 0.25 {
            throttleCarry += dt
            if throttleCarry + 0.001 >= 45 { throttleAdvisory = true }
        } else {
            throttleCarry = 0
        }
    }

    private func clearThrottle() {
        throttleCarry = 0
        throttleRecoveryCarry = 0
        if throttleAdvisory { throttleAdvisory = false }
    }

    /// Destination read-back (verify_progress) and settled files (file_done)
    /// are pipeline motion while the source counter holds still: the engine
    /// stops reading the card while it reads the last copies back. Counting
    /// only source bytes put "I/O stalled — check cables and drives" on a
    /// healthy run that then finished verified (Joshua, 2026-09-28).
    func notePipelineActivity(verifyingCopy: Bool, at now: Date = Date()) {
        lastPipelineActivity = now
        stallCarry = 0
        if stallSeconds != 0 { stallSeconds = 0 }
        if verifyingCopy, !verifyingCopies { verifyingCopies = true }
    }

    func noteReadBack(root: String, path: String, done: Int64, size: Int64,
                      at now: Date = Date()) {
        if readBackStart[root] == nil {
            readBackStart[root] = (now, readBackBytes(root))
        }
        readBackSizes[path] = max(0, size)
        readBackInFlight[root, default: [:]][path] = max(0, min(done, size))
    }

    func fileSizesForReadBack(_ paths: [String]) -> [String: Int64] {
        var out: [String: Int64] = [:]
        for path in paths { out[path] = readBackSizes[path] }
        return out
    }

    /// A file's done event settles it on every lane: its bytes now count
    /// through destProgress, so its in-flight entry goes.
    func finishReadBack(path: String) {
        for root in readBackInFlight.keys where readBackInFlight[root]?[path] != nil {
            readBackInFlight[root]?[path] = nil
            if readBackInFlight[root]?.isEmpty == true { readBackInFlight[root] = nil }
        }
        readBackSizes[path] = nil
    }

    /// Bytes on this lane that are settled or already read back.
    func readBackBytes(_ root: String) -> Int64 {
        let settled = destProgress[root]?.completionBytes ?? 0
        let inFlight = readBackInFlight[root]?.values.reduce(0, +) ?? 0
        let (sum, overflow) = settled.addingReportingOverflow(inFlight)
        return overflow ? Int64.max : sum
    }

    /// Seconds until the slowest lane has read everything back, from each
    /// lane's own read-back rate. nil until a lane has 5 s of evidence.
    func readBackETASeconds(at now: Date = Date()) -> Int? {
        var worst: Int?
        for root in laneRoots {
            guard let start = readBackStart[root] else { continue }
            let elapsed = (pausedAt ?? now).timeIntervalSince(start.time)
            let done = readBackBytes(root)
            guard elapsed >= 5, done > start.bytes, bytesTotal > done else { continue }
            let rate = Double(done - start.bytes) / elapsed
            let eta = Int(Double(bytesTotal - done) / rate)
            worst = max(worst ?? 0, eta)
        }
        return worst
    }

    /// The card is fully read and only the drive checks are left.
    var onlyCheckingCopies: Bool {
        phase == .copying && bytesTotal > 0 && copySourceBytesAccounted >= bytesTotal
            && !readBackInFlight.isEmpty
    }

    /// The left-hand line of that stage. It says "read" because a slow drive
    /// can still be writing the last file.
    static func checkingCopiesLine(failed: Int) -> String {
        failed == 0 ? "Card fully read" : "\(failed) \(failed == 1 ? "file" : "files") failed"
    }

    /// How much of the card the slowest drive has read back. The bar for the
    /// stage `onlyCheckingCopies` describes.
    var slowestReadBackFraction: Double {
        guard bytesTotal > 0, !laneRoots.isEmpty else { return 0 }
        let least = laneRoots.map { readBackBytes($0) }.min() ?? 0
        return min(1, Double(least) / Double(bytesTotal))
    }

    /// The engine emits a verify heartbeat at most once a second per
    /// destination; three seconds of silence after one is a real pause.
    static let pipelineQuietWindow: TimeInterval = 3

    private func resetEscalators() {
        stallCarry = 0
        if stallSeconds != 0 { stallSeconds = 0 }
        lastPipelineActivity = nil
        if verifyingCopies { verifyingCopies = false }
        phaseSawFileActivity = false
        clearThrottle()
    }

    /// The engine's silent pre-copy window (history validation, pinning,
    /// preflight) emits no file events, so zero-rate samples there are not
    /// I/O stalls. Escalators arm only once the phase touches its first file
    /// (round-24 finding: healthy continuation preflights escalated all the
    /// way to "engine may have hung").
    private(set) var phaseSawFileActivity = false
    func noteFileActivity() { phaseSawFileActivity = true }

    /// Forget a finished file's progress entry. The engine emits all source
    /// progress for a file before submitting it for verification, so nothing
    /// legitimate follows its file_done — dropping the entry keeps the map
    /// bounded on 100k-file cards (round-15 PR review finding 4) while
    /// copyBytesRead retains the phase total.
    func finishCopyProgress(path: String) {
        copyProgressByPath.removeValue(forKey: path)
    }

    /// Apply one engine-authoritative per-root status to a workbench lane.
    /// `trusted` is prior sealed evidence, not a failure and not a byte read in
    /// this run; keeping it separate lets continuations advance honestly
    /// without relabeling old evidence as newly verified throughput.
    func recordDestinationStatus(root: String, status: String, bytes: Int64) {
        let safeBytes = max(0, bytes)
        var p = destProgress[root] ?? DestProgress()
        switch status {
        case "verified", "skipped":
            p.filesVerified += 1
            p.bytesVerified += safeBytes
        case "trusted":
            p.filesTrusted += 1
            p.bytesTrusted += safeBytes
        case "size-only":
            p.sizeOnly += 1
            p.bytesSizeOnly += safeBytes
        default:
            p.filesFailed += 1
        }
        destProgress[root] = p
    }

    /// Every file required each destination. Keep unaffected lane counts intact.
    func withdrawDestinations(_ roots: [String]) {
        guard !roots.isEmpty else { return }
        for root in roots {
            var progress = DestProgress()
            progress.filesFailed = filesTotal
            destProgress[root] = progress
            verifiedFileIdentities.removeValue(forKey: root)
        }
        fullyVerified = false
        filesFailed = filesTotal
        filesCopied = 0
        filesSkipped = 0
    }

    /// The engine can find a missing file after its file_done event.
    /// Retain completed work in the progress bar. Withdraw only the result.
    func withdrawFile(path: String, lost: [String: Any]) -> Bool {
        guard let root = lost["root"] as? String, let status = lost["status"] as? String,
              let outcome = lost["outcome"] as? String, let size = lost["bytes"] as? Int64,
              size >= 0, var p = destProgress[root], laneRoots.contains(root),
              p.filesFailed < filesTotal else { return false }
        switch status {
        case "verified", "skipped":
            guard p.filesVerified > 0, p.bytesVerified >= size else { return false }
            p.filesVerified -= 1
            p.bytesVerified -= size
        case "trusted":
            guard p.filesTrusted > 0, p.bytesTrusted >= size else { return false }
            p.filesTrusted -= 1
            p.bytesTrusted -= size
        case "size-only":
            guard p.sizeOnly > 0, p.bytesSizeOnly >= size else { return false }
            p.sizeOnly -= 1
            p.bytesSizeOnly -= size
        default: return false
        }
        switch outcome {
        case "verified", "size-only":
            guard filesCopied > 0, filesFailed < filesTotal else { return false }
            filesCopied -= 1
            filesFailed += 1
        case "skipped":
            guard filesSkipped > 0, filesFailed < filesTotal else { return false }
            filesSkipped -= 1
            filesFailed += 1
        case "failed", "conflict": break
        default: return false
        }
        p.filesFailed += 1
        destProgress[root] = p
        verifiedFileIdentities[root]?.removeValue(forKey: path)
        fullyVerified = false
        return true
    }

    /// A pure trusted skip has no `file_done` event because the source was not
    /// opened at all. It is trusted at every lane root by construction.
    func recordTrustedSkipForAllDestinations(bytes: Int64) {
        let safeBytes = max(0, bytes)
        let (next, overflow) = trustedBytesNotRead.addingReportingOverflow(safeBytes)
        if !overflow { trustedBytesNotRead = next }
        for root in laneRoots {
            recordDestinationStatus(root: root, status: "trusted", bytes: safeBytes)
        }
    }

    /// Bytes whose source-read phase is already accounted for: actual observed
    /// reads plus pure trusted skips that intentionally never opened the card.
    /// ETA must not mix the verification-completion counter with a source-read
    /// rate; pipelining otherwise double-counts finished reads and omits staged
    /// files still waiting for destination verification.
    var copySourceBytesAccounted: Int64 {
        let (sum, overflow) = copyBytesRead.addingReportingOverflow(trustedBytesNotRead)
        return min(bytesTotal, overflow ? Int64.max : sum)
    }

    func stopThroughput() {
        currentSpeed = 0
        speedBaselineTime = nil
        speedPhaseTag = ""
        resetEscalators()
        copyProgressByPath.removeAll()
    }
    // Protocol accounting: an engine run that exits 0 WITHOUT the terminal
    // event (older engine, wedged run) must fail closed, never look done.
    var sawEngineHello = false
    var sawOffloadComplete = false
    var sawAttestation = false
    private var attestedSafeToWipe: Bool?
    // offload_complete payload, held PENDING until the process exits 0 with a
    // clean protocol — terminal safety state must never unlock early.
    var pendingTerminalOk = false
    var pendingFullyVerified: Bool?
    var pendingSafeToWipe: Bool?
    var engineProtocolOK = false

    init(label: String, sourcePath: String, destinations: [String],
         sourceAssignmentID: UUID? = nil, id: UUID = UUID(),
         runID: UUID = UUID(), createdDate: Date = Date(),
         destinationWithdrawal: DestinationWithdrawal? = nil) {
        self.id = id
        self.runID = runID
        self.createdDate = createdDate
        self.label = label
        self.sourcePath = sourcePath
        self.destinations = destinations
        self.sourceAssignmentID = sourceAssignmentID
        self.destinationWithdrawal = destinationWithdrawal
    }

    func markRestoredFromJournal() {
        restoredFromJournal = true
    }

    func markRestoredInterrupted() {
        restoredInterrupted = true
    }

    func verdictIsFresh(for assignmentID: UUID?) -> Bool {
        guard let assignmentID, let sourceAssignmentID else { return false }
        return assignmentID == sourceAssignmentID
    }

    /// Eject eligibility for source history ordered newest-first. A failed or
    /// verified-but-keep-card attempt must lock the card, but a later
    /// authoritative SAFE TO WIPE retry supersedes that attempt for the same
    /// source path. `verdict` is deliberately the only safety authority here:
    /// `phase == .done` plus `fullyVerified` describes copy evidence, not
    /// permission to remove the source.
    static func latestSourceRunsAllowEject(_ jobs: [Job]) -> Bool {
        var latestBySource: [String: Job] = [:]
        for job in jobs where latestBySource[job.sourcePath] == nil {
            latestBySource[job.sourcePath] = job
        }
        return latestBySource.values.allSatisfy { $0.verdict == .safeToWipe }
    }

    private var progressUpdatePending = false

    func publishProgress() {
        guard !progressUpdatePending else { return }
        progressUpdatePending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
            guard let self else { return }
            self.progressUpdatePending = false
            self.objectWillChange.send()
        }
    }

    /// `errorTotal`/`warningTotal` restore a journal record's real counts
    /// when it stored only its first messages.
    func replaceMessages(_ values: [JobMessage], errorTotal: Int? = nil, warningTotal: Int? = nil) {
        messages = values
        droppedDestinations = [:]
        noteDroppedDestinations(values)
        let storedErrors = values.reduce(0) { $0 + ($1.severity == .error ? 1 : 0) }
        // Bounded so a damaged journal value cannot overflow a later +=.
        let cap = Int(Int32.max)
        errorCount = min(cap, max(errorTotal ?? 0, storedErrors))
        warningCount = min(cap, max(warningTotal ?? 0, values.count - storedErrors))
        publishProgress()
    }

    func appendMessages(_ values: [JobMessage]) {
        guard !values.isEmpty else { return }
        messages.append(contentsOf: values)
        noteDroppedDestinations(values)
        let errors = values.reduce(0) { $0 + ($1.severity == .error ? 1 : 0) }
        errorCount += errors
        warningCount += values.count - errors
        publishProgress()
    }

    private func noteDroppedDestinations(_ values: [JobMessage]) {
        for value in values where value.severity == .warning {
            if let drop = DroppedDestination.parse(value.text, roots: laneRoots.isEmpty ? destinations : laneRoots) { droppedDestinations[drop.root] = drop.reason }
        }
    }

    func error(_ text: String) { appendMessages([JobMessage(severity: .error, text: text)]) }
    func warn(_ text: String) { appendMessages([JobMessage(severity: .warning, text: text)]) }

    static let messagePageSize = 100
    func messagePage(_ page: Int) -> [JobMessage] {
        let start = min(max(0, page), max(0, (messages.count - 1) / Self.messagePageSize)) * Self.messagePageSize
        return Array(messages[start..<min(start + Self.messagePageSize, messages.count)])
    }

    /// Record the observation without ending `isRunning`: the engine process
    /// still owns file handles until its termination callback arrives, so quit
    /// and eject interlocks must remain engaged during shutdown.
    @discardableResult
    func noteSourceMutation() -> Bool {
        guard !sourceMutatedAfterStart else { return false }
        sourceMutatedAfterStart = true
        // Finder browsing no longer lands here (source watchers ignore its
        // .DS_Store, "._" sidecars and tags), so this is a real change to a
        // file on the card: say that plainly (Joshua, 2026-09-28).
        error("Source changed after Start: a file on the card was added, removed, renamed "
              + "or rewritten while it was copying. This run cannot mark the card safe to clear.")
        return true
    }

    /// Set once a destination this SAFE verdict rests on unmounted, or a
    /// copied file under it changed, after the verdict settled. The receipt
    /// stays what the offload proved; current wipe authority (rail echo,
    /// one-click eject, Dock checkmark, notification eject) is withdrawn
    /// for good, and a remount does not restore it (desktop QA round 3,
    /// R3-01). Save it independently of the bounded list of warnings.
    @Published private(set) var destinationWithdrawal: DestinationWithdrawal?
    var destinationAuthorityWithdrawn: String? { destinationWithdrawal?.reason }
    static let readErrorPrefix = "the card returned different data for "
    /// The lane root the withdrawal named, so that lane can render the
    /// failure instead of a green summary (desktop QA round 5, R5-01).
    var destinationAuthorityWithdrawnRoot: String? { destinationWithdrawal?.root }
    /// True when the withdrawal happened because the drive holding that lane
    /// went away (ejected or unplugged), not because a copied file changed.
    /// Presentation only: authority is withdrawn exactly the same way. At
    /// wrap the DIT ejects the backup drives on purpose, and a red "keep the
    /// card" on every SAFE card read as damage (Joshua, 2026-09-28).
    var destinationAuthorityWithdrawnByEjection: Bool { destinationWithdrawal?.ejected == true }

    /// The drive name for the ejected-lane wording, nil unless the
    /// withdrawal was an ejection.
    var ejectedDestinationName: String? {
        guard destinationAuthorityWithdrawnByEjection,
              let root = destinationAuthorityWithdrawnRoot else { return nil }
        return endpointName(root)
    }

    @discardableResult
    func withdrawDestinationAuthority(_ reason: String, root: String? = nil,
                                      ejected: Bool = false) -> Bool {
        // An ejected backup drive is routine. A real problem found later replaces it.
        guard destinationAuthorityWithdrawn == nil
                || (destinationAuthorityWithdrawnByEjection && !ejected) else { return false }
        destinationWithdrawal = DestinationWithdrawal(reason: reason, root: root,
                                                       ejected: ejected && root != nil)
        warn(JobJournalRecord.withdrawalPrefix + "\(reason). The verdict above "
             + "records what this run proved; verify the copies again before clearing.")
        return true
    }

    /// Terminal fail-closed override. This is deliberately applied after any
    /// pending engine terminal payload so a late optimistic event cannot undo
    /// GUI-side mutation evidence.
    func enforceSourceMutationFailure() {
        sourceMutatedAfterStart = true
        pendingTerminalOk = false
        pendingFullyVerified = false
        pendingSafeToWipe = false
        phase = .failed
        fullyVerified = false
        safeToWipe = false
    }

    static let staleReportWarning = "The card changed while the report was being written. "
        + "The report and receipt on the drives show the earlier verdict and do not list the "
        + "new files. Keep the card and copy it again."

    /// Report files already on the drives are never rewritten, so when the
    /// card changes after they were written, the job says they are stale.
    func warnIfReportPredatesSourceMutation() {
        guard !reportPaths.isEmpty || receiptPath != nil else { return }
        guard !messages.contains(where: { $0.text == Self.staleReportWarning }) else { return }
        warn(Self.staleReportWarning)
    }

    /// A terminal result is not durable evidence until the journal commit
    /// succeeds. If that commit fails, revoke every pending and published
    /// safety bit before any badge, notification, webhook, or eject control
    /// can observe the job.
    func enforceJournalPersistenceFailure(_ detail: String) {
        pendingTerminalOk = false
        pendingFullyVerified = false
        pendingSafeToWipe = false
        phase = .failed
        fullyVerified = false
        safeToWipe = false
        let message = "The job history couldn't record the result: "
            + Job.Verdict.failed.displayLine + " (\(detail))"
        if !messages.contains(where: { $0.text == message }) {
            error(message)
        }
    }

    /// Accept the engine's proof-bearing attestation. Safety and blocker
    /// presence are an equivalence in protocol v3; either side missing or
    /// disagreeing is malformed authority, not a value to default. The value
    /// remains private evidence until a matching terminal frame and clean
    /// process exit publish `safeToWipe`.
    func acceptAttestation(safe: Bool, blockers: [String]) -> Bool {
        guard safe == blockers.isEmpty else { return false }
        sawAttestation = true
        attestedSafeToWipe = safe
        wipeBlockers = blockers
        return true
    }

    /// Hold a terminal result pending process exit. A successful terminal must
    /// agree with the earlier attestation; only an all-false early failure may
    /// legitimately terminate before an attestation exists.
    func acceptTerminal(ok: Bool, fullyVerified: Bool, safeToWipe: Bool) -> Bool {
        guard !safeToWipe || (ok && fullyVerified) else { return false }
        if sawAttestation {
            guard attestedSafeToWipe == safeToWipe else { return false }
        } else {
            guard !ok && !fullyVerified && !safeToWipe else { return false }
        }
        sawOffloadComplete = true
        pendingTerminalOk = ok
        pendingFullyVerified = fullyVerified
        pendingSafeToWipe = safeToWipe
        return true
    }


    /// Settled bytes plus every file still copying or waiting for its
    /// verify. With overlapped verify, file N+1 starts before file N's
    /// file_done, so counting only the current file dropped file N's bytes
    /// and the bar fell back at each boundary (desktop QA round 9, F1).
    /// A record restored from the journal has no per-file map; its saved
    /// currentFileDone still counts.
    var displayedBytesDone: Int64 {
        var inFlight: Int64 = 0
        for done in copyProgressByPath.values {
            let (next, overflow) = inFlight.addingReportingOverflow(done)
            inFlight = overflow ? Int64.max : next
        }
        let (total, overflow) = bytesFinished.addingReportingOverflow(max(inFlight, currentFileDone))
        return overflow ? Int64.max : total
    }

    var fraction: Double {
        guard bytesTotal > 0 else { return 0 }
        return min(1.0, Double(displayedBytesDone) / Double(bytesTotal))
    }

    /// The running header's file line. Every finished file counts once,
    /// whether copied and verified this run or already offloaded (a retry's
    /// matching or trusted copies), and a retry says how many were reused
    /// instead of mixing the two silently (Codex GUI review of 0.5.10). The
    /// byte percentage beside it includes files still in flight, so it may
    /// run slightly ahead of the finished-file count.
    nonisolated static func copyFilesLine(copied: Int, alreadyOffloaded: Int, total: Int) -> String {
        let done = copied + alreadyOffloaded
        let line = "\(done.formatted()) of \(total.formatted()) \(total == 1 ? "file" : "files") done"
        return alreadyOffloaded > 0 ? line + ", \(alreadyOffloaded.formatted()) already offloaded" : line
    }

    var isRunning: Bool {
        phase != .done && phase != .failed && phase != .refused
    }

    /// THE single source of verdict truth. The badge and any rail echo both
    /// render from this one switch, so they can never drift (Opus spec §3.5 —
    /// this extraction is mandatory, not cosmetic).
    enum Verdict {
        case running, safeToWipe, verifiedKeepCard, unverified, failed

        /// Derive the semantic verdict from persisted protocol facts.  The
        /// user-facing wording remains exclusively in `displayLine`; callers
        /// that only have a journal record can use this helper without
        /// reimplementing (and potentially drifting from) Job's authority
        /// mapping.
        static func from(phase: JobPhase, fullyVerified: Bool,
                         safeToWipe: Bool, filesFailed: Int, emptyClipCount: Int = 0) -> Verdict {
            switch phase {
            case .failed, .refused:
                return .failed
            case .done:
                if !fullyVerified || filesFailed > 0 { return .unverified }
                // The receipt records what copied. An empty clip still needs a camera check.
                return safeToWipe && emptyClipCount == 0 ? .safeToWipe : .verifiedKeepCard
            default:
                return .running
            }
        }

        /// THE user-facing verdict line, shared by every channel (badge,
        /// notification, dock tooltip). Three surfaces hand-writing these
        /// strings is how a notification once said UNVERIFIED for a verified
        /// card — one mapping, no drift (Kimi feature review F15).
        var displayLine: String {
            switch self {
            // Plain words, one per outcome (tester feedback, 2026-11-03):
            // a verified copy is good news and reads as good news. Whether
            // the card may also be cleared is a bonus on top of VERIFIED,
            // never the only green state.
            case .running: return "Running"
            case .safeToWipe: return "VERIFIED · SAFE TO CLEAR"
            case .verifiedKeepCard: return "VERIFIED"
            case .unverified: return "COPIED · NOT VERIFIED"
            case .failed: return "FAILED · KEEP CARD"
            }
        }
    }
    /// The operator pressed Stop and nothing else went wrong: still FAILED
    /// for every safety decision, but shown as what it is. A transfer the
    /// tester stopped on purpose read as an alarm (beta tester, 2026-11-03).
    static let stoppedMessage = "You stopped this copy before it finished."

    var stoppedByOperator: Bool {
        stopRequested && verdict == .failed && !hasCustodyFailure && filesFailed == 0
    }

    var verdict: Verdict {
        Verdict.from(phase: phase, fullyVerified: fullyVerified,
                     safeToWipe: safeToWipe, filesFailed: filesFailed, emptyClipCount: emptyClipCount)
    }

    /// Display-only observation derived from the consecutive zero-byte
    /// counter. The 120-second tier names a possibility, never a diagnosis.
    var stallObservation: String? {
        if stallSeconds >= 120 {
            return "Copy may have stalled: no data for 2 minutes"
        }
        if stallSeconds >= 20 {
            return "Transfer stalled \(stallSeconds)s: check cables and drives"
        }
        return nil
    }

    /// ETA rate: the CUMULATIVE average since the phase began — bytes
    /// observed over wall-clock elapsed, stalls included. Steady where the
    /// instantaneous and short-window rates whipsaw (Joshua: "0 KB/s but the
    /// ETA kept changing"): the pipeline's back-pressure stalls are real
    /// time the estimate must absorb, not noise to react to. nil for the
    /// first 3 seconds so no garbage number ever renders. The sparkline and
    /// the live speed readout keep the raw 1 Hz motion.
    var etaRate: Double? { byteRate(at: Date()) }

    func byteRate(at now: Date) -> Double? {
        guard let start = phaseStartTime else { return nil }
        // While paused the clock stands where the pause began.
        let elapsed = (pausedAt ?? now).timeIntervalSince(start)
        guard elapsed >= 3 else { return nil }
        let delta = speedCounterBytes - phaseStartBytes
        guard delta > 0 else { return nil }
        return Double(delta) / elapsed
    }

    /// Every file the engine has settled this run, whatever the outcome.
    var filesFinished: Int { filesCopied + filesSkipped + filesFailed }

    /// Files the copy pass has opened (file_started).
    var filesStarted = 0

    /// Files read off the card: every started file but the one in flight,
    /// or every settled file when that is more. The file-rate estimate
    /// counted settled files only, and settling waits on both drives'
    /// read-back, so with drives behind a card of 8 big clips read "209 min
    /// left" while the card itself had 30 to go (Joshua, 2026-11-17).
    var filesReadOffCard: Int {
        let readSoFar = copySourceBytesAccounted >= bytesTotal ? filesStarted : max(0, filesStarted - 1)
        return max(filesFinished, readSoFar)
    }

    /// Files settled per second since the phase began, same cumulative
    /// discipline as the byte rate. The byte rate is blind to per-file
    /// work: one 16 GiB file beside 60,000 small ones put bytes at 99% and
    /// the copy ETA at "1 second" for minutes while the file counter crawled
    /// (desktop QA round 3, R3-03).
    func fileRate(at now: Date) -> Double? {
        guard let start = phaseStartTime else { return nil }
        let elapsed = (pausedAt ?? now).timeIntervalSince(start)
        guard elapsed >= 3 else { return nil }
        let delta = filesReadOffCard - phaseStartFiles
        guard delta > 0 else { return nil }
        return Double(delta) / elapsed
    }

    /// Copy ETA in seconds: the SLOWER of the byte-based and file-based
    /// predictions, so whichever kind of work remains sets the estimate.
    /// nil while neither predictor has evidence, which the readout renders
    /// as no estimate rather than a confident wrong one.
    func copyETASeconds(at now: Date = Date()) -> Int? {
        // The rate measures observed SOURCE reads, so the numerator must be
        // remaining source bytes too. Verification-completion bytes are a
        // different pipeline stage and can lag several files behind.
        let done = copySourceBytesAccounted
        var byteETA: Int?
        if let rate = byteRate(at: now), rate > 0, bytesTotal > done {
            byteETA = Int(Double(bytesTotal - done) / rate)
        }
        var fileETA: Int?
        let remainingFiles = filesTotal - filesReadOffCard
        if let rate = fileRate(at: now), rate > 0, remainingFiles > 0 {
            fileETA = Int(Double(remainingFiles) / rate)
        }
        // The copy pass ends before the drives finish reading back, so the
        // slowest lane's read-back sets the finish too.
        let readBackETA = readBackETASeconds(at: now)
        guard byteETA != nil || fileETA != nil || readBackETA != nil else { return nil }
        return max(byteETA ?? 0, fileETA ?? 0, readBackETA ?? 0)
    }
}

/// The one line for a whole batch finishing. Each card still reports for
/// itself; this is the moment you can walk away (tester feedback,
/// 2026-11-03). Never reads as plain good news when any card didn't.
struct AllDoneSummary: Equatable {
    enum Tone: Equatable { case good, attention, failed }
    let line: String
    let tone: Tone

    /// nil for a single job: its own card and banner already said it.
    @MainActor
    static func from(_ jobs: [Job]) -> AllDoneSummary? {
        guard jobs.count >= 2, !jobs.contains(where: { $0.destinationCheckPending }) else { return nil }
        let unit = jobs.contains(where: \.isArchive) ? "jobs" : jobs.contains { job in
            job.isFolderOffload || job.wipeBlockers.contains { $0.hasPrefix("picked files:") }
        } ? "offloads" : "cards"
        let failed = jobs.filter { $0.verdict == .failed }.count
        let look = jobs.filter {
            $0.verdict == .unverified || $0.verifiedNeedsAttention
                || ($0.verdict == .safeToWipe && $0.destinationAuthorityWithdrawn != nil)
        }.count
        let verified = jobs.count - failed - look
        if failed == 0, look == 0 {
            return AllDoneSummary(line: "Last run: \(jobs.count) \(unit) verified.", tone: .good)
        }
        var parts: [String] = []
        if verified > 0 { parts.append("\(verified) verified") }
        if look > 0 { parts.append("\(look) \(look == 1 ? "needs" : "need") a look") }
        if failed > 0 { parts.append("\(failed) failed") }
        return AllDoneSummary(line: "Last run, \(jobs.count) \(unit): " + parts.joined(separator: ", ") + ".",
                              tone: failed > 0 ? .failed : .attention)
    }
}
