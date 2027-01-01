import AppKit
import Combine
import Foundation
@preconcurrency import UserNotifications

enum EngineRootResolver {
    static let fallbackRoot =
        "\(NSHomeDirectory())/Documents/Claude Video Studio/offloader"

    /// A Finder-launched app has no visible stderr, so a rejected embedded
    /// engine root would otherwise fall through to another (valid-looking)
    /// engine silently — the packaged app running the dev checkout forever
    /// (round-24 finding). The UI renders this notice whenever it is set.
    private static let noticeLock = NSLock()
    nonisolated(unsafe) private static var _embeddedRejectionNotice: String?
    static var embeddedRejectionNotice: String? {
        noticeLock.lock(); defer { noticeLock.unlock() }
        return _embeddedRejectionNotice
    }
    private static func setEmbeddedRejectionNotice(_ value: String?) {
        noticeLock.lock(); defer { noticeLock.unlock() }
        _embeddedRejectionNotice = value
    }

    static func resolve(bundleURL: URL = Bundle.main.bundleURL,
                        defaults: UserDefaults = .standard,
                        fileManager: FileManager = .default) -> String {
        // An explicit operator override (Settings › Engine, or defaults
        // write) always outranks auto-detection. Still inspect a packaged
        // pointer below: a stale formula breadcrumb is actionable packaging
        // state even when this machine currently has a development override.
        let override = defaults.string(forKey: "engineRoot")?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let explicitOverride = (override?.isEmpty == false) ? override : nil
        let embeddedFile = bundleURL
            .appendingPathComponent("Contents", isDirectory: true)
            .appendingPathComponent("Resources", isDirectory: true)
            .appendingPathComponent("engine_root.txt", isDirectory: false)
        var validEmbeddedRoot: String?
        if fileManager.fileExists(atPath: embeddedFile.path) {
            do {
                let contents = try String(contentsOf: embeddedFile, encoding: .utf8)
                let root = contents.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !root.isEmpty,
                      root.hasPrefix("/"),
                      root.rangeOfCharacter(from: .newlines) == nil else {
                    reject("the packaged engine pointer at \(embeddedFile.path) "
                           + "is malformed", explicitOverride: explicitOverride)
                    return explicitOverride
                        ?? resolveByBundleWalk(bundleURL: bundleURL, fileManager: fileManager)
                }

                let normalized = URL(fileURLWithPath: root)
                    .standardizedFileURL.resolvingSymlinksInPath()
                let cli = normalized
                    .appendingPathComponent("dumptruck", isDirectory: true)
                    .appendingPathComponent("cli.py", isDirectory: false)
                var rootIsDirectory: ObjCBool = false
                var cliIsDirectory: ObjCBool = false
                if fileManager.fileExists(atPath: normalized.path,
                                          isDirectory: &rootIsDirectory),
                   rootIsDirectory.boolValue,
                   fileManager.fileExists(atPath: cli.path,
                                          isDirectory: &cliIsDirectory),
                   !cliIsDirectory.boolValue {
                    setEmbeddedRejectionNotice(nil)
                    validEmbeddedRoot = normalized.path
                } else {
                    reject("the packaged engine at \(normalized.path) is missing "
                           + "(dumptruck/cli.py not found). Was it uninstalled or "
                           + "upgraded?", explicitOverride: explicitOverride)
                }
            } catch {
                reject("the packaged engine pointer at \(embeddedFile.path) "
                       + "is unreadable: \(error.localizedDescription)",
                       explicitOverride: explicitOverride)
            }
        } else {
            setEmbeddedRejectionNotice(nil)
        }
        if let explicitOverride { return explicitOverride }
        if let validEmbeddedRoot { return validEmbeddedRoot }
        // A self-contained (DMG) build carries the whole engine inside the
        // bundle at Contents/Resources/engine, laid out with the same
        // contract as a brew libexec (dumptruck/cli.py + .venv/bin/python).
        // A relative location cannot use the pointer file above, which
        // requires an absolute path — the app may sit anywhere.
        let internalEngine = bundleURL
            .appendingPathComponent("Contents", isDirectory: true)
            .appendingPathComponent("Resources", isDirectory: true)
            .appendingPathComponent("engine", isDirectory: true)
        let internalCLI = internalEngine
            .appendingPathComponent("dumptruck", isDirectory: true)
            .appendingPathComponent("cli.py", isDirectory: false)
        var internalCLIIsDirectory: ObjCBool = false
        if fileManager.fileExists(atPath: internalCLI.path,
                                  isDirectory: &internalCLIIsDirectory),
           !internalCLIIsDirectory.boolValue {
            return internalEngine.standardizedFileURL.path
        }
        return resolveByBundleWalk(bundleURL: bundleURL, fileManager: fileManager)
    }

    /// A rejected embedded root is BOTH logged and remembered for the UI —
    /// stderr alone is invisible from Finder.
    private static func reject(_ message: String, explicitOverride: String?) {
        log("ignoring embedded engine root: \(message)")
        let sentence = message.last.map { ".?!".contains($0) } == true
            ? message : message + "."
        if let explicitOverride {
            setEmbeddedRejectionNotice(
                "Packaged engine not used: \(sentence) Running the custom "
                + "engine at \(explicitOverride) instead. Check Settings > Engine.")
        } else {
            setEmbeddedRejectionNotice(
                "Packaged engine not used: \(sentence) Running the engine found "
                + "at the fallback location instead. Check Settings > Engine.")
        }
    }

    private static func resolveByBundleWalk(bundleURL: URL,
                                            fileManager: FileManager) -> String {
        var candidate = bundleURL.standardizedFileURL
        while true {
            let cli = candidate
                .appendingPathComponent("dumptruck", isDirectory: true)
                .appendingPathComponent("cli.py", isDirectory: false)
            if fileManager.fileExists(atPath: cli.path) { return candidate.path }
            if candidate.path == "/" { break }
            let parent = candidate.deletingLastPathComponent()
            if parent.path == candidate.path { break }
            candidate = parent
        }
        return fallbackRoot
    }

    private static func log(_ message: String) {
        let line = "EngineRootResolver: \(message)\n"
        FileHandle.standardError.write(Data(line.utf8))
    }

    /// Finder-launched apps do not inherit Homebrew's shell PATH. The formula
    /// places ffmpeg and ffprobe beside the engine Python, so every engine
    /// process must search that directory first.
    ///
    /// The bundled camera helpers stay off until the operator agrees to
    /// their terms (CameraComponentTerms).
    static func processEnvironment(root: String,
                                   base: [String: String] = ProcessInfo.processInfo.environment,
                                   defaults: UserDefaults = .standard)
        -> [String: String] {
        var environment = base
        let engineBin = URL(fileURLWithPath: root)
            .appendingPathComponent(".venv/bin", isDirectory: true).path
        let oldPath = environment["PATH"] ?? ""
        environment["PATH"] = oldPath.isEmpty ? engineBin : "\(engineBin):\(oldPath)"
        let status = CameraComponentTerms.status(engineRoot: root, defaults: defaults)
        // Never inherit another launch's answer. The embedded engine checks
        // the digest again against its own terms before invoking a helper.
        environment["DUMPTRUCK_CAMERA_TERMS_SHA256"] = status == .accepted
            ? defaults.string(forKey: CameraComponentTerms.acceptedKey) : nil
        if !CameraComponentTerms.helpersAllowed(status) { environment["DUMPTRUCK_CAMERA_HELPERS"] = "0" }
        return environment
    }

    /// Validate the exact operator-selected checkout before any child process
    /// is launched.  This powers an ambient main-window error as well as the
    /// Start gate, so a stale defaults override cannot look like an idle app.
    static func configurationError(root: String,
                                   fileManager: FileManager = .default) -> String? {
        let normalized = URL(fileURLWithPath: root).standardizedFileURL.path
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: normalized, isDirectory: &isDirectory),
              isDirectory.boolValue else {
            return "Engine folder not found at \(normalized). Open Settings > Engine, "
                + "choose the Dumptruck repository, then click Test Engine."
        }
        let cli = URL(fileURLWithPath: normalized)
            .appendingPathComponent("dumptruck/cli.py").path
        guard fileManager.fileExists(atPath: cli, isDirectory: &isDirectory),
              !isDirectory.boolValue else {
            return "Engine folder \(normalized) does not contain dumptruck/cli.py. "
                + "Open Settings > Engine and choose the repository root."
        }
        let python = URL(fileURLWithPath: normalized)
            .appendingPathComponent(".venv/bin/python").path
        guard fileManager.fileExists(atPath: python, isDirectory: &isDirectory),
              !isDirectory.boolValue,
              fileManager.isExecutableFile(atPath: python) else {
            return "Engine Python is missing or not executable at \(python). "
                + "Repair the repository environment, then use Settings > Engine > Test Engine."
        }
        return nil
    }
}

enum CompletionNotification {
    static let openReportAction = "OPEN_REPORT"
    static let ejectCardAction = "EJECT_CARD"
    static let reportCategory = "COMPLETION_REPORT"
    static let noReportCategory = "COMPLETION_NO_REPORT"
    static let safeCategory = "COMPLETION_SAFE"
    static let safeNoReportCategory = "COMPLETION_SAFE_NO_REPORT"
    static let jobIDKey = "jobID"
    static let reportPathKey = "reportPath"
}

/// The dock tile keeps the normal app icon and adds only engine-backed
/// progress. A moving segment represents phases whose progress is unknown.
private final class DockProgressView: NSView {
    var progress: Double?
    private var pulse = 0.0

    func advance(progress: Double?) {
        self.progress = progress
        pulse = (pulse + 0.14).truncatingRemainder(dividingBy: 1)
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        NSApp?.applicationIconImage?.draw(in: bounds)

        let track = NSRect(x: 9, y: 8, width: max(0, bounds.width - 18), height: 10)
        NSColor.black.withAlphaComponent(0.72).setFill()
        NSBezierPath(roundedRect: track, xRadius: 5, yRadius: 5).fill()

        let inset = track.insetBy(dx: 2, dy: 2)
        let fill: NSRect
        if let progress {
            fill = NSRect(x: inset.minX, y: inset.minY,
                          width: inset.width * min(1, max(0, progress)),
                          height: inset.height)
        } else {
            let width = inset.width * 0.28
            fill = NSRect(x: inset.minX + (inset.width - width) * pulse,
                          y: inset.minY, width: width, height: inset.height)
        }
        // Pinned running color — the user's accent may be GREEN, and green
        // in this app is reserved for verified safety (agy audit, MEDIUM 5).
        NSColor.systemIndigo.setFill()
        NSBezierPath(roundedRect: fill, xRadius: 3, yRadius: 3).fill()
    }
}

/// Mutable pipe/parser state is owned exclusively by `queue`. The unchecked
/// Sendable conformance documents that synchronization boundary and avoids
/// pretending several captured local vars are independently thread-safe.
private final class EnginePipeState: @unchecked Sendable {
    let queue: DispatchQueue
    var buffer = Data()
    var stderrText = ""
    var streamFailed = false
    var eventTail: Task<Void, Never>?
    /// Parsed lines waiting for the next main-actor pass (nil: malformed).
    var pendingLines: [[String: Any]?] = []
    var drainScheduled = false

    init(jobID: UUID) {
        queue = DispatchQueue(label: "dumptruck.pipe.\(jobID)")
    }
}

/// Pipe reads must return on the first protocol bytes, not wait for a large
/// requested buffer to fill. Kept as a seam so ChecksRunner can protect the
/// exact streaming primitive used by launch().
enum EnginePipeReader {
    static func nextChunk(from handle: FileHandle) -> Data {
        handle.availableData
    }
}

@MainActor
final class AppModel: ObservableObject {
    @Published var volumes: [Volume] = [] {
        didSet {
            refreshCandidateSnapshots()
            refreshSameDriveSnapshot()
        }
    }
    @Published var sourcePath: String? { didSet { refreshCandidateSnapshots() } }
    @Published private(set) var sourceAssignmentID: UUID?
    @Published private(set) var sourceChangedSinceVerification = false
    @Published private(set) var sourceMutationMonitoringActive = false
    @Published var destinationPaths: [String] = [] {
        didSet {
            // An extra folder only exists alongside its drive's destination:
            // whatever removed the folder removes its marker, and whatever
            // removed the drive (unassign, setSource on a folder of it, an
            // unmount) removes the folder. Assigning here does not re-enter
            // this observer.
            exactDestinationRoots.removeAll { !destinationPaths.contains($0) }
            let anchors = destinationAnchorsWithoutExtraFolders
            let orphaned = exactDestinationRoots.filter { extra in
                !anchors.contains { pathIsAtOrInsideLexically(extra, root: $0) }
            }
            if !orphaned.isEmpty {
                destinationPaths.removeAll { orphaned.contains($0) }
                exactDestinationRoots.removeAll { orphaned.contains($0) }
            }
            refreshCandidateSnapshots()
            refreshSameDriveSnapshot()
            measureFolderSpace()
            // Cards waiting in the batch were held for "no destinations";
            // re-inspect them here, not in the batch window, because that
            // window is no longer forced open by rail drops. Only on a real
            // change: the volume refresh rewrites this array every pass.
            if destinationPaths != oldValue, !batchStagingModel.candidates.isEmpty {
                batchStagingModel.startSerialInspection(appModel: self)
            }
            // A destination added again answers the went-offline notice.
            if destinationPaths.contains(where: { !oldValue.contains($0) }) {
                destinationsRemovedNotice = nil
            }
        }
    }
    /// Extra destination folders on a drive that is already a destination,
    /// used exactly as picked (no mirrored folder below them). Tucked away in
    /// the drive row's context menu; the engine still counts the drive once.
    @Published private(set) var exactDestinationRoots: [String] = [] {
        didSet { refreshSameDriveSnapshot() }
    }
    /// Staged drives and folders that share a volume with another one. Extra
    /// folders are left out: they were picked on purpose and already say they
    /// are not a second copy. Worked out here, off the render path, so the
    /// rail never reads the disk in body. Volume UUID only; physical-disk
    /// resolution stays the engine's job at Start.
    @Published private(set) var sameDriveDestinationPaths: Set<String> = []
    /// The drives (and plain folders) that carry the mirrored folder.
    var destinationAnchorsWithoutExtraFolders: [String] {
        destinationPaths.filter { !exactDestinationRoots.contains($0) }
    }
    /// A single relative folder projected below every selected destination
    /// anchor. Choosing it on one drive mirrors the same structure on all the
    /// others; launch(), not staging, creates missing peers.
    @Published var destinationFolderRelativePath = "" {
        didSet {
            // A mirrored-folder change alone never touched destinationPaths,
            // so it slipped past every other freeze invalidation and could
            // arm a stale render for a new layout (codex verify F3). The
            // buildPlan field-match is the backstop; this is the front door.
            if destinationFolderRelativePath != oldValue { continuationFreeze = nil }
        }
    }
    @Published var label = "" {
        didSet {
            // A frozen continuation render was matched for the OLD label —
            // any label edit invalidates it (codex v0.4.x review, F1).
            if label != oldValue { continuationFreeze = nil }
        }
    }
    /// True once the operator typed in the card-name field for the card now
    /// staged. The label is the continuation key and the destination folder
    /// name, so an inspection that lands later (a slow card read, or the
    /// re-read after a write to the card) must not replace what the operator
    /// typed (Joshua, 2026-09-28). Set ONLY by `operatorEditedLabel`: presets,
    /// retries and inspections write `label` without claiming authorship.
    /// Reset when a different card is staged or the bench is cleared.
    private(set) var labelEditedByUser = false
    /// Root device:inode of the staged card, taken at staging. A card pulled
    /// and another mounted at the same "/Volumes/NO NAME" is a different
    /// card, so the path string alone cannot carry a typed name across.
    private var stagedSourceFileID: String?
    /// The last reason `startOrExplain` copied into `lastSetupError`, so a
    /// finished card read can retire that explanation without wiping an
    /// unrelated refusal that arrived meanwhile.
    private var startGateExplanation: String?
    @Published var inspection: CardInspection?
    @Published var inspecting = false
    @Published var inspectionError: String?
    @Published var jobs: [Job] = []
    let jobEvents = JobEvents()
    let backupDriveCheck = ProductionTask()
    var backupDriveLookups = BackupDriveLookups()
    /// A corrupt/future journal is safety state, not a recoverable preference:
    /// show it and block new runs rather than replacing the evidence.
    @Published private(set) var journalError: String?
    /// Set only after the operator explicitly quarantines an invalid journal.
    /// The old evidence path remains visible after the fresh empty ledger is
    /// created so the operator knows historical records were retained.
    @Published private(set) var journalQuarantineNotice: String?
    /// Recovery must prove that every interrupted engine is gone before a
    /// fresh transfer or queued drain may touch any media. A process that
    /// cannot be matched/terminated remains visible and blocks Start.
    @Published private(set) var orphanRecoveryError: String?
    @Published private(set) var stagedRetryLabel: String?
    /// Says on the bench why a staged retry went away after an edit, so a
    /// fresh offload is never mistaken for the retry.
    @Published private(set) var retryClearedNote: String?
    @Published var lastEjectError: String?
    /// Why the last eject of a volume did not happen, by mount (path and
    /// appearance time), shown on that volume's eject control, not only in
    /// the window banner. A card mounted later at the same path starts clean.
    @Published private(set) var ejectRefusals: [String: String] = [:]

    nonisolated static func ejectRefusalKey(_ volume: Volume) -> String {
        volume.path + "|" + (volume.appearedAt.map { String($0.timeIntervalSinceReferenceDate) } ?? "")
    }

    func ejectRefusal(for volume: Volume) -> String? {
        ejectRefusals[Self.ejectRefusalKey(volume)]
    }

    func dismissEjectRefusal(_ volume: Volume) {
        ejectRefusals[Self.ejectRefusalKey(volume)] = nil
    }

    /// Which eject control was clicked last for a mount: a volume can show
    /// an eject button in two places, and its reason belongs on that one.
    @Published private(set) var ejectInitiators: [String: UUID] = [:]

    /// Appearance times already read from DiskArbitration, by mount path,
    /// so the 30 s refresh does not ask the daemon for every volume. Mount
    /// and unmount events drop the path's entry.
    private var mountAppearanceCache: [String: (source: String, appeared: Date?)] = [:]

    /// The control that opened the force-eject sheet, handed to the eject
    /// only if the sheet is confirmed for that same mount.
    private var pendingForceEject: (key: String, control: UUID)?

    func armForceEject(_ volume: Volume, control: UUID) {
        pendingForceEject = (Self.ejectRefusalKey(volume), control)
    }

    func takeForceEjectInitiator(_ volume: Volume) -> UUID? {
        defer { pendingForceEject = nil }
        guard let pending = pendingForceEject, pending.key == Self.ejectRefusalKey(volume) else { return nil }
        return pending.control
    }

    func showsEjectRefusal(_ volume: Volume, control: UUID) -> Bool {
        ejectRefusal(for: volume) != nil && ejectInitiators[Self.ejectRefusalKey(volume)] == control
    }
    /// Volume roots remain here only while diskutil owns an eject attempt.
    /// Rows use the set as a cosmetic hook; failure removes the path so the
    /// existing error strip and restored row tell the whole story.
    @Published private(set) var ejectingVolumePaths: Set<String> = []
    /// Only from the last eject check until diskutil exits. A transfer
    /// started on one of these would just fail or make the eject fail.
    @Published private(set) var diskutilInFlightPaths: Set<String> = []
    /// Why staged destinations vanished from the rail on an unmount.
    @Published var destinationsRemovedNotice: String?
    @Published var lastSetupError: String? {
        // Any new message, success clear or dismissal drops the anchor, so a
        // later refusal from elsewhere never shows under the wrong control.
        didSet {
            setupErrorWrites &+= 1
            if lastSetupError != oldValue { setupRefusalPlace = nil }
        }
    }
    /// Counts writes, so a control that repeats the banner's exact refusal
    /// still takes the anchor instead of leaving it under another control.
    private var setupErrorWrites = 0

    /// The control a setup refusal came from, so its reason shows beside it
    /// and not only in the window banner (no silent buttons, 2026-11-19).
    enum SetupRefusalPlace: Hashable {
        case sourcesRail, destinationsRail, presets, shelf, shelfTile(String), continueCard
    }
    @Published var setupRefusalPlace: SetupRefusalPlace?

    func setupRefusal(at place: SetupRefusalPlace) -> String? {
        setupRefusalPlace == place ? lastSetupError : nil
    }

    /// Runs a control's action and anchors any new refusal it wrote to that
    /// control. For actions that return nothing, such as an Open panel.
    func anchoringSetupRefusal(at place: SetupRefusalPlace, _ action: () -> Void) {
        let writesBefore = setupErrorWrites
        action()
        if lastSetupError != nil, setupErrorWrites != writesBefore { setupRefusalPlace = place }
    }
    // Two-sided workbench: chosen folders get real rail rows and survive
    // being unassigned (they used to vanish after the open panel closed).
    @Published var folderEndpoints: [Endpoint] = [] { didSet { refreshCandidateSnapshots() } }
    // The bench collapses to a strip once its job starts — the lanes need
    // the vertical space more than the staging controls do.
    @Published var benchCollapsed = false
    // The Dump Yard (optional mini games) — openable from the toolbar and
    // from the hint on a running job card.
    @Published var arcadeShown = false
    // Persistent job history and CSV export sheet
    @Published var historyShown = false
    @Published var cameraTermsShown = false
    // Batch source staging
    @Published var batchStagingShown = false
    /// Bumped by every drop or pick that lands in the batch list. The main
    /// window opens (or fronts) the batch window on each bump, so a card
    /// dropped on the rail while the list is already up is seen arriving.
    @Published var batchStagingOpenRequests = 0
    @Published var batchStagingModel = BatchSourceStagingModel() {
        didSet { observeBatchCandidates() }
    }
    private var batchCandidatesSubscription: AnyCancellable?
    private var sleepAssertion: NSObjectProtocol?
    /// When the Mac went to sleep, and which copies were running then, so
    /// each one can say so on wake.
    private var sleptAt: Date?
    private var jobsRunningAtSleep: [UUID] = []
    private var inspectionProcess: Process?
    private var volumeRefreshTimer: Timer?
    private var throughputTimer: Timer?
    /// Feeds the menu bar a speed that follows the 1 s tick. A Job publish
    /// does not reach views that watch only the model, and publishing the
    /// model every second would redraw the whole window.
    let hudTicker = HUDTicker()

    func tickHUD() {
        hudTicker.update(title: hudTitle, speed: hudAggregateSpeed)
    }
    private let dockProgressView = DockProgressView()
    private var sourceMutationMonitor: SourceMutationMonitor?
    private var sourceMutationRefreshTask: Task<Void, Never>?
    private var sourceMonitorSession = SourceMonitorSession()
    private struct JobSourceMonitorRecord {
        let monitorID: UUID
        let monitor: SourceMutationMonitor
    }
    private var jobSourceMonitors: [UUID: JobSourceMonitorRecord] = [:]
    /// Live batch-source sessions, path → the assignment UUID minted when the
    /// candidate was queued. Written by queueBatch, and by
    /// handOffStagedVerdict when the operator moves on from a finished SAFE
    /// card (same session, same watcher contract); retired by mutation,
    /// unmount, or the path being re-staged in the source rail. This is what
    /// lets a batch job's verdict prove currency the way a staged card's
    /// verdict proves it against `sourceAssignmentID` (round-24 finding: batch
    /// SAFE verdicts could never become current on any surface).
    private var batchSourceSessions: [String: UUID] = [:]
    /// Post-terminal mutation watchers for batch sources whose SAFE verdict is
    /// still current. Without one of these, a settled batch card would keep
    /// eject authority while unmonitored — so currency REQUIRES the watcher.
    private var batchAuthorityMonitors: [String: SourceMutationMonitor] = [:]
    private let journal: JobJournal
    let shootBook: ShootBook
    @Published private(set) var mediaTasks: [UUID: [String]] = [:]

    func beginMediaTask(_ id: UUID, paths: [String]) -> String? {
        guard !paths.isEmpty else { return nil }
        if let reason = ejectInFlightReason(source: nil, destinations: paths) { return reason }
        if !pathsHeldByRunningTransfer(paths).isEmpty {
            return "A transfer is using this media. Wait for it to finish."
        }
        mediaTasks[id] = paths
        return nil
    }

    func endMediaTask(_ id: UUID) {
        if mediaTasks.removeValue(forKey: id) != nil {
            startNextQueued()
            scheduleBackupDispatch()
        }
    }

    private func checkingMedia(_ path: String) -> Bool {
        mediaTasks.values.contains { paths in paths.contains { pathsOverlap($0, path) } }
    }
    /// Non-nil only after an operator explicitly stages a historical retry.
    /// It keeps the original rendered organization path independent of current
    /// Settings and is consumed once the operator presses Start.
    private var stagedRetryPlan: LaunchPlan?
    @Published var retryUsesCurrentSettings = true
    private var stagedRetryJobID: UUID?

    // Engine location, strongest claim first: the operator's defaults
    // override, the packaged app's embedded engine_root.txt, the checkout
    // surrounding the app bundle, then the legacy development path:
    //   defaults write tv.mindinmotion.dumptruck engineRoot /path/to/offloader
    var engineRoot: String {
        EngineRootResolver.resolve()
    }
    var enginePython: String { "\(engineRoot)/.venv/bin/python" }
    var engineConfigurationError: String? {
        EngineRootResolver.configurationError(root: engineRoot)
    }
    /// Non-nil when a packaged engine pointer was rejected and resolution
    /// fell through to another engine — silent divergence otherwise.
    var engineResolutionNotice: String? {
        _ = engineRoot  // refresh the resolver's verdict before reading it
        return EngineRootResolver.embeddedRejectionNotice
    }

    init(journal: JobJournal = JobJournal()) {
        self.journal = journal
        shootBook = ShootBook(url: journal.url.deletingLastPathComponent().appendingPathComponent("shoot-days.json"))
        // Launch-time notification actions arrive before any view appears —
        // the delegate must know this model from birth (agy audit, HIGH 4).
        AppDelegate.model = self
        // The Settings UI's @AppStorage defaults are an ILLUSION until the
        // user opens Settings — register the same defaults here so a
        // first-run launch() reads the values the Settings window displays
        // (smoke-test finding: the {Project}/Raws template silently didn't
        // apply because AppModel read nil).
        UserDefaults.standard.register(defaults: [
            Pref.verifyMode: "full",
            Pref.queueMode: "off",
            Pref.sourceReread: false,
            Pref.reverifyExisting: false,
            Pref.makeReports: true,
            Pref.thumbnails: true,
            Pref.slateFirst: false,
            Pref.openReportWhenDone: false,
            Pref.autoSourceOnMount: false,
            Pref.autoEjectWhenSafe: false,
            Pref.notifyOnCompletion: true,
            Pref.webhookEnabled: false,
            Pref.webhookURL: "",
            Pref.soundEffects: true,
            Pref.haptics: true,
            Pref.menuBarHUD: true,
            Pref.checkForUpdates: true,
            Pref.simpleView: true,
            Pref.folderTemplate: "{Project}/Raws",
            Pref.projectName: "",
        ])
        loadJournalAndRecover()
        if journalError == nil { shootBook.reconcile(jobs) }
        // Staged loose sets no journal record refers to are scratch from a
        // past session (a cancelled drop, a crash before queueing). Any
        // recorded job keeps its set, so a failed run can still retry. A
        // session without an authoritative journal (lock lost, ledger
        // invalid) has no idea what is referenced and sweeps nothing
        // (Opus review 2026-09-15, finding 6).
        if journalError == nil {
            LooseSourceStaging.sweep(keeping: Set(jobs.map(\.sourcePath)),
                                     olderThan: 24 * 3600)
        }
        observeBatchCandidates()
        refreshVolumes()
        let nc = NSWorkspace.shared.notificationCenter
        nc.addObserver(forName: NSWorkspace.didMountNotification, object: nil, queue: .main) { [weak self] note in
            // Notification is not Sendable. Extract the immutable value before
            // crossing into the main actor rather than capturing the object.
            let mountedPath = (note.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL)?.path
            Task { @MainActor in
                guard let self else { return }
                if let mountedPath {
                    self.mountAppearanceCache.removeValue(forKey: mountedPath)
                    self.forgetCameraCard(mountedPath)
                    self.unmountedPaths.remove(mountedPath)
                }
                self.refreshVolumes()
                if UserDefaults.standard.bool(forKey: Pref.autoSourceOnMount),
                   self.sourcePath == nil,
                   let mountedPath,
                   mountedPath.hasPrefix("/Volumes/") {
                    // A drive holding the remembered destinations, or one a
                    // queued or running job writes (the assignment gate), is
                    // a backup coming back, not a new card. Skipped quietly:
                    // nobody clicked anything, so it stays on the shelf.
                    let path = URL(fileURLWithPath: mountedPath).standardizedFileURL.path
                    let remembered = IngestPresetStore.shared.lastDestinations?.destinationAnchors ?? []
                    if !remembered.contains(where: { pathIsAtOrInsideLexically($0, root: path) }),
                       !self.shootBook.expectsBackupVolume(path),
                       self.assignmentBlockedReason(path, as: .source) == nil {
                        self.setSource(path)
                    }
                }
            }
        }
        nc.addObserver(forName: NSWorkspace.didUnmountNotification, object: nil, queue: .main) { [weak self] note in
            // A card swapped into the same reader can reuse this path and
            // device name, so it must not inherit the old appearance time.
            let unmountedPath = (note.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL)?.path
            Task { @MainActor in
                if let unmountedPath {
                    self?.mountAppearanceCache.removeValue(forKey: unmountedPath)
                    self?.forgetCameraCard(unmountedPath)
                    self?.unmountedPaths.insert(unmountedPath)
                }
                self?.refreshVolumes()
            }
        }
        // The idle-sleep hold does not stop a lid close or Apple menu Sleep.
        // Record it synchronously: a Task may not run before the Mac sleeps.
        nc.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.noteSystemWillSleep() }
        }
        nc.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.noteSystemDidWake() }
        }
        // Settings edits land in UserDefaults, which nothing here publishes —
        // without this, the main window's Start gate and blocked-reason text
        // keep enforcing the OLD settings until some other state mutates.
        // Republish only on a real value change: UserDefaults posts this
        // notification on EVERY write, equal value or not, and SwiftUI's
        // MenuBarExtra writes its isInserted binding back on every scene
        // update. An unconditional republish re-rendered the window, which
        // updated the scenes, which wrote the binding again: a 35 Hz loop
        // that pinned a core at idle and starved input (Codex desktop QA
        // 2026-09-15, DT-QA-01).
        preferenceFingerprint = Self.preferenceFingerprint()
        lastQueueMode = UserDefaults.standard.string(forKey: Pref.queueMode)
        NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.preferencesDidChange() }
        }
        // Free-space gauges must track reality, not mount-time state: bytes
        // written by anything (including our own running jobs) show within
        // 30s. statfs per volume is microseconds — polling is cheap.
        // Both timers run in common modes so they keep firing while a folder
        // picker, the Quit alert or a menu is open.
        let volumeTimer = Timer(timeInterval: 30, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshVolumes()
                // An app left open for days still hears about a release:
                // the window appearing once is not a daily check. Two
                // defaults reads when nothing is due.
                self?.checkForUpdatesIfDue()
            }
        }
        RunLoop.main.add(volumeTimer, forMode: .common)
        volumeRefreshTimer = volumeTimer
        // Throughput must advance on wall-clock time, not only when progress
        // events happen. This tick turns a stalled transfer into 0 B/s instead
        // of leaving the last healthy speed and ETA frozen indefinitely.
        let tick = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.jobs.filter { $0.isRunning }.forEach { $0.sampleThroughput() }
                self.jobEvents.sample(self)
                self.updateDockTile()
                self.tickHUD()
            }
        }
        RunLoop.main.add(tick, forMode: .common)
        throughputTimer = tick
    }

    /// Verify Old Copies finished over `folder`. Attach the result to
    /// every job that wrote that lane, so the workbench and the journal both
    /// carry the newest fact about the copy, and revoke SAFE TO WIPE when the
    /// check found damage (Codex desktop QA 2026-09-15, DT-QA-04).
    func recordLaterVerification(folder: String, summary: ExistingVerificationSummary,
                                 date: Date = Date(), runID: UUID? = nil, volumeUUID: String? = nil) {
        // Whole-drive audits and repairs also feed this journal, without
        // going through the single-folder verification evaluator.
        guard !summary.isClean || summary.hasVerifiedReads else { return }
        let target = URL(fileURLWithPath: folder).standardizedFileURL.path
        let targetID = Self.fileID(target)
        // A clean check of another drive with the same name must not clear
        // this one's damage. Damage counts unless the drives are known to differ.
        let volumeUUID = volumeUUID ?? (summary.isClean ? Self.volumeUUID(target) : nil)
        func result(for lane: String) -> LaterVerification {
            LaterVerification(
                date: date, folder: lane, passed: summary.passed,
                failed: summary.failedCount, missing: summary.missingCount,
                new: summary.newCount, unverifiable: summary.unverifiableCount,
                chainProblems: summary.chainProblemsCount)
        }
        var touched = false
        for job in jobs where !job.isRunning {
            if let runID, job.runID != runID { continue }
            // Card folders only. Checking a destination's parent folder (a
            // `Raws` holding many cards) used to match every job there and
            // record a custody failure the journal refuses to store. A card
            // folder recorded as `show/…` is the same folder as Finder's
            // `Show/…`: match by file identity, store under the recorded path.
            let lanes = verdictLaneRoots(job)
                .map { URL(fileURLWithPath: $0).standardizedFileURL.path }
            guard let lane = lanes.first(where: { lane in
                (lane == target || (targetID != nil && Self.fileID(lane) == targetID))
                    && !Self.isOnAnotherVolume(lane, of: job, than: volumeUUID)
            }) else { continue }
            let result = result(for: lane)
            job.laterVerification = result
            if result.isClean {
                job.custodyFailures.removeValue(forKey: lane)
                if !job.hasCustodyFailure {
                    // The old wording stays so journals from 0.6.6 and earlier still clear.
                    job.wipeBlockers.removeAll { $0.hasPrefix("a later verification found damage")
                        || $0.hasPrefix("a previous custody check found damage")
                        || $0.hasPrefix("a previous check found damage in a copy") }
                }
            } else {
                func damage(_ lane: String, _ found: LaterVerification) -> String {
                    "a later verification found damage in \((lane as NSString).lastPathComponent): \(found.line)"
                }
                // A spot check of one clip doesn't replace a fuller result.
                let earlier = job.custodyFailures[lane].flatMap { result.covers($0) ? damage(lane, $0) : nil }
                job.custodyFailures[lane] = result
                job.safeToWipe = false
                // A newer count replaces this folder's older one. Two drives
                // can hold folders with the same name and the same count.
                if let earlier, !job.custodyFailures.contains(where: { damage($0.key, $0.value) == earlier }) {
                    job.wipeBlockers.removeAll { $0 == earlier }
                }
                let blocker = damage(lane, result)
                if !job.wipeBlockers.contains(blocker) { job.wipeBlockers.append(blocker) }
                // After the damage is recorded: stopping the watch sends any
                // held-back webhook, and it must say keep the card.
                stopJobDestinationMonitoring(job.id)
                retireSafeNotifications(for: job.sourcePath, revoking: job.id)
            }
            if !job.restoredFromJournal || !result.isClean { shootBook.record(job) }
            if !result.isClean { shootBook.finishBackup(job) }
            touched = true
        }
        guard touched else { return }
        _ = persistJournal()
        objectWillChange.send()
        updateDockTile()
    }

    /// Two drives can share a name, and so a path. The volume IDs saved with
    /// the job tell them apart. With either one unknown, damage still counts.
    static func isOnAnotherVolume(_ lane: String, of job: Job, than volumeUUID: String?) -> Bool {
        guard let volumeUUID, let plan = job.launchPlanSnapshot else { return false }
        let recorded = zip(plan.destinations, plan.rootVolumeUUIDs)
            .map { (URL(fileURLWithPath: $0.0).standardizedFileURL.path, $0.1) }
            .filter { pathIsAtOrInsideLexically(lane, root: $0.0) }
            .max { $0.0.count < $1.0.count }?.1
        return recorded.map { $0 != volumeUUID } ?? false
    }

    /// Set only when macOS says banners are denied for this app.
    @Published private(set) var notificationsOff = false
    /// The jobs behind the "Last run, 4 cards" strip, until dismissed or the
    /// next job starts. The line is read from them each time, so a later
    /// damage finding changes it instead of leaving it green.
    @Published private var allDoneJobIDs: Set<UUID> = []
    var allDoneSummary: AllDoneSummary? {
        AllDoneSummary.from(jobs.filter { allDoneJobIDs.contains($0.id) })
    }
    private var finishedSinceIdle: Set<UUID> = []
    private var allDoneNotificationID: String?

    private var preferenceFingerprint = ""
    private var lastQueueMode: String?

    /// One string per preference the model reads, so an equal-value write
    /// (or a write to a key the model never reads) is invisible here.
    static func preferenceFingerprint(_ defaults: UserDefaults = .standard) -> String {
        Pref.all.map { key in
            "\(key)=\(defaults.object(forKey: key).map { String(describing: $0) } ?? "nil")"
        }.joined(separator: "\u{1F}")
    }

    /// Called on every UserDefaults notification; publishes once per real
    /// change. Returns whether it published, for the check suite.
    @discardableResult
    func preferencesDidChange() -> Bool {
        let current = Self.preferenceFingerprint()
        guard current != preferenceFingerprint else { return false }
        preferenceFingerprint = current
        objectWillChange.send()
        // Turning "One transfer at a time" off lets the waiting cards go now,
        // not when the running one happens to finish.
        let queueMode = UserDefaults.standard.string(forKey: Pref.queueMode)
        let wasSingle = lastQueueMode == "single"
        lastQueueMode = queueMode
        if wasSingle, queueMode != "single" {
            startNextQueued()
            scheduleBackupDispatch()
        }
        return true
    }

    /// Mounted volumes laid out like a camera card. For the shelf's icon,
    /// order and size line only: never a role, and never a safety fact.
    @Published private(set) var cameraCardPaths: Set<String> = []
    /// Volumes macOS reported unmounted and not yet back. A running copy's
    /// lane reads this: the engine only notices at its next write.
    @Published private(set) var unmountedPaths: Set<String> = []
    /// The mounts already looked at, so the 30 s poll asks once per mount.
    private var cardLooks: [String: (mount: String, look: UUID)] = [:]

    /// A swap can reuse the path and device name, so every mount event
    /// drops the old answer and any look still under way.
    private func forgetCameraCard(_ path: String) {
        cardLooks.removeValue(forKey: path)
        if cameraCardPaths.contains(path) { cameraCardPaths.remove(path) }
    }

    /// Looks off the main thread: a stalled card reader must not hold the window.
    private func findCameraCards() {
        var mounts: [String: String] = [:]
        for v in volumes where v.isLocal {
            mounts[v.path] = "\(mountAppearanceCache[v.path]?.source ?? "") \(v.appearedAt?.timeIntervalSince1970 ?? 0)"
        }
        let gone = cameraCardPaths.filter { mounts[$0] == nil || mounts[$0] != cardLooks[$0]?.mount }
        if !gone.isEmpty { cameraCardPaths.subtract(gone) }
        let fresh = mounts.filter { cardLooks[$0.key]?.mount != $0.value }
        cardLooks = cardLooks.filter { mounts[$0.key] != nil }
        for (path, mount) in fresh {
            let look = UUID()
            cardLooks[path] = (mount, look)
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                guard Volume.looksLikeCameraCard(path) else { return }
                Task { @MainActor in
                    guard let self, self.cardLooks[path]?.look == look else { return }
                    self.cameraCardPaths.insert(path)
                }
            }
        }
    }

    /// A newer verified job copied this card to these drives.
    func wasOffloadedAgain(_ job: Job) -> Bool {
        job.verdict == .failed && jobs.contains { job.wasRepeated(by: $0) }
    }

    func refreshVolumes() {
        displayPaths.removeAll()
        let mountedBefore = volumes.map(\.path)
        let keys: [URLResourceKey] = [.volumeNameKey, .volumeIsEjectableKey, .volumeIsBrowsableKey,
                                      .volumeIsInternalKey, .volumeIsLocalKey, .volumeIsReadOnlyKey]
        let urls = FileManager.default.mountedVolumeURLs(
            includingResourceValuesForKeys: keys, options: [.skipHiddenVolumes]) ?? []
        let volumePathsBefore = Set(volumes.map(\.path))
        volumes = urls.compactMap { url in
            let path = url.path
            guard path.hasPrefix("/Volumes/") else { return nil }  // never offer the boot disk
            let vals = try? url.resourceValues(forKeys: Set(keys))
            let cap = Volume.capacity(ofPath: path)
            return Volume(path: path,
                          name: vals?.volumeName ?? url.lastPathComponent,
                          isEjectable: vals?.volumeIsEjectable ?? false,
                          isExternal: vals?.volumeIsInternal == false,
                          isLocal: vals?.volumeIsLocal == true,
                          isReadOnly: vals?.volumeIsReadOnly == true,
                          totalBytes: cap?.total,
                          freeBytes: cap?.free,
                          appearedAt: Volume.cachedAppearanceDate(
                            path: path, source: Volume.mountSource(ofPath: path),
                            cache: &mountAppearanceCache,
                            probe: Volume.appearanceDate(mountSource:)))
        }.sorted { $0.name < $1.name }
        let mountedPaths = Set(volumes.map(\.path))
        mountAppearanceCache = mountAppearanceCache.filter { mountedPaths.contains($0.key) }
        findCameraCards()
        measureFolderSpace()
        // A mount or unmount can fix "is the drive mounted?" without a bench
        // change. Only a real change: this also runs on a 30 s poll.
        if volumes.map(\.path) != mountedBefore { startRefusal = nil }
        // An eject reason belongs to one mount; drop it once that mount is gone.
        let mounted = Set(volumes.map(Self.ejectRefusalKey))
        if ejectRefusals.keys.contains(where: { !mounted.contains($0) }) {
            ejectRefusals = ejectRefusals.filter { mounted.contains($0.key) }
        }
        if ejectInitiators.keys.contains(where: { !mounted.contains($0) }) {
            ejectInitiators = ejectInitiators.filter { mounted.contains($0.key) }
        }
        // A card that is gone cannot hold a current verdict (see
        // isCurrentSourceVerdict), so its destination watchers go with it,
        // exactly as clearSource and setSource release them. Left running,
        // they later withdrew authority when the DIT ejected the backup
        // drives at wrap and painted those earlier SAFE cards red. This runs
        // BEFORE the missing-destination sweep so a card and a backup drive
        // leaving in the same refresh do the same (Joshua, 2026-09-28).
        let fm = FileManager.default
        if let s = sourcePath, !fm.fileExists(atPath: s) {
            stopDestinationMonitoring(forSource: s)
        }
        for path in batchSourceSessions.keys where !fm.fileExists(atPath: path) {
            stopDestinationMonitoring(forSource: path)
        }
        // A SAFE verdict whose destination went away is history, not
        // permission: the required second copy is no longer where the
        // verdict put it (desktop QA round 3, R3-01).
        retireVerdictsWithMissingDestinations()
        scheduleBackupDispatch()
        if let s = sourcePath, !FileManager.default.fileExists(atPath: s) {
            inspectionProcess?.terminate()
            inspectionProcess = nil
            stopMonitoringSource()
            sourcePath = nil
            sourceAssignmentID = nil
            sourceChangedSinceVerification = false
            inspection = nil
            inspectionError = nil
            // The rest of clearSource's reset, without its hand-off of a
            // path that is gone: the killed card read never reports back.
            inspectionToken += 1
            inspecting = false
            clearStagedRetry()
            label = ""
            labelEditedByUser = false
            stagedSourceFileID = nil
            lastSetupError = nil
        }
        let destsBefore = destinationPaths, relativeBefore = destinationFolderRelativePath
        // A drive that unmounts, even briefly, leaves the plan. Say so: the
        // rail changed with no reason given. Not remembered as the new set.
        let lostDestinations = destinationPaths.filter { !FileManager.default.fileExists(atPath: $0) }
        destinationPaths.removeAll { lostDestinations.contains($0) }
        if !lostDestinations.isEmpty {
            destinationsRemovedNotice = Self.lostDestinationsLine(lostDestinations, mounted: Self.mountedVolumePaths())
        }
        if destinationPaths.isEmpty { destinationFolderRelativePath = "" }
        if stagedRetryPlan != nil,
           destinationPaths != destsBefore || destinationFolderRelativePath != relativeBefore {
            dropStagedRetry(because: "a destination drive is no longer connected")
        }
        folderEndpoints.removeAll { !FileManager.default.fileExists(atPath: $0.path) }
        // An unmounted batch card ends its session; a later remount at the
        // same path is a different card until a new batch queues it.
        for path in batchSourceSessions.keys
        where !FileManager.default.fileExists(atPath: path) {
            batchSourceSessions.removeValue(forKey: path)
            batchAuthorityMonitors.removeValue(forKey: path)?.stop()
        }
        revalidateBatchAfterVolumesLeft(before: volumePathsBefore)
    }

    /// A card pulled from the reader must not keep reading Ready in the
    /// batch until Start leaves it behind. Only when a volume left: each
    /// check reads the card record and probes lanes, and this runs on every
    /// volume refresh.
    func revalidateBatchAfterVolumesLeft(before: Set<String>) {
        guard !before.isSubset(of: Set(volumes.map(\.path))),
              !batchStagingModel.candidates.isEmpty else { return }
        batchStagingModel.revalidateAll(appModel: self)
    }

    // MARK: source / destinations

    /// Moving on from a finished SAFE card used to cost its verdict: only
    /// the staged card was watched, so staging the next card (or clearing
    /// the rail) dropped the watch and the untouched card read "verify
    /// again before wiping" (Joshua, 2026-09-28: "why would it need to
    /// recheck a card that hasn't changed?"). A still-current SAFE verdict
    /// now moves to a post-terminal session, exactly the one batch cards
    /// get: same assignment UUID, its own mutation watcher (started BEFORE
    /// the staged watcher stops, so there is no unwatched gap), and its
    /// destination watchers kept. Any write, unmount, or re-stage retires
    /// it the same way it retires a batch card's verdict.
    private func handOffStagedVerdict(from path: String) -> Bool {
        guard let job = runsNewestFirst({ $0.sourcePath == path }).first,
              !job.isRunning,
              job.needsReleaseWatch,
              isCurrentSourceVerdict(job),
              let session = job.sourceAssignmentID,
              batchAuthorityMonitors[path] == nil,
              let monitor = SourceMutationMonitor(
                  path: path, filter: .sourceJunk(root: path), handler: { [weak self] in
                  Task { @MainActor [weak self] in
                      self?.retireBatchSourceAuthority(for: path)
                  }
              }) else { return false }
        batchSourceSessions[path] = session
        batchAuthorityMonitors[path] = monitor
        return true
    }

    func setSource(_ path: String) {
        stagedRetryPlan = nil
        continuationFreeze = nil
        continuationRefusal = nil
        stagedRetryJobID = nil
        stagedRetryLabel = nil
        retryClearedNote = nil
        // Before the staged watcher stops: a finished SAFE card keeps its
        // verdict under its own watcher instead of losing it.
        let handedOff = sourcePath.map { $0 != path && handOffStagedVerdict(from: $0) } ?? false
        stopMonitoringSource()
        retireSafeNotifications(for: path)
        // Staging a path the batch flow was watching hands authority to the
        // staged session; the batch verdicts for it go stale, never dual.
        retireBatchSourceAuthority(for: path)
        let previous = sourcePath
        sourcePath = path
        if let previous, !handedOff { stopDestinationMonitoring(forSource: previous) }
        if previous != path { releaseLooseSourceIfUnused(previous) }
        // Always mint a new session, even when the path string is identical.
        // A remounted continuation card commonly returns at the same path but
        // may now contain footage the previous verdict never attested.
        sourceAssignmentID = UUID()
        sourceChangedSinceVerification = false
        // A typed card name survives only a re-stage of the SAME card (Re-read
        // Card, the staged card dropped again): same path, same root identity.
        // Anything else is a new card and gets its own suggested name.
        let fileID = Self.fileID(path)
        if previous != path || fileID == nil || fileID != stagedSourceFileID {
            labelEditedByUser = false
        }
        stagedSourceFileID = fileID
        // A newly staged card is not running yet; its bench must be readable.
        // Only launch() collapses it, and only for this card's own job.
        benchCollapsed = false
        destinationPaths.removeAll { pathsOverlap($0, path) }
        if destinationPaths.isEmpty { destinationFolderRelativePath = "" }
        rememberCurrentIngestDestinations()
        startMonitoringSource(path)
        inspect(path)
    }

    /// The card-name field's write path. Only this marks the name as the
    /// operator's; `label` stays a plain property so presets, retries and
    /// inspections can set it without claiming authorship.
    func operatorEditedLabel(_ typed: String) {
        let newValue = CardLabelRules.cleaned(typed)
        // The field shows what was typed until it is told otherwise.
        if newValue != typed { objectWillChange.send() }
        // After promotion the batch row owns the name. A control-socket
        // edit must reach it now, just like a keystroke in Review Batch.
        if let row = promotedSource, row.customLabel != newValue {
            batchStagingModel.updateLabel(id: row.id, newLabel: newValue, appModel: self)
        }
        guard newValue != label else { return }
        if let staged = stagedRetryPlan, staged.cardLabel != newValue {
            dropStagedRetry(because: "the card name changed")
        }
        label = newValue
        labelEditedByUser = true
        // Whatever Start said about the old name no longer applies, and the
        // bench footer re-derives the live reason (Joshua, 2026-09-28).
        lastSetupError = nil
    }

    /// The first card keeps its live assignment while it is in the batch.
    /// Only its batch row should present a name field or a Start action.
    var promotedSource: BatchSourceCandidate? {
        guard let src = sourcePath else { return nil }
        return batchStagingModel.candidates.first { $0.path == src }
    }

    /// Move a typed name into the row once, with the identity it was
    /// typed for. A different card at this mount must get its own name.
    func seedPromotedSource(_ row: BatchSourceCandidate) {
        guard row.path == sourcePath, labelEditedByUser,
              let stagedSourceFileID, stagedSourceFileID == Self.fileID(row.path) else { return }
        row.customLabel = label
        row.promotedFileID = stagedSourceFileID
    }

    /// The bench's Re-read Card button. Any write to a staged card retires its
    /// session (deliberately unfiltered), and before this the only way back
    /// was removing and re-adding the card, which lost its typed name. Runs
    /// the ordinary source assignment, so every gate still applies and a new
    /// session and inspection are minted (Joshua, 2026-09-28).
    func rereadStagedSource() {
        guard let src = sourcePath else { return }
        assign(src, as: .source)
    }

    /// Clear the staged source (Kimi K3 review F4 — deselection did not
    /// exist). Kills any in-flight inspection so its late result can't
    /// resurrect the cleared bench.
    func clearSource() {
        stagedRetryPlan = nil
        continuationFreeze = nil
        stagedRetryJobID = nil
        stagedRetryLabel = nil
        retryClearedNote = nil
        inspectionProcess?.terminate()
        inspectionProcess = nil
        inspectionToken += 1
        let handedOff = sourcePath.map { handOffStagedVerdict(from: $0) } ?? false
        stopMonitoringSource()
        let previous = sourcePath
        if let previous, !handedOff { stopDestinationMonitoring(forSource: previous) }
        sourcePath = nil
        sourceAssignmentID = nil
        sourceChangedSinceVerification = false
        inspection = nil
        inspecting = false
        inspectionError = nil
        label = ""
        labelEditedByUser = false
        stagedSourceFileID = nil
        benchCollapsed = false
        // Whatever the old bench was refused for went with it.
        lastSetupError = nil
        releaseLooseSourceIfUnused(previous)
    }

    /// A filesystem event retires the current staging session immediately.
    /// The historical job card remains truthful about what it verified, but
    /// its rail echo, one-click eject, Dock-safe authority, and notification
    /// eject action can no longer speak for the now-changed source tree.
    private func startMonitoringSource(_ path: String) {
        let monitorID = sourceMonitorSession.begin()
        sourceMutationMonitor = SourceMutationMonitor(
            path: path, filter: .sourceJunk(root: path)) { [weak self] in
            Task { @MainActor [weak self] in
                self?.sourceDidMutate(monitoredPath: path, monitorID: monitorID)
            }
        }
        if sourceMutationMonitor == nil { sourceMonitorSession.end() }
        sourceMutationMonitoringActive = sourceMutationMonitor != nil
        updateDockTile()
    }

    private func stopMonitoringSource() {
        // Reject already-queued callbacks before the C stream is torn down.
        // This matters when the replacement source mounts at the same path.
        sourceMonitorSession.end()
        sourceMutationRefreshTask?.cancel()
        sourceMutationRefreshTask = nil
        sourceMutationMonitor?.stop()
        sourceMutationMonitor = nil
        sourceMutationMonitoringActive = false
        updateDockTile()
    }

    private func sourceDidMutate(monitoredPath path: String, monitorID: UUID) {
        guard sourceMonitorSession.accepts(monitorID),
              sourcePath == path else { return }
        sourceMutationSeq += 1
        retireCurrentSourceAuthority(for: path)

        // The engine owns the active run and performs its own terminal source
        // stability scan. Avoid racing it with another inspect; the new UUID
        // still prevents that run from granting current-source eject authority.
        guard !jobs.contains(where: { $0.isRunning && $0.sourcePath == path }) else { return }

        // A camera or Finder operation commonly emits an event burst. Refresh
        // card metadata once the burst settles instead of spawning one engine
        // inspect per file.
        sourceMutationRefreshTask?.cancel()
        sourceMutationRefreshTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 450_000_000)
            guard !Task.isCancelled, let self else { return }
            // Not cancelled, so no later change replaced this refresh: it is
            // no longer pending whichever way it ends.
            self.sourceMutationRefreshTask = nil
            guard self.sourcePath == path,
                  !self.jobs.contains(where: { $0.isRunning && $0.sourcePath == path }) else { return }
            self.inspect(path)
        }
    }

    /// Idempotent within one dirty period: a burst may reach both the staged
    /// watcher and the running-job watcher, but authority needs retiring once.
    private func retireCurrentSourceAuthority(for path: String) {
        guard sourcePath == path else { return }
        stopDestinationMonitoring(forSource: path)
        if !sourceChangedSinceVerification {
            // Mint before any asynchronous work so every gate fails closed in
            // the same main-actor turn as the filesystem event.
            sourceAssignmentID = UUID()
            sourceChangedSinceVerification = true
        }
        retireSafeNotifications(for: path)
        objectWillChange.send()
        updateDockTile()
    }

    /// Staging can move to another card while this job is queued/running, so
    /// every job keeps its own recursive source watcher until terminal state.
    private func startJobSourceMonitoring(_ job: Job) -> Bool {
        let monitorID = UUID()
        let jobID = job.id
        let sourcePath = job.sourcePath
        guard let monitor = SourceMutationMonitor(
            path: job.sourcePath, filter: .sourceJunk(root: job.sourcePath),
            handler: { [weak self] in
            Task { @MainActor [weak self] in
                self?.jobSourceDidMutate(jobID: jobID,
                                         sourcePath: sourcePath,
                                         monitorID: monitorID)
            }
        }) else { return false }
        jobSourceMonitors[jobID] = JobSourceMonitorRecord(
            monitorID: monitorID, monitor: monitor)
        return true
    }

    private func jobSourceDidMutate(jobID: UUID, sourcePath: String, monitorID: UUID) {
        guard let record = jobSourceMonitors[jobID],
              record.monitorID == monitorID,
              let job = jobs.first(where: { $0.id == jobID }),
              !job.sourceMutatedAfterStart else { return }

        job.noteSourceMutation()
        retireCurrentSourceAuthority(for: sourcePath)
        retireBatchSourceAuthority(for: sourcePath)
        objectWillChange.send()
        _ = persistJournal()

        if job.phase == .queued {
            queuedParams.removeValue(forKey: job.id)
            job.enforceSourceMutationFailure()
            finalizeTerminal(job)
        } else if let process = runningProcesses[job.id], process.isRunning {
            Self.terminateEngine(process)
        }
    }

    /// Returns true when the stream observed a mutation even if its UI callback
    /// was still queued. Remove the record first so late callbacks are ignored.
    private func stopJobSourceMonitoring(_ jobID: UUID) -> Bool {
        guard let record = jobSourceMonitors.removeValue(forKey: jobID) else { return false }
        return record.monitor.stop()
    }

    // MARK: destination currency (desktop QA round 3, R3-01)

    /// Post-terminal watchers on the card roots a SAFE verdict rests on. A
    /// verdict is current only while every one of its copies is still
    /// mounted and unchanged since the verdict settled; the watchers and
    /// `refreshVolumes` retire it otherwise. Keyed by job; they are dropped
    /// whenever the job can no longer be current (a later run, re-staging or
    /// clearing its card, a batch session ending, quit).
    private var jobDestinationMonitors: [UUID: [SourceMutationMonitor]] = [:]
    private var pendingDestinationNotifications: Set<UUID> = []
    /// Jobs whose card is being listed for the last look before a release.
    private var listingCards: Set<UUID> = []

    private func destinationMonitoringSettled(jobID: UUID) {
        guard let job = jobs.first(where: { $0.id == jobID }),
              jobDestinationMonitors[jobID] != nil else { return }
        let pending = (!destinationWatchersReady(for: job) || listingCards.contains(jobID))
            && job.destinationAuthorityWithdrawn == nil
        if job.destinationCheckPending != pending { job.destinationCheckPending = pending }
        objectWillChange.send()
        updateDockTile()
        guard !pending, pendingDestinationNotifications.remove(jobID) != nil else { return }
        notify(job: job)
        settleAllDoneIfIdle()
    }

    /// True once every lane watcher for the job holds its baseline. The
    /// check suite waits on this before mutating a lane.
    func destinationWatchersReady(for job: Job) -> Bool {
        guard let monitors = jobDestinationMonitors[job.id] else { return false }
        return !monitors.isEmpty && monitors.allSatisfy { $0.isReady }
    }

    private func stopDestinationMonitoring(forSource path: String, except keep: UUID? = nil) {
        for job in jobs where job.sourcePath == path && job.id != keep {
            stopJobDestinationMonitoring(job.id)
        }
    }

    private func stopAllDestinationMonitoring() {
        for id in Array(jobDestinationMonitors.keys) { stopJobDestinationMonitoring(id) }
    }

    /// The card roots a verdict rests on: the engine's lane roots when the
    /// stream carried them, else the frozen plan's destinations plus label.
    func verdictLaneRoots(_ job: Job) -> [String] {
        if !job.laneRoots.isEmpty { return job.laneRoots }
        return job.destinations.map { ($0 as NSString).appendingPathComponent(job.label) }
    }

    /// Arm destination currency for a job that just settled SAFE. Package
    /// visibility so the check suite can drive the exact code path
    /// `finalizeTerminal` uses. Fails closed: a lane that cannot be watched
    /// withdraws authority rather than leaving an unwatched green verdict.
    @discardableResult
    func armDestinationAuthority(for job: Job) -> Bool {
        guard job.needsReleaseWatch,
              job.destinationAuthorityWithdrawn == nil,
              jobDestinationMonitors[job.id] == nil else { return false }
        let jobID = job.id
        job.destinationCheckPending = true
        job.destinationCheckAbandoned = false
        guard job.filesTotal > 0, job.verifiedFileHashes.count == job.filesTotal,
              !verdictLaneRoots(job).isEmpty else {
            withdrawDestinationAuthority(job, reason: "verified file checksums are unavailable for destination monitoring")
            return false
        }
        if let plan = job.launchPlanSnapshot {
            let pinsHold = plan.rawRoots.count == plan.rootFileIDs.count
                && plan.rawRoots.count == plan.rootVolumeUUIDs.count
                && plan.rawRoots.enumerated().allSatisfy { i, path in
                    guard let pin = plan.rootFileIDs[i], Self.fileID(path) == pin else { return false }
                    return plan.rootVolumeUUIDs[i].map { Self.volumeUUID(path) == $0 } ?? true
                }
            guard pinsHold else {
                withdrawDestinationAuthority(job, reason: "a destination drive changed before copies were rechecked")
                return false
            }
        }
        var monitors: [SourceMutationMonitor] = []
        for root in verdictLaneRoots(job) {
            guard FileManager.default.fileExists(atPath: root) else {
                for m in monitors { m.stop() }
                withdrawDestinationAuthority(job, reason: "destination \(volumeRelativePath(root)) "
                                             + "is not present after the verdict", root: root)
                return false
            }
            guard let monitor = SourceMutationMonitor(
                path: root, filter: .destinationJunk,
                judge: DestinationChangeJudge(root: root,
                                              expectedHashes: job.expectedHashes(forRoot: root),
                                              expectedIdentities: job.expectedIdentities(forRoot: root)),
                settled: { [weak self] in
                    Task { @MainActor [weak self] in self?.destinationMonitoringSettled(jobID: jobID) }
                },
                handler: { [weak self] in
                    Task { @MainActor [weak self] in
                        self?.destinationDidChange(jobID: jobID, root: root)
                    }
                }) else {
                for m in monitors { m.stop() }
                withdrawDestinationAuthority(job, reason: "destination \(volumeRelativePath(root)) "
                                             + "could not be watched for changes", root: root)
                return false
            }
            monitors.append(monitor)
        }
        jobDestinationMonitors[jobID] = monitors
        if job.awaitingApproval, job.cardListing == nil {
            // The card is already watched, so a change while this runs still counts.
            listingCards.insert(jobID)
            let path = job.sourcePath
            Task { [weak self] in
                job.cardListing = await Task.detached { CardListing(path) }.value
                self?.listingCards.remove(jobID)
                self?.destinationMonitoringSettled(jobID: jobID)
            }
        }
        return true
    }

    private func stopJobDestinationMonitoring(_ jobID: UUID) {
        let wasPending = pendingDestinationNotifications.remove(jobID) != nil
        if wasPending, let job = jobs.first(where: { $0.id == jobID }) {
            // The caller speaks for VoiceOver. Deliver one neutral
            // completion without a fresh clearance claim or eject action.
            notifyWithheld(job: job, speak: false)
        }
        if let job = jobs.first(where: { $0.id == jobID }), job.destinationCheckPending {
            // Nobody will finish this check. `dumptruck-ctl wait` must not
            // read the end of it as a pass.
            job.destinationCheckAbandoned = job.destinationAuthorityWithdrawn == nil
            job.destinationCheckPending = false
        }
        if wasPending { settleAllDoneIfIdle() }
        guard let monitors = jobDestinationMonitors.removeValue(forKey: jobID) else { return }
        for m in monitors { m.stop() }
    }

    private func destinationDidChange(jobID: UUID, root: String) {
        // Only a job still under watch may be retired by its watcher; a
        // stopped stream's late callback must not touch a superseded job.
        guard jobDestinationMonitors[jobID] != nil,
              let job = jobs.first(where: { $0.id == jobID }) else { return }
        // An unmount usually reaches us here first, as a root-changed event.
        // Same withdrawal either way; only the wording differs.
        if Self.destinationDriveIsGone(root, mountedVolumePaths: Self.mountedVolumePaths()) {
            withdrawDestinationAuthority(job, reason: "destination \(volumeRelativePath(root)) "
                                         + "is no longer mounted", root: root, ejected: true)
            return
        }
        withdrawDestinationAuthority(job, reason: "destination \(volumeRelativePath(root)) "
                                     + "changed after verification or could no longer be checked", root: root)
    }

    /// Whether the drive holding `root` is gone (ejected or unplugged), as
    /// opposed to the lane folder vanishing or changing on a drive that is
    /// still mounted. Only a drive under /Volumes can be ejected; a missing
    /// folder anywhere else was deleted, which is a change. Decides wording
    /// only, never whether authority is withdrawn (Joshua, 2026-09-28).
    nonisolated static func destinationDriveIsGone(_ root: String,
                                                   mountedVolumePaths: [String]) -> Bool {
        let prefix = "/Volumes/"
        guard root.hasPrefix(prefix),
              let name = root.dropFirst(prefix.count).split(separator: "/").first
        else { return false }
        return !mountedVolumePaths.contains(prefix + name)
    }

    /// Two folders on one drive are one unplugged drive, and a folder that
    /// was deleted or renamed on a mounted drive did not disconnect.
    nonisolated static func lostDestinationsLine(_ paths: [String], mounted: [String]) -> String {
        func list(_ names: [String]) -> String {
            names.dropLast(2).map { $0 + ", " }.joined() + names.suffix(2).joined(separator: " and ")
        }
        var drives: [String] = [], folders: [String] = []
        for path in paths {
            if destinationDriveIsGone(path, mountedVolumePaths: mounted) {
                if !drives.contains(endpointName(path)) { drives.append(endpointName(path)) }
            } else {
                folders.append(volumeRelativePath(path))
            }
        }
        var out: [String] = []
        if !drives.isEmpty {
            out.append(list(drives) + (drives.count == 1
                ? " disconnected and is no longer a destination. Reconnect it and add it again."
                : " disconnected and are no longer destinations. Reconnect them and add them again."))
        }
        if !folders.isEmpty {
            out.append(folders.count == 1
                ? "The folder \(folders[0]) is missing and is no longer a destination. Restore it and add it again."
                : "The folders \(list(folders)) are missing and are no longer destinations. Restore them and add them again.")
        }
        return out.joined(separator: " ")
    }

    static func mountedVolumePaths() -> [String] {
        (FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: nil,
                                               options: []) ?? []).map(\.path)
    }

    private func withdrawDestinationAuthority(_ job: Job, reason: String, root: String? = nil,
                                              ejected: Bool = false) {
        // Withdraw first: stopping the watch sends any held-back webhook, and
        // its words depend on why the claim was withdrawn.
        let withdrew = job.withdrawDestinationAuthority(reason, root: root, ejected: ejected)
        stopJobDestinationMonitoring(job.id)
        guard withdrew else { return }
        if !ejected { shootBook.record(job) }
        retireSafeNotifications(for: job.sourcePath)
        // Also the only word VoiceOver gets if this lands before the
        // post-copy check finished and "safe to clear" was still held back.
        announce("\(job.label): keep the card. Its copies need checking again.")
        _ = persistJournal()   // the warning line travels with the record
        objectWillChange.send()
        updateDockTile()
    }

    /// Called from every volume refresh: an unmounted destination is the
    /// cable-pull case. The FSEvents root-changed event usually lands first;
    /// this is the second line for the notification path.
    private func retireVerdictsWithMissingDestinations() {
        let mounted = Self.mountedVolumePaths()
        for job in jobs where jobDestinationMonitors[job.id] != nil {
            for root in verdictLaneRoots(job)
            where !FileManager.default.fileExists(atPath: root) {
                if Self.destinationDriveIsGone(root, mountedVolumePaths: mounted) {
                    withdrawDestinationAuthority(job, reason: "destination \(volumeRelativePath(root)) "
                                                 + "is no longer mounted", root: root, ejected: true)
                } else {
                    // The drive is still here but the lane folder is not:
                    // deleted or moved, which is a change, not an ejection.
                    withdrawDestinationAuthority(job, reason: "destination \(volumeRelativePath(root)) "
                                                 + "is missing after verification", root: root)
                }
                break
            }
        }
    }

    // MARK: two-sided assignment

    /// Published SNAPSHOTS of the candidate lists, recomputed only when
    /// volumes or staging actually change (property observers on volumes /
    /// sourcePath / destinationPaths / folderEndpoints). Views read THESE:
    /// the computed lists below call `pathsOverlap`, which resolves symlinks
    /// on disk, and a candidate list computed from a view body put that I/O
    /// on the main render loop with a wedged-mount hazard (codex v0.4.x
    /// review F5 — the same class as Ox F3's statfs-in-body).
    @Published private(set) var sourceCandidatesSnapshot: [Endpoint] = []
    @Published private(set) var destinationCandidatesSnapshot: [Endpoint] = []

    private func observeBatchCandidates() {
        batchCandidatesSubscription = batchStagingModel.$candidates.sink { [weak self] candidates in
            // Published sends before assignment. Use the incoming list so a
            // staged card disappears immediately and removal restores it.
            self?.refreshCandidateSnapshots(batchPaths: candidates.map(\.path))
        }
    }

    private var stagedSourcePaths: [String] {
        (sourcePath.map { [$0] } ?? []) + batchStagingModel.candidates.map(\.path)
    }

    private func candidateEndpoints(batchPaths: [String], role: EndpointRole) -> [Endpoint] {
        let sources = (sourcePath.map { [$0] } ?? []) + batchPaths
        return allEndpoints.filter { endpoint in
            !sources.contains { role == .source ? endpoint.path == $0 : pathsOverlap(endpoint.path, $0) }
                && !destinationPaths.contains { pathsOverlap(endpoint.path, $0) }
        }
    }

    private func refreshSameDriveSnapshot() {
        var byUUID: [String: [String]] = [:]
        for p in destinationAnchorsWithoutExtraFolders {
            if let uuid = Self.volumeUUID(p) { byUUID[uuid, default: []].append(p) }
        }
        let grouped = Set(byUUID.values.filter { $0.count > 1 }.flatMap { $0 })
        // Assign only on change: the volume refresh rewrites this every pass.
        if grouped != sameDriveDestinationPaths { sameDriveDestinationPaths = grouped }
    }

    private func refreshCandidateSnapshots(batchPaths: [String]? = nil) {
        let paths = batchPaths ?? batchStagingModel.candidates.map(\.path)
        sourceCandidatesSnapshot = candidateEndpoints(batchPaths: paths, role: .source)
        destinationCandidatesSnapshot = candidateEndpoints(batchPaths: paths, role: .destination)
    }

    /// Everything eligible to be offered as a source. Off the render path —
    /// views take `sourceCandidatesSnapshot`.
    var sourceCandidates: [Endpoint] {
        candidateEndpoints(batchPaths: batchStagingModel.candidates.map(\.path), role: .source)
    }

    /// Everything eligible to be offered as a destination. Off the render
    /// path — views take `destinationCandidatesSnapshot`.
    var destinationCandidates: [Endpoint] {
        candidateEndpoints(batchPaths: batchStagingModel.candidates.map(\.path), role: .destination)
    }

    private var allEndpoints: [Endpoint] {
        volumes.map { Endpoint(path: $0.path, kind: .volume) }
            + folderEndpoints.filter { fe in !volumes.contains { $0.path == fe.path } }
    }

    func endpointDisplayName(_ path: String) -> String {
        if let exact = volumes.first(where: { $0.path == path }) {
            // Two cards from one camera both mount as "NO NAME"; macOS tells
            // them apart only by the mount folder ("/Volumes/NO NAME 1"), so
            // the rows must too (Joshua, 2026-09-28). In-memory list, no I/O.
            let folder = (path as NSString).lastPathComponent
            if folder != exact.name,
               volumes.contains(where: { $0.path != path && $0.name == exact.name }) {
                return "\(exact.name) (\(folder))"
            }
            return exact.name
        }
        if let picked = LooseSourceStaging.displayName(for: path) { return picked }
        return URL(fileURLWithPath: path).lastPathComponent
    }

    // MARK: continuation proposal (2026-08-26 facelift)

    /// The one-click continuation offer for a KNOWN card, shown by the bench
    /// in place of manual staging. Everything here is derived from engine
    /// facts, never inferred: the card registry's recorded card-root folders
    /// (`inspection.previousDestinations`, engine `identity.record_offload`),
    /// intersected with the 30s `volumes` snapshot. Pure string work over
    /// published state — NSString path ops, never `URL(fileURLWithPath:)`,
    /// which stats the filesystem; no statfs, no FileManager, no symlink
    /// resolution in a computed var a body reads (Ox review F3). The full
    /// assignment and start gates still run on click; this only PROPOSES.
    struct ContinuationProposal {
        /// What Continue stages: anchor roots, or mirror folders ABOVE the
        /// rendered Organize path — NEVER the recorded card-root parent
        /// itself, because that parent already embeds the rendered folder
        /// template and buildPlan renders the template again at Start
        /// (facelift review, CRITICAL 1: staging the parent double-nested
        /// the tree — /Raws/Raws/CARD_A — and silently re-copied the card).
        let stagingTargets: [String]
        /// Containing volume root per staging target, same order.
        let anchors: [String]
        /// The one mirrored suffix under every anchor ("" = volume root).
        let relativePath: String
        /// Previously used card roots that are NOT part of this proposal
        /// (unmounted, or off-volume) — stated on the banner, never
        /// silently dropped.
        let unreachablePriors: Int
        /// The Organize render the tail match succeeded against. Continue
        /// FREEZES this into the launch (`continuationFreeze`)
        /// so Start cannot re-render it differently — a {JobID} token draws
        /// a fresh ID and a {Date} template can roll past midnight between
        /// the match and the click, and either would write a folder that is
        /// not the one the banner promised (codex v0.4.x review, F1).
        let organizationRender: String
        /// The recorded card folders the proposal relies on. Continue checks
        /// they still exist, since a drive is matched by its name only.
        let cardRoots: [String]
    }

    /// Why the last Continue click did not stage, shown under that button.
    @Published var continuationRefusal: String?

    /// Everything the Continue click promised, frozen together. A bare
    /// render string leaked: a mirrored-folder edit after a blocked Continue
    /// left the old render armed for a DIFFERENT layout (codex verify F3),
    /// so buildPlan consumes the render only when EVERY frozen field still
    /// matches the plan it is building.
    struct ContinuationFreeze {
        let sourcePath: String
        let anchors: [String]
        let relativePath: String
        let label: String
        let organizationRender: String
    }

    /// One-shot: set by continueKnownCard, consumed by the next matching
    /// buildPlan, invalidated by any staging or label change (every
    /// stagedRetryPlan-invalidation site, the label observer, and the
    /// mirrored-folder observer). Never survives into an unrelated start.
    private(set) var continuationFreeze: ContinuationFreeze?

    /// The Organize-template render the plan builder will produce at Start,
    /// computed with the same context (jobID stays "PREVIEW", exactly like
    /// the destination card's preflight — a {JobID} template therefore never
    /// matches a recorded path and the proposal correctly refuses).
    private var proposalOrganizationRender: String {
        let d = UserDefaults.standard
        let context = TemplateContext(
            project: d.string(forKey: Pref.projectName) ?? "",
            volumeName: sourcePath.map(LooseSourceStaging.templateVolumeName) ?? "",
            cardLabel: label,
            date: Date(),
            cameraFormat: (inspection?.formatName == "?" ? "" : (inspection?.formatName ?? "")).replacingOccurrences(of: "/", with: "-"),
            reel: inspection?.reelName ?? "",
            jobID: "PREVIEW"
        )
        return TemplateRenderer.render(
            d.string(forKey: Pref.folderTemplate) ?? "", context: context)
    }

    /// nil unless: the card is known, nothing is staged as a destination yet,
    /// at least one previously used card root (whose folder name matches the
    /// CURRent continuation key) sits on a mounted volume, every reachable
    /// prior agrees on one mirrored suffix, and today's Organize render
    /// reproduces each recorded path's tail exactly. Any reachable prior the
    /// template cannot reproduce (template changed since the recorded run, a
    /// {JobID} token, a {Date} token on a different day) fails the WHOLE
    /// proposal — the bench falls back to manual staging rather than ever
    /// proposing a folder that is not literally the card's existing one.
    var continuationProposal: ContinuationProposal? {
        guard let ins = inspection, ins.known,
              destinationPaths.isEmpty,
              !label.isEmpty,
              !ins.previousDestinations.isEmpty else { return nil }
        // Only roots that are literally this card's current folder name —
        // a stale root from an earlier label must not resurrect that label.
        let matching = ins.previousDestinations.filter {
            ($0 as NSString).lastPathComponent == label
        }
        guard !matching.isEmpty else { return nil }
        let orgRender = proposalOrganizationRender
        var stagingTargets: [String] = []
        var anchors: [String] = []
        var rels = Set<String>()
        var cardRoots: [String] = []
        var unreachable = 0
        for root in matching {
            guard let vol = volumes.first(where: {
                root == $0.path || root.hasPrefix($0.path + "/")
            }) else { unreachable += 1; continue }
            let parent = (root as NSString).deletingLastPathComponent
            guard parent == vol.path || parent.hasPrefix(vol.path + "/") else {
                unreachable += 1; continue
            }
            // Strip the rendered Organize tail: buildPlan will re-create it
            // at Start, so staging must stop ABOVE it. The stripped target
            // must still sit at-or-inside its anchor — a render that eats
            // into the anchor path itself is a mismatch, not a target.
            let target: String
            if orgRender.isEmpty {
                target = parent
            } else if parent.hasSuffix("/" + orgRender) {
                target = String(parent.dropLast(orgRender.count + 1))
            } else {
                return nil   // template cannot reproduce this recorded path
            }
            guard target == vol.path || target.hasPrefix(vol.path + "/") else {
                return nil
            }
            let rel = target == vol.path
                ? "" : String(target.dropFirst(vol.path.count + 1))
            // EVERY reachable prior votes on the mirrored suffix (facelift
            // review: inserting after the dedupe let same-drive conflicts
            // slip past the one-suffix guard by registry order)…
            rels.insert(rel)
            cardRoots.append(root)
            // …then one target per physical anchor: a card that historically
            // used two folders on one drive is one copy, not two — and its
            // conflicting suffixes now refuse the proposal above.
            guard !anchors.contains(vol.path) else { continue }
            stagingTargets.append(target)
            anchors.append(vol.path)
        }
        guard !stagingTargets.isEmpty, rels.count == 1 else { return nil }
        return ContinuationProposal(stagingTargets: stagingTargets,
                                    anchors: anchors,
                                    relativePath: rels.first ?? "",
                                    unreachablePriors: unreachable,
                                    organizationRender: orgRender,
                                    cardRoots: cardRoots)
    }

    /// Whether a staged lane writes into a card folder this card used before.
    /// nil when the card is not known or nothing is staged. Pure strings, no
    /// stat: it renders in the bench body (Ox F3).
    var stagedLanesContinueCard: Bool? {
        guard !label.isEmpty, !destinationPaths.isEmpty else { return nil }
        let lanes = effectiveDestinations(destinationPaths, forSource: sourcePath)
            .map { ($0 as NSString).appendingPathComponent(label) }
        return Self.lanesContinueCard(lanes, inspection: inspection)
    }

    /// Staged drives with less free space than the whole card. Silent for a
    /// drive that already holds this card's folder: topping it up needs
    /// less, and its line still shows the numbers. Silent too once this card
    /// is copying to the drive or verified on it. A warning only.
    var stagedDrivesTooSmall: [(path: String, free: Int64)] {
        guard let bytes = inspection?.bytes, bytes > 0 else { return [] }
        return destinationPaths.compactMap { path in
            let lanes = effectiveDestinations([path], forSource: sourcePath)
                .map { ($0 as NSString).appendingPathComponent(label) }
            guard Self.lanesContinueCard(lanes, inspection: inspection) != true, !stagedCardIsOn(path),
                  let free = stagedCapacity(path)?.free, free < bytes else { return nil }
            return (path, free)
        }
    }

    private func stagedCardIsOn(_ path: String) -> Bool {
        guard stagedRetryPlan == nil else { return false }
        let roots = effectiveDestinations([path], forSource: sourcePath)
        return jobs.contains { job in
            job.sourcePath == sourcePath && job.label == label && job.verdictIsFresh(for: sourceAssignmentID)
                && (job.isRunning || (job.phase == .done && job.fullyVerified && !job.hasCustodyFailure))
                && roots.contains { root in
                    // {JobID} in the folder template reads PREVIEW here and
                    // eight characters of an ID in the job's own folder.
                    let id = NSRegularExpression.escapedPattern(for: root)
                        .replacingOccurrences(of: "PREVIEW", with: "[0-9A-F]{8}")
                    return job.destinations.contains {
                        $0 == root || $0.range(of: "^\(id)$", options: .regularExpression) != nil
                    }
                }
        }
    }

    /// The same warning for the setup card and `dumptruck-ctl`. The engine
    /// refuses the whole job when one drive can't hold it.
    var stagedSpaceWarning: String? {
        let small = stagedDrivesTooSmall
        guard !small.isEmpty, let bytes = inspection?.bytes else { return nil }
        return small.map { "\(endpointDisplayName($0.path)) has \(bytesString($0.free)) free" }.joined(separator: ", ")
            + ", and this card is \(bytesString(bytes)). The copy may not fit. Free up space or choose another drive."
    }

    /// Free space from memory, never statfs in a view body: a stalled mount
    /// would freeze the window.
    func stagedCapacity(_ path: String) -> (free: Int64, total: Int64)? {
        if let volume = volumes.first(where: { pathIsAtOrInsideLexically(path, root: $0.path) }) {
            guard let free = volume.freeBytes, let total = volume.totalBytes else { return nil }
            return (free, total)
        }
        return folderSpace[path]
    }

    /// Free space for destination folders outside /Volumes, which the volume
    /// snapshot leaves out. One look at a time per folder, so a stalled
    /// network mount cannot pile up threads.
    @Published private(set) var folderSpace: [String: (free: Int64, total: Int64)] = [:]
    private var folderLooks: Set<String> = []

    private func measureFolderSpace() {
        for path in destinationPaths where !path.hasPrefix("/Volumes/") && !folderLooks.contains(path) {
            folderLooks.insert(path)
            DispatchQueue.global(qos: .utility).async { [weak self] in
                let space = Volume.capacity(ofPath: path)
                Task { @MainActor in
                    guard let self else { return }
                    self.folderLooks.remove(path)
                    if self.folderSpace[path]?.free != space?.free { self.folderSpace[path] = space }
                }
            }
        }
    }

    static func lanesContinueCard(_ lanes: [String], inspection: CardInspection?) -> Bool? {
        // No recorded folders (an older card record): no claim either way.
        guard let ins = inspection, ins.known, !lanes.isEmpty,
              !ins.previousDestinations.isEmpty else { return nil }
        return lanes.contains {
            BatchCardNaming.laneBelongsToCard($0, known: true,
                previousDestinations: ins.previousDestinations, resolve: { $0 })
        }
    }

    /// The banner's Continue button: stage the proposal, then start. Every
    /// path runs the ordinary assignment gate and `startOrExplain` — a block
    /// explains itself exactly like a manual click (never a silently dead
    /// control), and nothing weaker than the normal start can launch here.
    func continueKnownCard() {
        continuationRefusal = nil
        guard let proposal = continuationProposal else { return }
        // Another drive with the same name mounts at the same path; the
        // card's own folder on it is what tells them apart.
        if let missing = proposal.cardRoots.first(where: { !FileManager.default.fileExists(atPath: $0) }) {
            let drive = proposal.anchors.first(where: { missing.hasPrefix($0 + "/") })
                .map(endpointDisplayName) ?? "The drive"
            let reason = "\(drive) is mounted but has no \(label) folder where this card went before. "
                + "It may be a different drive with the same name. Use Set Up Manually to choose the drive."
            lastSetupError = reason
            continuationRefusal = reason
            return
        }
        for target in proposal.stagingTargets {
            guard assign(target, as: .destination) else {
                continuationRefusal = lastSetupError
                return
            }
        }
        // AFTER the assigns (which clear it, like every staging mutation):
        // freeze the WHOLE promise — source, anchors, mirrored suffix,
        // label, render — so Start writes the folder the banner named and
        // nothing else can inherit the render (codex F1 + verify F3).
        guard let src = sourcePath else { return }
        continuationFreeze = ContinuationFreeze(
            sourcePath: src,
            anchors: proposal.anchors,
            relativePath: proposal.relativePath,
            label: label,
            organizationRender: proposal.organizationRender)
        startStagedCardOrExplain()
        // The freeze must not outlive this click: a successful start consumed
        // it synchronously above, and on ANY blocked or failed outcome it is
        // disarmed here — so no later manual Start can consume a render the
        // rail preview never showed (codex verify round 3, NEW 2).
        continuationFreeze = nil
    }

    /// Overlap runs both ways: a drive dropped as a destination may CONTAIN
    /// the source, not only sit inside it, and the old wording ("a destination
    /// inside the source") described the wrong case (Joshua, 2026-09-28).
    static let sourceOverlapReason = "That folder overlaps the source (one is inside "
        + "the other), so the copy would end up copying itself."

    /// A folder on the drive that holds the source. Its drive root becomes
    /// the destination, which contains the source, so Start used to refuse
    /// later with a message about the card name.
    static func sourceDriveReason(_ drive: String) -> String {
        "\(drive) also holds the source. Copies go to the same folder path on each whole drive, "
            + "so choose a folder on a different drive."
    }

    /// Shared with the control socket so the window and dumptruck-ctl say the same thing.
    static func destinationOverlapReason(_ name: String) -> String {
        "\(name) overlaps a destination already staged, so the destinations did not change."
    }

    /// nil when the assignment is legal; otherwise the reason it is not —
    /// the startOrExplain doctrine extended to assignment: never a silently
    /// dead control (Opus workbench spec §2.5).
    func assignmentBlockedReason(_ path: String, as role: EndpointRole) -> String? {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir),
              isDir.boolValue else {
            return "Only an existing folder or mounted volume can be assigned."
        }
        // A transfer only reads its source, so name what it is doing. A
        // path that overlaps both reports the write.
        // A card can go to a drive that an archive is using.
        let running = jobs.filter { $0.isRunning && !(role == .destination && archiveAllowsDestination($0, path)) }
        if running.contains(where: { $0.destinations.contains { pathsOverlap($0, path) } }) {
            return "\(endpointDisplayName(path)) is being written by a running transfer. "
                 + "Wait for it to finish before using it here."
        }
        if running.contains(where: { pathsOverlap($0.sourcePath, path) }) {
            return "\(endpointDisplayName(path)) is being read by a running transfer. "
                 + "Wait for it to finish before using it here."
        }
        if role == .destination, stagedSourcePaths.contains(where: { pathsOverlap(path, $0) }) {
            return Self.sourceOverlapReason
        }
        if role == .source, destinationPaths.contains(where: { pathsOverlap($0, path) }) {
            return "\(endpointDisplayName(path)) is already a destination for this card."
        }
        return nil
    }

    /// True when `job` is an archive and `path` is a folder or drive above the
    /// archive's own folders. A card copied there gets its own folder, so it
    /// does not have to wait. The archive's folders themselves stay off limits.
    func archiveAllowsDestination(_ job: Job, _ path: String) -> Bool {
        guard job.launchPlanSnapshot?.shoot?.parentRun != nil else { return false }
        let chosen = resolvedPath(path)
        return ([job.sourcePath] + job.destinations + job.laneRoots).map(resolvedPath).allSatisfy {
            chosen != $0 && !chosen.hasPrefix($0 + "/")
        }
    }

    @discardableResult
    func assign(_ rawPath: String, as role: EndpointRole) -> Bool {
        // Standardize at INGRESS (click-time; I/O is fine here): a dropped
        // URL's `.path` can carry repeated slashes or "." segments, which
        // the lexical containment helpers would miscompare and journal
        // validation would refuse — disabling journal writes for the whole
        // process (codex verify round 3, NEW 3).
        let path = URL(fileURLWithPath: rawPath).standardizedFileURL.path
        if let reason = assignmentBlockedReason(path, as: role) {
            lastSetupError = reason
            return false
        }
        lastSetupError = nil
        // Before the tile append below: this path can still refuse (symlink,
        // leaves its drive), and it adds its own tile once its gates pass.
        if role == .destination, let volume = containingVolume(for: path), path != volume.path {
            return setMirroredDestinationFolder(path, anchor: volume.path)
        }
        // Finder drops and Open-panel picks share this path. Any chosen
        // subfolder (including one under /Volumes) must remain in AVAILABLE
        // after it is unassigned; only exact mounted-volume roots are already
        // represented by `volumes`.
        if !volumes.contains(where: { $0.path == path }),
           !folderEndpoints.contains(where: { $0.path == path }) {
            folderEndpoints.append(Endpoint(path: path, kind: .folder))
        }
        switch role {
        case .source: setSource(path)
        case .destination:
            if !destinationPaths.contains(path) { toggleDestination(path) }
            // toggleDestination refuses an overlap by setting the reason; it was cleared above.
            return lastSetupError == nil
        }
        return true
    }

    /// A multi-item DROP on the destinations rail, committed all-or-nothing.
    /// One-at-a-time assigns were wrong twice over (codex v0.4.x review,
    /// F3): each nested folder REPLACES the one shared mirrored suffix, so
    /// dropping /A/Foo + /B/Bar silently retargeted both anchors at Bar; and
    /// a later success cleared the earlier item's refusal from
    /// lastSetupError. Validate every item first — including the symlink
    /// gates setMirroredDestinationFolder would apply — refuse the whole
    /// drop with the first reason if anything fails, and commit only a
    /// selection the shared-suffix model can actually represent.
    /// Ingress standardization for DROPPED paths, shared by every drop entry
    /// point: one canonical spelling per item, order-preserving dedupe — a
    /// noncanonical spelling of a volume root must never survive to endpoint
    /// identity (codex verify round 4: `/Volumes//BACKUP/.` entered
    /// folderEndpoints as a second logical endpoint for a mounted volume).
    static func standardizedDropPaths(_ raw: [String]) -> [String] {
        var seen = Set<String>()
        var out: [String] = []
        for path in raw {
            let std = URL(fileURLWithPath: path).standardizedFileURL.path
            if seen.insert(std).inserted { out.append(std) }
        }
        return out
    }

    /// A card dragged from one rail to the other, or back onto the shelf, is
    /// changing role, not colliding with itself. Before a drop is gated, the
    /// exact staged paths in the drop (never a folder inside one) leave the
    /// roles they hold: `except` names the role the drop is moving INTO, so
    /// a drop on the destinations rail releases source and batch roles, a
    /// drop on the sources rail releases destination roles, and nil (the
    /// shelf) releases everything. A path a running transfer is using keeps
    /// its role; on a rail the gate after this refuses it with the running
    /// reason, and the shelf drop reports it through
    /// `pathsHeldByRunningTransfer`.
    /// Joshua, 2026-10-05: dragging the staged card to the other rail was
    /// refused as "overlaps the source", and nothing took a drag back.
    @discardableResult
    func releaseStaged(_ rawPaths: [String], except keep: EndpointRole? = nil) -> Bool {
        let paths = Self.standardizedDropPaths(rawPaths)
        let held = Set(pathsHeldByRunningTransfer(paths))
        var released = false
        for path in paths {
            if held.contains(path) { continue }
            if keep != .source {
                if sourcePath == path {
                    clearSource()
                    released = true
                }
                if let candidate = batchStagingModel.candidates.first(where: { $0.path == path }) {
                    batchStagingModel.removeCandidate(id: candidate.id, appModel: self)
                    releaseLooseSourceIfUnused(path)
                    released = true
                }
            }
            if keep != .destination, destinationPaths.contains(path) {
                unassignDestination(path)
                released = true
            }
        }
        return released
    }

    /// The dropped paths a running transfer is reading or writing. They
    /// keep their role, and the shelf uses this to say why one bounced.
    func pathsHeldByRunningTransfer(_ rawPaths: [String]) -> [String] {
        Self.standardizedDropPaths(rawPaths).filter { path in
            jobs.contains { $0.isRunning &&
                ([$0.sourcePath] + $0.destinations).contains(where: { pathsOverlap($0, path) }) }
        }
    }

    @discardableResult
    func assignDroppedDestinations(_ rawPaths: [String]) -> Bool {
        let paths = Self.standardizedDropPaths(rawPaths)
        guard !paths.isEmpty else { return false }
        // Of two nested folders, one would replace the other below without a
        // word. Refused first, so a source among them keeps its place.
        let plain = paths.filter { containingVolume(for: $0) == nil }
        if let inner = plain.first(where: { path in
            plain.contains { $0 != path && pathIsAtOrInsideLexically(path, root: $0) }
        }) {
            lastSetupError = "\(endpointDisplayName(inner)) is inside another folder you chose, "
                + "so the destinations did not change. Choose separate folders."
            return false
        }
        let shared = Set(paths.compactMap { path in
            containingVolume(for: path).flatMap { volume in
                path == volume.path ? nil : DestinationFolderProjection.relativePath(selected: path, under: volume.path)
            }
        })
        guard shared.count <= 1 else {
            lastSetupError = "Dropped folders sit at different paths on their drives. "
                + "Destinations share one folder path. Drop drive roots, or "
                + "folders with the same path on each drive."
            return false
        }
        releaseStaged(paths, except: .destination)
        var nestedRels = Set<String>()
        var nestedPaths: [String] = []
        var plainFolders: [String] = []
        var anchors: [String] = []
        for path in paths {
            if let reason = assignmentBlockedReason(path, as: .destination) {
                lastSetupError = reason
                return false
            }
            guard let vol = containingVolume(for: path) else {
                // A folder that is not on a /Volumes drive (the boot disk, a
                // network share) is its own anchor, exactly as the Choose
                // Folder path and single-item assign() already treat it.
                // Only the drop path refused these (Joshua, 2026-09-15).
                plainFolders.append(path)
                if !anchors.contains(path) { anchors.append(path) }
                continue
            }
            if path != vol.path {
                // The mirrored-folder symlink gates, run during VALIDATION —
                // the commit below calls nothing fallible.
                let standard = URL(fileURLWithPath: path).standardizedFileURL.path
                let anchorStandard = URL(fileURLWithPath: vol.path).standardizedFileURL.path
                guard DestinationPathCheck.unsafeComponent(from: anchorStandard, to: standard) == nil,
                      let rel = DestinationFolderProjection.relativePath(
                          selected: path, under: vol.path) else {
                    lastSetupError = "That folder uses a symlink. Choose the real folder so the same path can be used on every drive."
                    return false
                }
                if stagedSourcePaths.contains(where: { pathsOverlap(vol.path, $0) }) {
                    lastSetupError = Self.sourceDriveReason(endpointDisplayName(vol.path))
                    return false
                }
                nestedRels.insert(rel)
                nestedPaths.append(path)
            }
            if !anchors.contains(vol.path) { anchors.append(vol.path) }
        }
        // Publish ONCE from the validated values (codex verify F4): the old
        // commit re-ran per-item assign(), whose gates could fail on a
        // filesystem change between validation and commit and leave a
        // partial selection behind a success return. Nothing below can fail.
        stagedRetryPlan = nil
        stagedRetryJobID = nil
        stagedRetryLabel = nil
        continuationFreeze = nil
        for folder in nestedPaths + plainFolders
        where !folderEndpoints.contains(where: { $0.path == folder }) {
            folderEndpoints.append(Endpoint(path: folder, kind: .folder))
        }
        var roots = destinationPaths
        for anchor in anchors where !roots.contains(anchor) {
            // One anchor per physical tree, same as the single-item path.
            roots.removeAll {
                pathIsAtOrInsideLexically($0, root: anchor)
                    || pathIsAtOrInsideLexically(anchor, root: $0)
            }
            roots.append(anchor)
        }
        destinationPaths = roots
        if let rel = nestedRels.first { destinationFolderRelativePath = rel }
        rememberCurrentIngestDestinations()
        lastSetupError = nil
        return true
    }

    func unassignDestination(_ path: String) {
        stagedRetryPlan = nil
        continuationFreeze = nil
        stagedRetryJobID = nil
        stagedRetryLabel = nil
        destinationPaths.removeAll { $0 == path || isExtraFolder($0, onDrive: path) }
        if destinationPaths.isEmpty { destinationFolderRelativePath = "" }
        rememberCurrentIngestDestinations()
        // Removing a destination is the usual fix for the refusal on screen
        // (an overlap, a full drive); a stale one reads as a live problem.
        lastSetupError = nil
    }

    private func isExtraFolder(_ candidate: String, onDrive anchor: String) -> Bool {
        exactDestinationRoots.contains(candidate)
            && !exactDestinationRoots.contains(anchor)
            && pathIsAtOrInsideLexically(candidate, root: anchor)
    }

    func toggleDestination(_ path: String) {
        // A refused overlap changes nothing, so it must not drop a staged retry either.
        let overlapsSource = sourcePath.map { pathsOverlap(path, $0) } ?? false
        if !destinationPaths.contains(path), !overlapsSource,
           destinationPaths.contains(where: { pathsOverlap($0, path) }) {
            lastSetupError = Self.destinationOverlapReason(endpointDisplayName(path))
            return
        }
        stagedRetryPlan = nil
        continuationFreeze = nil
        stagedRetryJobID = nil
        stagedRetryLabel = nil
        if destinationPaths.contains(path) {
            destinationPaths.removeAll { $0 == path || isExtraFolder($0, onDrive: path) }
            if destinationPaths.isEmpty { destinationFolderRelativePath = "" }
            rememberCurrentIngestDestinations()
            lastSetupError = nil
        } else if let src = sourcePath, pathsOverlap(path, src) {
            lastSetupError = Self.sourceOverlapReason
        } else if !destinationPaths.contains(where: { pathsOverlap($0, path) }) {
            destinationPaths.append(path)
            rememberCurrentIngestDestinations()
        }
    }

    /// True when one path contains the other (or they are the same).
    /// Symlinks are resolved: an interlock that compares unresolved text can
    /// clear a volume a job is actually writing through a link.
    func pathsOverlap(_ a: String, _ b: String) -> Bool {
        let ra = resolvedPath(a), rb = resolvedPath(b)
        return ra == rb || ra.hasPrefix(rb + "/") || rb.hasPrefix(ra + "/")
    }

    private func resolvedPath(_ path: String) -> String {
        if readingForDisplay, let known = displayPaths[path] { return known }
        let resolved = (URL(fileURLWithPath: path).standardizedFileURL.path as NSString).resolvingSymlinksInPath
        if readingForDisplay { displayPaths[path] = resolved }
        return resolved
    }

    /// Paths already resolved for a rail row, kept until the drives change
    /// (at most the 30 s volume poll). Every row walks every job, so each
    /// progress tick used to resolve every recorded path on disk again and
    /// the window got slower as the history grew (audit, 2026-12-28).
    private var displayPaths: [String: String] = [:]
    private var readingForDisplay = false

    /// Runs a read that only decides what a view draws. Nothing that acts
    /// may use it: a click resolves the paths again before it ejects.
    func forDisplay<T>(_ read: () -> T) -> T {
        let outer = readingForDisplay
        readingForDisplay = true
        defer { readingForDisplay = outer }
        return read()
    }

    func chooseFolder(as role: String) {
        chooseFolder(inside: nil, as: role == "source" ? .source : .destination)
    }

    /// ⇧⌘O and the destination card's folder button: pick the mirrored
    /// folder inside a staged destination drive. It used to live only in the
    /// card's right-click menu, so a drive dragged onto the destination rail
    /// had no visible way to choose a folder on it (Joshua, 2026-09-28).
    /// With one staged drive the picker opens inside it; with several it is
    /// unbounded, and the chosen folder's own drive anchors the mirror.
    func chooseDestinationFolder(on drive: String? = nil) {
        chooseFolder(inside: destinationFolderBoundary(on: drive), as: .destination)
    }

    /// The drive the mirrored-folder picker is held inside: the one named,
    /// else the only staged destination drive, else none.
    func destinationFolderBoundary(on drive: String? = nil) -> String? {
        if let drive { return drive }
        var drives: [String] = []
        for path in destinationPaths {
            if let volume = containingVolume(for: path), !drives.contains(volume.path) {
                drives.append(volume.path)
            }
        }
        return drives.count == 1 ? drives[0] : nil
    }

    /// First-class nested-folder picker for both rails. When opened from a
    /// drive row, the result must remain inside that drive. A destination
    /// choice becomes the shared mirrored folder; a source choice is the
    /// exact subtree the engine will inspect and offload.
    func chooseFolder(inside boundary: String?, as role: EndpointRole) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = role == .destination
        panel.directoryURL = boundary.map { URL(fileURLWithPath: $0) }
        panel.prompt = role == .source ? "Use as Source" : "Select Folder"
        if role == .destination {
            panel.message = "Copies go into this folder. The same folder path is used on all destinations."
        }
        if panel.runModal() == .OK, let path = panel.url?.path {
            _ = useChosenFolder(path, inside: boundary, as: role)
        }
    }

    /// What the folder picker does with the folder it returns. The control
    /// socket's set-mirror-folder lands here too, so a typed path passes the
    /// same boundary, symlink and overlap gates as a picked one. On refusal
    /// the reason is in `lastSetupError`.
    @discardableResult
    func useChosenFolder(_ path: String, inside boundary: String?, as role: EndpointRole) -> Bool {
        if let boundary,
           DestinationFolderProjection.relativePath(selected: path, under: boundary) == nil {
            lastSetupError = "Choose a folder inside \(endpointDisplayName(boundary))."
            return false
        }
        if role == .destination,
           let anchor = boundary ?? containingVolume(for: path)?.path {
            return setMirroredDestinationFolder(path, anchor: anchor)
        }
        return assign(path, as: role)
    }

    /// Pick clips as the source, the panel's version of dropping files on
    /// the rail. Files on a drive copy straight from it (a selection set);
    /// files on this Mac stage as clones. Opened from a drive, the panel
    /// starts there. When opened from a staged source card, the pick
    /// replaces that source instead of creating a batch beside it.
    func chooseSourceFiles(inside start: String? = nil, replacingCurrentSource: Bool = false) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = true
        panel.directoryURL = start.map { URL(fileURLWithPath: $0) }
        panel.prompt = "Use as Source"
        panel.message = "Pick the clips to offload. Hold ⌘ or ⇧ to pick several."
        guard panel.runModal() == .OK, !panel.urls.isEmpty else { return }
        _ = stagePickedSourceFiles(panel.urls.map(\.path),
                                   replacingCurrentSource: replacingCurrentSource)
    }

    @discardableResult
    func stagePickedSourceFiles(_ rawPaths: [String], replacingCurrentSource: Bool) -> Bool {
        guard replacingCurrentSource else {
            return stageDroppedSources(rawPaths) != nil
        }
        let split: (ordered: [String], stagedSet: String?)
        do {
            split = try Self.splitDroppedPaths(rawPaths)
        } catch {
            lastSetupError = error.localizedDescription
            return false
        }
        guard split.ordered.count == 1 else {
            if let stagedSet = split.stagedSet { LooseSourceStaging.remove(stagedSet) }
            return false
        }
        let staged = split.ordered[0]
        let origin = LooseSourceStaging.sourceLocationForDisplay(staged)
        if !origin.isEmpty, origin != staged,
           let reason = assignmentBlockedReason(origin, as: .source) {
            lastSetupError = reason
            if let stagedSet = split.stagedSet { LooseSourceStaging.remove(stagedSet) }
            return false
        }
        if assign(staged, as: .source) {
            return true
        }
        if let stagedSet = split.stagedSet { LooseSourceStaging.remove(stagedSet) }
        return false
    }

    /// Set/replace the shared destination folder from a real folder on one
    /// drive. Only the chosen folder must already exist. Peer folders on all
    /// other destinations are planned now and created atomically at launch.
    @discardableResult
    private func setMirroredDestinationFolder(_ selected: String, anchor: String) -> Bool {
        guard let relative = DestinationFolderProjection.relativePath(
            selected: selected, under: anchor) else {
            lastSetupError = "Choose a folder inside \(endpointDisplayName(anchor))."
            return false
        }
        // Refuse symlink redirection at selection time, before the displayed
        // relative path can claim one drive while resolving onto another.
        let selectedStandard = URL(fileURLWithPath: selected).standardizedFileURL.path
        let anchorStandard = URL(fileURLWithPath: anchor).standardizedFileURL.path
        guard DestinationPathCheck.isContained(selectedStandard, in: anchorStandard) else {
            lastSetupError = "That folder leaves its drive. Choose a real folder on the destination drive."
            return false
        }
        guard DestinationPathCheck.unsafeComponent(from: anchorStandard, to: selectedStandard) == nil else {
            lastSetupError = "That folder uses a symlink. Choose the real folder so the same path can be used on every drive."
            return false
        }
        if let reason = assignmentBlockedReason(selected, as: .destination) {
            lastSetupError = reason
            return false
        }
        if stagedSourcePaths.contains(where: { pathsOverlap(anchor, $0) }) {
            lastSetupError = Self.sourceDriveReason(endpointDisplayName(anchor))
            return false
        }
        if stagedRetryPlan != nil,
           relative != destinationFolderRelativePath || !destinationPaths.contains(anchor) {
            dropStagedRetry(because: "the destination folder changed")
        }
        if !volumes.contains(where: { $0.path == selected }),
           !folderEndpoints.contains(where: { $0.path == selected }) {
            folderEndpoints.append(Endpoint(path: selected, kind: .folder))
        }
        if !destinationPaths.contains(anchor) {
            // One anchor per physical tree: replacing a nested folder on an
            // already-selected drive changes the shared suffix, not the copy
            // count or safety badge.
            destinationPaths.removeAll { pathsOverlap($0, anchor) }
            destinationPaths.append(anchor)
        }
        destinationFolderRelativePath = relative
        lastSetupError = nil
        rememberCurrentIngestDestinations()
        return true
    }

    /// Also copy to another folder on a drive that is already a destination.
    /// The folder is used exactly as picked; the drive still counts as one
    /// physical copy for SAFE TO WIPE (the engine counts devices, not paths).
    func chooseExtraDestinationFolder(onDrive anchor: String) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.directoryURL = URL(fileURLWithPath: anchor)
        panel.prompt = "Also Copy Here"
        guard panel.runModal() == .OK, let picked = panel.url?.path else { return }
        _ = addExtraDestinationFolder(picked, onDrive: anchor)
    }

    @discardableResult
    func addExtraDestinationFolder(_ rawPath: String, onDrive anchor: String) -> Bool {
        let path = URL(fileURLWithPath: rawPath).standardizedFileURL.path
        guard destinationPaths.contains(anchor), !exactDestinationRoots.contains(anchor) else {
            lastSetupError = "Add the drive as a destination first."
            return false
        }
        guard path != anchor, pathIsAtOrInsideLexically(path, root: anchor) else {
            lastSetupError = "Choose a folder inside \(endpointDisplayName(anchor))."
            return false
        }
        guard DestinationPathCheck.unsafeComponent(
            from: URL(fileURLWithPath: anchor).standardizedFileURL.path, to: path) == nil else {
            lastSetupError = "That folder uses a symlink. Choose the real folder on the drive."
            return false
        }
        // "On this drive" means the same filesystem: a different volume
        // mounted inside the drive's folder tree is another drive.
        guard let anchorDevice = Self.deviceNumber(anchor),
              Self.deviceNumber(path) == anchorDevice else {
            lastSetupError = "That folder is on a different drive. Choose a folder on \(endpointDisplayName(anchor))."
            return false
        }
        if let reason = assignmentBlockedReason(path, as: .destination) {
            lastSetupError = reason
            return false
        }
        guard !destinationPaths.contains(path),
              !exactDestinationRoots.contains(where: { pathsOverlap($0, path) }) else {
            lastSetupError = "That folder is already a destination, or overlaps one."
            return false
        }
        // Checked again with the final card name when the plan is built.
        let label = self.label.isEmpty ? "CARD" : self.label
        let rendered = effectiveDestinations(destinationPaths + [path], forSource: sourcePath,
                                             extraRoots: exactDestinationRoots + [path])
        if LaunchPlanValidation.cardFoldersOverlap(
            rendered, cardLabel: label,
            caseSensitive: (destinationPaths + [path]).map(LaunchPlanValidation.isCaseSensitive)) {
            lastSetupError = "That folder would put one card folder inside another destination's. "
                + "Choose a folder outside it."
            return false
        }
        stagedRetryPlan = nil
        continuationFreeze = nil
        stagedRetryJobID = nil
        stagedRetryLabel = nil
        destinationPaths.append(path)
        exactDestinationRoots.append(path)
        lastSetupError = nil
        return true
    }

    func isExtraDestinationFolder(_ path: String) -> Bool {
        exactDestinationRoots.contains(path)
    }

    func clearMirroredDestinationFolder() {
        destinationFolderRelativePath = ""
        stagedRetryPlan = nil
        continuationFreeze = nil
        stagedRetryJobID = nil
        stagedRetryLabel = nil
        rememberCurrentIngestDestinations()
        lastSetupError = nil
    }

    /// Preset application has already passed the live endpoint and relative
    /// path validators. Keep the private setter protected for ordinary UI
    /// callers while exposing this narrow staging-only handoff to the preset
    /// extension; it never creates folders or starts a job.
    func installPresetDestinationSelection(anchors: [String],
                                           mirroredFolder: String) {
        continuationFreeze = nil
        exactDestinationRoots = []
        destinationPaths = anchors
        destinationFolderRelativePath = mirroredFolder
        rememberCurrentIngestDestinations()
    }

    /// Stage (never launch) a fresh attempt from a historical job. The saved
    /// raw roots and identity pins are checked now, and again at Start; a
    /// missing/replaced card or destination cannot be converted into a retry
    /// that looks like the original proof.
    @discardableResult
    func stageRetry(_ historical: Job) -> Bool {
        if historical.launchPlanSnapshot?.shoot?.parentRun != nil {
            retryRefusals[historical.id] = "Retry this backup in Shoot Day > Backup queue."
            return false
        }
        let staged = stageRetryChecked(historical)
        // The refusal goes on the card that was clicked. In the window
        // banner alone, Retry looked like a button that did nothing
        // (Joshua, 2026-11-19: C001 while B001's retry held the Crucial).
        // On the card only: the banner said the same line a second time.
        retryRefusals[historical.id] = staged
            ? nil : (lastSetupError ?? "This retry could not be staged.")
        if !staged { lastSetupError = nil }
        return staged
    }

    /// Why the last Retry click on a card was refused, by job.
    @Published private(set) var retryRefusals: [UUID: String] = [:]

    func dismissRetryRefusal(_ jobID: UUID) {
        retryRefusals[jobID] = nil
    }

    /// Why the last report or folder click on a card found nothing, by job.
    /// A report on an ejected drive must not look like a dead button.
    @Published private(set) var evidenceNotes: [UUID: String] = [:]

    func dismissEvidenceNote(_ jobID: UUID) {
        evidenceNotes[jobID] = nil
    }

    /// Acts on the first candidate that exists right now (checked at click
    /// time, never in a view body), or says on the card which drive to
    /// connect. Candidates come primary first, so a local report copy is
    /// used when the first destination is gone.
    @discardableResult
    func withExistingEvidence(_ jobID: UUID, _ candidates: [String], noun: String = "Report",
                              _ act: (String) -> Void) -> Bool {
        if let path = candidates.first(where: { FinderEvidenceActions.isSafeExistingPath($0) }) {
            evidenceNotes[jobID] = nil
            act(path)
            return true
        }
        var drives: [String] = []
        for path in candidates where path.hasPrefix("/Volumes/") {
            let name = endpointName(path)
            if !drives.contains(name) { drives.append(name) }
        }
        evidenceNotes[jobID] = drives.isEmpty
            ? "\(noun) not found. It may have been moved or deleted."
            : "\(noun) not found. Connect \(drives.joined(separator: ", ")) and try again."
        return false
    }

    /// A retry can write beside an archive on the same drive, but not into the
    /// folders the archive is reading or writing.
    private func archiveAllowsRetry(_ job: Job, of historical: Job, _ plan: LaunchPlan) -> Bool {
        guard plan.rawRoots.allSatisfy({ archiveAllowsDestination(job, $0) }) else { return false }
        let lanes = historical.laneRoots.isEmpty
            ? plan.dests.map { ($0 as NSString).appendingPathComponent(plan.cardLabel) } : historical.laneRoots
        let held = [job.sourcePath] + (job.laneRoots.isEmpty ? job.destinations : job.laneRoots)
        return !lanes.contains { lane in held.contains { pathsOverlap($0, lane) } }
    }

    private func stageRetryChecked(_ historical: Job) -> Bool {
        // Never leave an older retry armed when a new staging request is
        // refused; otherwise a later Start could launch the wrong card.
        clearStagedRetry()
        guard !historical.isRunning else {
            lastSetupError = "Stop the running transfer before staging a retry."
            return false
        }
        guard let saved = historical.launchPlanSnapshot else {
            lastSetupError = "This job is too old to retry automatically. Pick the card and destinations again and press Start."
            return false
        }
        let plan = launchPlan(Self.repinned(saved))
        guard LaunchPlanValidation.isStructurallySafe(saved),
              validateRetryPlan(plan) else {
            if lastSetupError == nil {
                lastSetupError = "This job's saved settings can't be reused. Pick the card and destinations again and press Start."
            }
            return false
        }
        // Staging a retry restores its original folders. Do not silently
        // retarget cards already reviewed, or run this source as a batch job.
        if startRunsBatch,
           destinationPaths != plan.rawRoots || exactDestinationRoots != plan.exactRoots
            || destinationFolderRelativePath != plan.mirroredFolder
            || batchStagingModel.candidates.contains(where: { pathsOverlap($0.path, plan.src) }) {
            lastSetupError = "Start or clear the batch before staging this retry. It uses the same source or different destination folders."
            return false
        }
        if let busy = jobs.first(where: { other in
            other.isRunning && (
                pathsOverlap(other.sourcePath, plan.src)
                || other.destinations.contains { destination in
                    pathsOverlap(destination, plan.src)
                        || (!archiveAllowsRetry(other, of: historical, plan)
                            && plan.rawRoots.contains { root in pathsOverlap(root, destination) })
                }
                    || (other.launchPlanSnapshot?.shoot?.parentRun != nil
                        && !archiveAllowsRetry(other, of: historical, plan))
            )
        }) {
            let shared = busy.destinations.first { destination in
                plan.rawRoots.contains { pathsOverlap($0, destination) }
            }
            let what = shared.map(endpointName) ?? "this card"
            lastSetupError = "\(busy.label) is still using \(what). "
                + "Try again when it finishes."
            return false
        }
        // setSource deliberately mints a new assignment and starts a fresh
        // inspect. The retry context is installed afterward so its label and
        // rendered organization folder win when that inspect returns.
        setSource(plan.src)
        exactDestinationRoots = []
        destinationPaths = plan.rawRoots
        exactDestinationRoots = plan.exactRoots
        destinationFolderRelativePath = plan.mirroredFolder
        rememberCurrentIngestDestinations()
        label = plan.cardLabel
        // The retry's frozen key is the name now, not an earlier typed one.
        labelEditedByUser = false
        stagedRetryPlan = plan
        retryUsesCurrentSettings = true
        stagedRetryJobID = historical.id
        stagedRetryLabel = plan.cardLabel
        retryClearedNote = nil
        benchCollapsed = false
        lastSetupError = nil
        objectWillChange.send()
        return true
    }

    /// A card or drive can get a new device number when it is reconnected.
    /// The same volume ID and folder still identify it, and a retry reads the
    /// card and the existing copies again. Anything else keeps its old pin.
    static func repinned(_ saved: JournalLaunchPlan, volumeUUID: @MainActor (String) -> String? = AppModel.volumeUUID,
                         fileID: @MainActor (String) -> String? = AppModel.fileID) -> JournalLaunchPlan {
        func pin(_ path: String, _ uuid: String?, _ old: String?) -> String? {
            guard let uuid, let old, volumeUUID(path) == uuid, let now = fileID(path),
                  now.split(separator: ":").last == old.split(separator: ":").last else { return old }
            return now
        }
        guard saved.rawRoots.count == saved.rootVolumeUUIDs.count,
              saved.rawRoots.count == saved.rootFileIDs.count else { return saved }
        var plan = saved
        plan.sourceFileID = pin(saved.src, saved.sourceVolumeUUID, saved.sourceFileID)
        plan.rootFileIDs = saved.rawRoots.indices.map {
            pin(saved.rawRoots[$0], saved.rootVolumeUUIDs[$0], saved.rootFileIDs[$0])
        }
        return plan
    }

    private func validateRetryPlan(_ plan: LaunchPlan) -> Bool {
        let fm = FileManager.default
        // "Try again", not a button name: the same check runs for Retry, Copy
        // Again and Recheck Earlier Copies.
        func missingLine(_ path: String) -> String {
            Self.destinationDriveIsGone(path, mountedVolumePaths: Self.mountedVolumePaths())
                ? "\(endpointName(path)) isn't connected. Connect it, then try again."
                : "The folder \(volumeRelativePath(path)) is missing. Restore it, then try again."
        }
        var sourceDirectory: ObjCBool = false
        guard fm.fileExists(atPath: plan.src, isDirectory: &sourceDirectory),
              sourceDirectory.boolValue else {
            lastSetupError = missingLine(plan.src)
            return false
        }
        guard plan.rawRoots.count == plan.rootFileIDs.count,
              plan.rawRoots.count == plan.rootVolumeUUIDs.count else {
            lastSetupError = "This job's saved destinations are incomplete. Pick the card and destinations again and press Start."
            return false
        }
        func identityHolds(_ path: String, uuid: String?, fid: String?) -> Bool {
            guard fm.fileExists(atPath: path) else { return false }
            if let uuid, Self.volumeUUID(path) != uuid { return false }
            guard let fid else { return false }
            return Self.fileID(path) == fid
        }
        // The same card or drive can come back with a new device number, so
        // only a different volume ID may be called a different one.
        func changedLine(_ path: String, uuid: String?, otherwise: String) -> String {
            if let uuid, let now = Self.volumeUUID(path), now != uuid { return otherwise }
            return "\(volumeRelativePath(path)) was reconnected or replaced since this copy started, so Dumptruck can't reuse it."
        }
        guard identityHolds(plan.src, uuid: plan.srcVolumeUUID, fid: plan.srcFileID) else {
            lastSetupError = changedLine(plan.src, uuid: plan.srcVolumeUUID,
                                         otherwise: "\(endpointName(plan.src)) isn't the card this copy started from.")
                + " Add it as a source to start a new copy."
            return false
        }
        for (index, root) in plan.rawRoots.enumerated() {
            var isDirectory: ObjCBool = false
            guard fm.fileExists(atPath: root, isDirectory: &isDirectory),
                  isDirectory.boolValue else {
                lastSetupError = missingLine(root)
                return false
            }
            guard identityHolds(root, uuid: plan.rootVolumeUUIDs[index],
                                fid: plan.rootFileIDs[index]) else {
                lastSetupError = changedLine(root, uuid: plan.rootVolumeUUIDs[index],
                                             otherwise: "\(endpointName(root)) isn't the drive this copy used.")
                    + " Add the card and its destinations again, then choose Start Offload."
                return false
            }
        }
        for (index, root) in plan.rawRoots.enumerated() {
            guard !pathsOverlap(plan.src, root) else {
                lastSetupError = "The card and destination folder overlap. Add the card and choose another destination."
                return false
            }
            let dest = plan.dests.indices.contains(index) ? plan.dests[index] : ""
            guard !dest.isEmpty else {
                lastSetupError = "This job's saved destinations are incomplete. Pick the card and destinations again and press Start."
                return false
            }
            // Every existing folder on the way, even when the last one is
            // still missing: a symlinked parent must be refused here, not
            // only at launch.
            guard DestinationPathCheck.firstUnsafeComponent(dest) == nil,
                  DestinationPathCheck.unsafeComponent(from: root, to: dest) == nil else {
                lastSetupError = "A destination folder from this copy is now a link to another place. Add the card and its destinations again."
                return false
            }
            if !fm.fileExists(atPath: dest) {
                // The rendered peer folder may legitimately be absent. Its
                // parent/root identity is what is pinned and it is created
                // only after the operator presses Start.
                let allowed = LaunchPlanValidation.projectedDestinations(
                    journalPlan(plan), root: root)
                guard allowed.contains(dest),
                      dest == root || dest.hasPrefix(root + "/") else {
                    lastSetupError = "A destination folder from this copy is outside its drive. Add the card and its destinations again."
                    return false
                }
            }
        }
        return true
    }

    private func clearStagedRetry() {
        stagedRetryPlan = nil
        continuationFreeze = nil
        stagedRetryJobID = nil
        stagedRetryLabel = nil
    }

    /// An edit that the retry's plan no longer matches: clear it where the
    /// operator can see it rather than let Start quietly run a fresh offload.
    private func dropStagedRetry(because why: String) {
        guard let label = stagedRetryLabel else { return }
        clearStagedRetry()
        retryClearedNote = "Retry of \(label) cleared: \(why). Start runs a new offload with current settings."
    }

    var retrySettingsSummary: String {
        guard let plan = stagedRetryPlan else { return "" }
        let d = UserDefaults.standard
        let fast = retryUsesCurrentSettings ? d.string(forKey: Pref.verifyMode) == "fast" : plan.args.contains("--fast")
        let reread = retryUsesCurrentSettings ? d.bool(forKey: Pref.sourceReread) : !plan.args.contains("--no-source-verify")
        // A current-settings retry always re-reads the copies already there
        // (see currentEnginePlanForRetry).
        let existing = retryUsesCurrentSettings || plan.args.contains("--reverify-existing")
        return "\(fast ? "Size check only" : "Full verification"), source reread \(reread ? "on" : "off"), existing copies \(existing ? "re-read" : "trusted")"
    }

    /// Validate the saved invocation before applying the visible settings
    /// choice. Destination identity is checked again at Start.
    func currentEnginePlanForRetry(_ frozen: LaunchPlan) -> LaunchPlan? {
        guard LaunchPlanValidation.isStructurallySafe(journalPlan(frozen)) else {
            lastSetupError = "This job's saved settings can't be reused. Pick the card and destinations again and press Start."
            return nil
        }
        let fm = FileManager.default
        var isDirectory: ObjCBool = false
        guard fm.fileExists(atPath: engineRoot, isDirectory: &isDirectory),
              isDirectory.boolValue else {
            lastSetupError = "Dumptruck's copy engine is missing. Reinstall Dumptruck, then try again."
            return nil
        }
        guard fm.fileExists(atPath: enginePython, isDirectory: &isDirectory),
              !isDirectory.boolValue,
              let attrs = try? fm.attributesOfItem(atPath: enginePython),
              let permissions = (attrs[.posixPermissions] as? NSNumber)?.intValue,
              permissions & 0o111 != 0 else {
            lastSetupError = "Dumptruck's copy engine can't run. Reinstall Dumptruck, then try again."
            return nil
        }
        var retryArguments = frozen.args
        var retryShoot = frozen.shoot
        if retryUsesCurrentSettings {
            switch buildPlan(src: frozen.src, rawRoots: frozen.rawRoots, cardLabel: frozen.cardLabel) {
            case .failure(let error): lastSetupError = error.message; return nil
            case .success(let fresh):
                guard fresh.dests == frozen.dests else {
                    lastSetupError = "The destination folders changed. Choose them again."; return nil
                }
                retryArguments = fresh.args
                retryShoot = fresh.shoot
                // A retry re-reads the copies already on the drives. Trusting
                // them finished B001's retry VERIFIED but never SAFE TO CLEAR,
                // because the copy that survived the failed run was accepted
                // on its earlier record instead of being read (Joshua,
                // 2026-11-19: "it should retry verification"). The engine
                // copies only what is missing and compares the rest against
                // this run's read of the card.
                if !retryArguments.contains("--reverify-existing") {
                    retryArguments.append("--reverify-existing")
                }
            }
        }
        if retryShoot == nil {
            // Upgrade a retry saved before per-project clearance existed.
            let shoot = shootBook.context(project: UserDefaults.standard.string(forKey: Pref.projectName) ?? "")
            let start = 7 + frozen.dests.count
            retryArguments.insert(contentsOf: shoot.arguments, at: start)
            retryShoot = shoot
        }
        return LaunchPlan(src: frozen.src, rawRoots: frozen.rawRoots,
                          dests: frozen.dests, args: retryArguments,
                          cardLabel: frozen.cardLabel,
                          mirroredFolder: frozen.mirroredFolder,
                          organizationFolder: frozen.organizationFolder,
                          exactRoots: frozen.exactRoots,
                          enginePython: enginePython, engineRoot: engineRoot,
                          srcVolumeUUID: frozen.srcVolumeUUID,
                          rootVolumeUUIDs: frozen.rootVolumeUUIDs,
                          srcFileID: frozen.srcFileID,
                          rootFileIDs: frozen.rootFileIDs, shoot: retryShoot)
    }

    /// Stop is fail-closed: a running process is allowed to drain its pipe
    /// termination path, while its journal record is already marked as an
    /// incomplete transfer. A queued stop settles immediately and the normal
    /// queue advancement can continue to the next operator-staged job.
    func stop(job: Job) {
        guard job.isRunning else { return }
        if job.phase == .queued {
            queuedParams.removeValue(forKey: job.id)
            _ = stopJobSourceMonitoring(job.id)
            // Recorded like a running Stop so the ending stays quiet (no
            // failure beeper or alert); the FAILED record is unchanged.
            job.stopRequested = true
            job.phase = .failed
            job.fullyVerified = false
            job.safeToWipe = false
            job.error("You stopped this copy before it started.")
            finalizeTerminal(job)
            return
        }
        guard !job.stopRequested else { return }
        job.stopRequested = true
        job.fullyVerified = false
        job.safeToWipe = false
        // Once the checked copy is in, Stop only skips the report; say that.
        job.error(job.sawAttestation
            ? "You stopped the report after the copy finished. Run the card again to get a verdict."
            : Job.stoppedMessage)
        // Stopping a paused transfer ends the pause: the card shows
        // "Stopping…", and terminateEngine wakes the process to hear it.
        job.markResumed()
        _ = persistJournal()
        guard let process = runningProcesses[job.id], process.isRunning else {
            job.phase = .failed
            finalizeTerminal(job)
            return
        }
        Self.terminateEngine(process)
        let pid = process.processIdentifier
        let jobID = job.id
        Task { @MainActor [weak self, weak process] in
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            guard let self, let process, process.isRunning,
                  self.runningProcesses[jobID] === process,
                  process.processIdentifier == pid else { return }
            _ = kill(pid, SIGKILL)
        }
    }

    /// A queued record may be removed before it has touched media. It is a
    /// journal edit, not a silent in-memory disappearance; active transfers
    /// are never removable by this method.
    func removeQueued(job: Job) {
        if job.phase == .queued, job.launchPlanSnapshot?.shoot?.parentRun != nil {
            stop(job: job)
            return
        }
        guard job.phase == .queued else {
            lastSetupError = "Only a queued transfer can be removed from the queue."
            return
        }
        queuedParams.removeValue(forKey: job.id)
        _ = stopJobSourceMonitoring(job.id)
        jobs.removeAll { $0.id == job.id }
        _ = persistJournal()
        updateSleepAssertion()
        updateDockTile()
        startNextQueued()
        settleAllDoneIfIdle()
    }

    // MARK: - Queue controls

    @Published var isDispatchPaused = false

    /// A newer release the operator has not hidden (UpdateCheck.swift).
    @Published var availableUpdate: AvailableUpdate?
    /// The answer to a check the operator asked for, when there is no update.
    @Published var updateNotice: String?
    @Published var updatePhase: UpdatePhase = .idle
    var updateTask: Task<Void, Never>?
    var manualUpdateCheck = false
    var stagedUpdate: StagedUpdate?
    var updateRelaunchRequested = false

    // This must also run in the quit delegate. A control-socket command
    // or an automatic eject can start while the update window is open.
    func updateBlocker(verifying: Bool) -> String? {
        // A recovered card can show FAILED while its old engine still writes.
        if let reason = orphanRecoveryBlockedReason { return reason }
        if jobs.contains(where: Self.mayStillBeWriting) || !runningProcesses.isEmpty {
            return "Finish queued and active transfers before restarting."
        }
        if verifying || !pendingDestinationNotifications.isEmpty
            || jobs.contains(where: { $0.destinationCheckPending }) {
            return "Wait for verification to finish before restarting."
        }
        if inspecting { return "Wait for the source scan to finish." }
        if !ejectingVolumePaths.isEmpty || !diskutilInFlightPaths.isEmpty {
            return "Wait for the drive to finish ejecting."
        }
        return nil
    }

    var queuedJobs: [Job] {
        jobs.filter { $0.phase == .queued }
    }

    func queuePosition(of job: Job) -> Int? {
        guard job.phase == .queued else { return nil }
        guard let idx = queuedJobs.firstIndex(where: { $0.id == job.id }) else { return nil }
        return idx + 1
    }

    func canMoveQueuedEarlier(job: Job) -> Bool {
        guard let pos = queuePosition(of: job) else { return false }
        return pos > 1
    }

    func canMoveQueuedLater(job: Job) -> Bool {
        guard let pos = queuePosition(of: job) else { return false }
        return pos < queuedJobs.count
    }

    @discardableResult
    func moveQueuedEarlier(job: Job) -> Bool {
        guard job.phase == .queued else { return false }
        let queued = jobs.enumerated().filter { $0.element.phase == .queued }
        guard let currentQueueIndex = queued.firstIndex(where: { $0.element.id == job.id }),
              currentQueueIndex > 0 else { return false }
        let currentJobsIndex = queued[currentQueueIndex].offset
        let targetJobsIndex = queued[currentQueueIndex - 1].offset
        jobs.swapAt(currentJobsIndex, targetJobsIndex)
        _ = persistJournal()
        objectWillChange.send()
        return true
    }

    @discardableResult
    func moveQueuedLater(job: Job) -> Bool {
        guard job.phase == .queued else { return false }
        let queued = jobs.enumerated().filter { $0.element.phase == .queued }
        guard let currentQueueIndex = queued.firstIndex(where: { $0.element.id == job.id }),
              currentQueueIndex < queued.count - 1 else { return false }
        let currentJobsIndex = queued[currentQueueIndex].offset
        let targetJobsIndex = queued[currentQueueIndex + 1].offset
        jobs.swapAt(currentJobsIndex, targetJobsIndex)
        _ = persistJournal()
        objectWillChange.send()
        return true
    }

    func pauseDispatch() {
        guard !isDispatchPaused else { return }
        isDispatchPaused = true
        jobEvents.sample(self)
        objectWillChange.send()
    }

    func resumeDispatch() {
        guard isDispatchPaused else { return }
        isDispatchPaused = false
        jobEvents.sample(self)
        objectWillChange.send()
        startNextQueued()
        scheduleBackupDispatch()
    }

    func toggleDispatchPause() {
        if isDispatchPaused {
            resumeDispatch()
        } else {
            pauseDispatch()
        }
    }

    /// Staged destinations on a read-only drive. A warning, not a gate: the
    /// run fails closed there, so no footage is at risk. Lexical only, since
    /// the rail reads it on every render.
    var readOnlyDestinationPaths: [String] {
        destinationPaths.filter { p in
            volumes.first { p == $0.path || p.hasPrefix($0.path + "/") }?.isReadOnly == true
        }
    }

    func containingVolume(for path: String) -> Volume? {
        volumes
            .filter { pathIsContained(path, in: $0.path) }
            .max { $0.path.count < $1.path.count }
    }

    private func pathIsContained(_ path: String, in root: String) -> Bool {
        let p = (URL(fileURLWithPath: path).standardizedFileURL.path as NSString)
            .resolvingSymlinksInPath
        let r = (URL(fileURLWithPath: root).standardizedFileURL.path as NSString)
            .resolvingSymlinksInPath
        return p == r || p.hasPrefix(r + "/")
    }

    private var inspectionToken = 0
    /// Counts changes to the staged card, and which count the card was last
    /// read at. A change re-reads the card by itself (sourceDidMutate), so
    /// once that read lands Start has current facts and does not ask the
    /// operator to press Re-read Card first (Joshua, 2026-11-09).
    private var sourceMutationSeq = 0
    private var inspectedMutationSeq = 0

    private func inspect(_ path: String) {
        inspecting = true
        inspection = nil
        // Only an earlier read's own refusal goes with it. A refusal from
        // another click stays until the operator acts: a background re-read
        // (a card change, the post-run refresh) must not wipe it.
        if let shown = lastSetupError, shown == inspectionError { lastSetupError = nil }
        inspectionError = nil
        // Never carry the PREVIOUS card's label onto a new source. A name the
        // operator typed for THIS card is theirs: setSource already reset the
        // flag for any other card, so a set flag here means the same card.
        if !labelEditedByUser { label = "" }
        inspectionToken += 1
        let token = inspectionToken
        let mutationSeq = sourceMutationSeq
        runEngine(["inspect", path] + LooseSourceStaging.engineFlags(for: path)) { [weak self] data in
            guard let self else { return }
            // A LATE result for a source the operator has moved on from must
            // never overwrite the current card's inspection or label.
            guard token == self.inspectionToken, self.sourcePath == path else { return }
            self.inspecting = false
            guard let data,
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                // A broken/absent engine must be VISIBLE, never a plausible
                // volume-name label that silently misfiles the continuation.
                if !self.labelEditedByUser { self.label = "" }
                let message = "Could not inspect this source. Check the engine folder "
                    + "(Settings > Engine), then re-select the source."
                self.inspectionError = message
                self.lastSetupError = message
                return
            }
            guard (obj["protocol"] as? Int) == EngineContract.protocolVersion else {
                // Version-skewed engines default-decay fields; suggested_label
                // is the CONTINUATION KEY, so refuse rather than guess.
                if !self.labelEditedByUser { self.label = "" }
                let message = "Engine mismatch: update the engine folder "
                    + "(Settings > Engine), then re-select the source"
                self.inspectionError = message
                self.lastSetupError = message
                return
            }
            if let engineError = obj["error"] as? String, !engineError.isEmpty {
                // The engine refused the source for a stated reason — show
                // THAT, never the generic install hint (which sent the first
                // alpha field report chasing a healthy engine).
                if !self.labelEditedByUser { self.label = "" }
                let message = Self.permissionMessage(engineError)
                    ?? "Cannot use this source: \(engineError)"
                self.inspectionError = message
                self.lastSetupError = message
                return
            }
            var ins = CardInspection()
            ins.format = obj["format"] as? String ?? ""
            ins.formatName = obj["format_name"] as? String ?? "?"
            ins.reelName = obj["reel_name"] as? String ?? ""
            ins.suggestedLabel = obj["suggested_label"] as? String ?? ""
            ins.known = obj["known"] as? Bool ?? false
            ins.datasetID = obj["dataset_id"] as? String
            ins.mounts = obj["mounts"] as? Int ?? 0
            ins.files = obj["files"] as? Int ?? 0
            ins.bytes = (obj["bytes"] as? NSNumber)?.int64Value ?? 0
            ins.previousDestinations = obj["previous_destinations"] as? [String] ?? []
            ins.ambiguous = obj["ambiguous"] as? Bool ?? false
            ins.skippedItems = (obj["warnings"] as? [String])?.count ?? 0
            ins.registryNotice = obj["registry_notice"] as? String
            if LooseSourceStaging.isStagedSet(path) {
                // The engine sees a generic folder; the operator dropped files.
                ins.format = "loose"
                ins.formatName = "Picked files"
                if let name = LooseSourceStaging.suggestedLabel(for: path) {
                    ins.suggestedLabel = name
                }
                ins.known = false
                ins.datasetID = nil
                ins.mounts = 0
                ins.previousDestinations = []
                ins.ambiguous = false
            }
            self.inspection = ins
            self.inspectedMutationSeq = mutationSeq
            self.label = Self.labelAfterInspection(
                current: self.label,
                editedByUser: self.labelEditedByUser,
                retryLabel: self.stagedRetryPlan?.src == path
                    ? self.stagedRetryPlan?.cardLabel : nil,
                suggested: ins.suggestedLabel)
            self.inspectionError = nil
            // "Reading card…" was the only thing Start could say; the read
            // is done, so that explanation is stale. Any other refusal stays.
            if let explained = self.startGateExplanation,
               self.lastSetupError == explained,
               self.startBlockedReason != explained {
                self.lastSetupError = nil
            }
        }
    }

    /// When macOS denies a drive, the engine reports a raw "Operation not
    /// permitted" with the path. Say what to switch on instead. Nil for any
    /// other error, so those keep the engine's own words. The same text serves
    /// a source and a destination, so it names the drive and does not say which.
    nonisolated static func permissionMessage(_ raw: String) -> String? {
        guard raw.contains("Operation not permitted"),
              let start = raw.range(of: "/Volumes/", options: .backwards) else { return nil }
        // Python quotes the path with ' or ", and a drive name can hold the
        // other one ("Joe's SSD"), so stop only at the quote that opened it.
        let opener = start.lowerBound > raw.startIndex ? raw[raw.index(before: start.lowerBound)] : " "
        let end: Character = opener == "'" || opener == "\"" ? opener : ":"
        let drive = raw[start.upperBound...].prefix { $0 != "/" && $0 != end }
        let which = drive.isEmpty ? "this drive" : "the drive \(drive)"
        return "macOS is blocking Dumptruck from \(which). Turn on Removable Volumes "
            + "(Network Volumes for a network share) for Dumptruck in System Settings > "
            + "Privacy & Security > Files & Folders, then try again."
    }

    /// Which name the bench shows once an inspection lands. The operator's
    /// typed name wins (Joshua, 2026-09-28: a name typed while the card was
    /// still being read was replaced when the read finished). Then a staged
    /// historical retry's frozen continuation key, which a late inspect must
    /// not replace with today's registry suggestion. Then the suggestion.
    /// An empty field is never kept: it only means "not named yet".
    nonisolated static func labelAfterInspection(current: String,
                                                 editedByUser: Bool,
                                                 retryLabel: String?,
                                                 suggested: String) -> String {
        if editedByUser, !current.isEmpty { return current }
        return retryLabel ?? suggested
    }

    nonisolated static func inspectionResponse(_ data: Data, exitStatus: Int32) -> Data? {
        if exitStatus == 0 { return data }
        // A rejected source exits nonzero but still supplies a protocol error.
        // Preserve that explanation without accepting a failed inspection.
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              (obj["protocol"] as? Int) == EngineContract.protocolVersion,
              let error = obj["error"] as? String,
              !error.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }
        return data
    }

    /// The engine's stated reason for refusing a source, or nil when it
    /// succeeded or gave no usable reason. The batch shows it on the card's
    /// row, as the bench already does.
    nonisolated static func inspectionRefusalReason(_ data: Data, exitStatus: Int32) -> String? {
        guard exitStatus != 0, let accepted = inspectionResponse(data, exitStatus: exitStatus),
              let obj = try? JSONSerialization.jsonObject(with: accepted) as? [String: Any],
              let error = obj["error"] as? String else { return nil }
        return error.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func runEngine(
        _ args: [String],
        done: @escaping @Sendable @MainActor (Data?) -> Void
    ) {
        // A superseded inspect is not useful work. Token checks prevent stale
        // UI writes, but without termination every source change could leave a
        // 30–45 second removable-volume child running in the background.
        inspectionProcess?.terminate()
        inspectionProcess = nil
        let p = Process()
        p.executableURL = URL(fileURLWithPath: enginePython)
        p.arguments = ["-m", "dumptruck.cli"] + args
        p.currentDirectoryURL = URL(fileURLWithPath: engineRoot)
        p.environment = EngineRootResolver.processEnvironment(root: engineRoot)
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice  // never let an undrained pipe block the child
        // A blocking reader on a background queue still drains WHILE the child
        // runs, but gives one owner exclusive access to the file descriptor.
        // Mixing readabilityHandler reads with a termination-time readToEnd()
        // races two consumers and can lose/truncate the final JSON object.
        do {
            try p.run()
            inspectionProcess = p
            try? pipe.fileHandleForWriting.close()
            DispatchQueue.global(qos: .utility).async { [weak self] in
                // Cap DURING accumulation (round-9 finding 10) — but keep
                // draining past the cap so the child never blocks on a full
                // pipe; a runaway warning list costs I/O, not app memory.
                var collected = Data()
                let cap = 16 * 1024 * 1024
                let fh = pipe.fileHandleForReading
                while let chunk = try? fh.read(upToCount: 64 * 1024), !chunk.isEmpty {
                    if collected.count < cap {
                        collected.append(chunk.prefix(cap - collected.count))
                    }
                }
                p.waitUntilExit()
                let capped = collected
                Task { @MainActor in
                    if self?.inspectionProcess === p { self?.inspectionProcess = nil }
                    done(Self.inspectionResponse(capped, exitStatus: p.terminationStatus))
                }
            }
        } catch {
            Task { @MainActor in done(nil) }
        }
    }

    // MARK: offload

    var canStart: Bool { startBlockedReason == nil }

    /// The UI may offer quarantine only for an invalid regular journal whose
    /// identity was pinned during load. Save failures, symlinks, and other
    /// unsafe entries remain manual-recovery cases.
    var canQuarantineJournal: Bool { journal.canQuarantineInvalidJournal }

    /// Called only from the UI's explicit confirmation action. Invalid
    /// records were never restored, and clearing the in-memory cards here
    /// makes that invariant obvious even if a future caller invokes this
    /// method after another state transition.
    func quarantineInvalidJournal() {
        guard journalError != nil, journal.canQuarantineInvalidJournal else { return }
        switch journal.quarantineInvalidJournal() {
        case .success(let quarantineURL):
            // Unreachable while monitored jobs exist today (both monitor
            // creators are gated on a healthy journal), but dropping jobs
            // must never strand their FSEvents streams if that gate moves.
            for id in jobSourceMonitors.keys { _ = stopJobSourceMonitoring(id) }
            stopAllDestinationMonitoring()
            jobs.removeAll()
            stagedRetryPlan = nil
        continuationFreeze = nil
            stagedRetryJobID = nil
            journalError = nil
            journalQuarantineNotice = "The old job history was kept at \(quarantineURL.path). "
                + "A new, empty history is ready. Old jobs can't be used to eject or clear a card."
            objectWillChange.send()
        case .failure(let error):
            // Prefer the operation's concrete failure (including the
            // retained sibling path after a rename/fsync failure) over the
            // original decode error, so the operator can recover safely.
            journalError = error.localizedDescription
            objectWillChange.send()
        }
    }

    /// Single source for this reason string: BenchCard's collapse exception
    /// compares against it by identity, so a rewording here can never silently
    /// change collapse behavior (Kimi K3 workbench audit finding 5).
    static let runningTransferReason = "This source already has a transfer running or waiting"
    var startBlockedByRunningTransferOnly: Bool {
        startBlockedReason == Self.runningTransferReason
    }

    static let pickSourceReason = "Add a source first."
    static let noDestinationReason = "Add at least one destination."
    static let readingCardReason = "Reading card…"
    static let nameCardReason = "Name the card."
    static let sourceChangedReason = "The card changed after it was read. "
        + "Re-read it before starting."

    /// Reasons that are simply the next step of ordinary setup, not a
    /// problem. The bench footer showed them in warning orange right after a
    /// card was staged, which read as an error (Joshua, 2026-09-28); they
    /// render quietly, and everything else keeps the warning color.
    static func isNextStepReason(_ reason: String) -> Bool {
        reason == pickSourceReason || reason == noDestinationReason
            || reason == readingCardReason || reason == nameCardReason
    }

    /// Names a drive diskutil is ejecting under any of these paths.
    private func ejectInFlightReason(source: String?, destinations: [String]) -> String? {
        for path in [source].compactMap({ $0 }) + destinations {
            if checkingMedia(path) { return "Shoot Day is checking this media. Wait for it to finish." }
            guard let root = diskutilInFlightPaths.first(where: {
                pathIsAtOrInsideLexically(path, root: $0) }) else { continue }
            let name = volumes.first(where: { $0.path == root })?.name ?? (root as NSString).lastPathComponent
            return "\(name) is ejecting. Start when it finishes."
        }
        return nil
    }

    /// Refusals that block every launch, single card or batch.
    var launchBlockedReason: String? {
        if journalError != nil {
            return "Job history unavailable. Fix it before starting a transfer."
        }
        if let orphanRecoveryBlockedReason {
            return orphanRecoveryBlockedReason
        }
        return engineConfigurationError
    }

    /// With cards in the batch, Start Offload starts the batch. It used to
    /// answer "Pick a source disk or folder first." over three Ready cards
    /// (Joshua, 2026-10-12), and then to copy only the first card dragged
    /// over: that card stays on the bench after it joins the batch, and
    /// the bench won over the batch (Joshua, 2026-11-10).
    var startRunsBatch: Bool {
        !batchStagingModel.candidates.isEmpty
    }

    /// A card on the bench that is not in the batch and has not run yet.
    /// Start Offload starts it along with the batch.
    var stagedCardStartsBesideBatch: Bool {
        guard startRunsBatch, let src = sourcePath else { return false }
        return !stagedSourceAlreadyRan
            && !batchStagingModel.candidates.contains { $0.path == src }
    }

    /// What the toolbar's Start Offload would refuse with right now.
    var toolbarStartBlockedReason: String? {
        guard startRunsBatch else { return startBlockedReason }
        if stagedCardStartsBesideBatch, startBlockedReason == nil { return nil }
        return batchStartBlockedReason
    }

    var batchStartBlockedReason: String? {
        if let reason = launchBlockedReason { return reason }
        if destinationPaths.isEmpty { return Self.noDestinationReason }
        if let reason = ejectInFlightReason(source: nil, destinations: destinationPaths) { return reason }
        let staging = batchStagingModel
        // One Ready card is enough: Start copies the Ready cards and leaves
        // the rest on the rail with their reasons (issue #25).
        if staging.canStartReadyCards { return nil }
        if !staging.isInspecting, staging.hasRefusedCard {
            return staging.candidates.count == 1
                ? "The card in the batch can't start. Review Batch shows why."
                : "No card in the batch can start. Review Batch shows why."
        }
        let waiting = max(staging.notReadyCount, 1)
        return Self.batchWaitingPrefix + (waiting == 1 ? "1 card in the batch…"
            : "\(waiting) cards in the batch…")
    }

    /// How a "the batch is still being read" reason begins. The batch card
    /// shows those quietly, like the other next steps.
    static let batchWaitingPrefix = "Waiting on "

    var startBlockedReason: String? {
        if let reason = launchBlockedReason { return reason }
        if sourcePath == nil { return Self.pickSourceReason }
        if let inspectionError { return inspectionError }
        // A changed card is re-read without being asked. Until that read
        // lands Start waits on it like any other card read; it only asks
        // for a manual re-read when none is on its way.
        if sourceChangedSinceVerification, inspectedMutationSeq != sourceMutationSeq {
            return inspecting || sourceMutationRefreshTask != nil
                ? Self.readingCardReason : Self.sourceChangedReason
        }
        if destinationPaths.isEmpty { return Self.noDestinationReason }
        if let reason = ejectInFlightReason(source: sourcePath, destinations: destinationPaths) { return reason }
        // Before the name check: while the card is read the field may still
        // be empty, and "Name the card." told the operator to do something
        // the read was about to do for them. It also keeps Start from
        // launching on a name typed before the card's facts are in.
        if inspecting { return Self.readingCardReason }
        if label.isEmpty { return Self.nameCardReason }
        if let reason = CardLabelRules.validate(label) { return reason }
        // OVERLAP, not equality: a staged CHILD of a running source (or the
        // parent of one) must also refuse — batch staging could otherwise
        // queue a child of the staged source and run parent and child
        // concurrently (codex v0.4.x review, F4). LEXICAL containment: this
        // property is read from view bodies, and pathIsAtOrInside resolves
        // symlinks on disk (codex verify F2 caught the first version doing
        // exactly the I/O it claimed not to).
        if let src = sourcePath, jobs.contains(where: { job in
            job.isRunning && (pathIsAtOrInsideLexically(src, root: job.sourcePath)
                              || pathIsAtOrInsideLexically(job.sourcePath, root: src))
        }) {
            return Self.runningTransferReason
        }
        let d = UserDefaults.standard
        let template = d.string(forKey: Pref.folderTemplate) ?? ""
        if !template.isEmpty, let src = sourcePath {
            if stagedRetryPlan == nil {
                let context = TemplateContext(
                    project: d.string(forKey: Pref.projectName) ?? "",
                    volumeName: LooseSourceStaging.templateVolumeName(for: src),
                    cardLabel: label,
                    date: Date(),
                    cameraFormat: (inspection?.formatName == "?" ? "" : (inspection?.formatName ?? "")).replacingOccurrences(of: "/", with: "-"),
                    reel: inspection?.reelName ?? "",
                    jobID: "VALIDATION"
                )
                if let err = TemplateRenderer.validate(template, context: context) {
                    return err
                }
            }
        }
        return nil
    }

    /// Everything a transfer needs, frozen at Start time. A job that waits in
    /// the queue must run with the card, template, project, and verification
    /// settings that were in effect when the operator pressed Start — never
    /// whatever the UI shows when its turn finally comes.
    struct LaunchPlan {
        let src: String
        let rawRoots: [String]   // as picked (existence re-checked at drain time)
        let dests: [String]      // effective: template-rendered, symlink-resolved
        let args: [String]       // the complete frozen CLI invocation
        let cardLabel: String
        let mirroredFolder: String
        let organizationFolder: String
        var exactRoots: [String] = []
        let enginePython: String // frozen: engineRoot changes must not retarget a queued job
        let engineRoot: String
        // Volume identity pins: a path string is not an identity — Card A can
        // be pulled and Card B can mount at the SAME "/Volumes/NO NAME" while
        // this plan waits in the queue. UUID when the volume has one, PLUS the
        // root directory's device:inode (always obtainable) so UUID-less
        // volumes fail CLOSED on any replacement or remount.
        let srcVolumeUUID: String?
        let rootVolumeUUIDs: [String?]
        let srcFileID: String?
        let rootFileIDs: [String?]
        var shoot: ShootContext? = nil
    }

    /// st_dev of a path: which mounted filesystem it lives on.
    static func deviceNumber(_ path: String) -> Int? {
        (try? FileManager.default.attributesOfItem(atPath: path))?[.systemNumber] as? Int
    }

    static func volumeUUID(_ path: String) -> String? {
        (try? URL(fileURLWithPath: path)
            .resourceValues(forKeys: [.volumeUUIDStringKey]))?.volumeUUIDString
    }

    /// device:inode of a path — the identity pin that works on every
    /// filesystem, UUID or not. nil only when the path is unreadable.
    static func fileID(_ path: String) -> String? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
              let dev = attrs[.systemNumber] as? NSNumber,
              let ino = attrs[.systemFileNumber] as? NSNumber else { return nil }
        return "\(dev):\(ino)"
    }

    func journalPlan(_ plan: LaunchPlan) -> JournalLaunchPlan {
        JournalLaunchPlan(src: plan.src, rawRoots: plan.rawRoots,
                          destinations: plan.dests, args: plan.args,
                          enginePython: plan.enginePython,
                          engineRoot: plan.engineRoot,
                          sourceVolumeUUID: plan.srcVolumeUUID,
                          rootVolumeUUIDs: plan.rootVolumeUUIDs,
                          sourceFileID: plan.srcFileID,
                          rootFileIDs: plan.rootFileIDs,
                          mirroredFolder: plan.mirroredFolder,
                          organizationFolder: plan.organizationFolder,
                          cardLabel: plan.cardLabel,
                          exactRoots: plan.exactRoots.isEmpty ? nil : plan.exactRoots,
                          shoot: plan.shoot)
    }

    private func launchPlan(_ plan: JournalLaunchPlan) -> LaunchPlan {
        LaunchPlan(src: plan.src, rawRoots: plan.rawRoots,
                   dests: plan.destinations, args: plan.args,
                   cardLabel: plan.cardLabel,
                   mirroredFolder: plan.mirroredFolder,
                   organizationFolder: plan.organizationFolder,
                   exactRoots: plan.exactRoots ?? [],
                   enginePython: plan.enginePython, engineRoot: plan.engineRoot,
                   srcVolumeUUID: plan.sourceVolumeUUID,
                   rootVolumeUUIDs: plan.rootVolumeUUIDs,
                   srcFileID: plan.sourceFileID,
                   rootFileIDs: plan.rootFileIDs, shoot: plan.shoot)
    }

    private var queuedParams: [UUID: LaunchPlan] = [:]

    // MARK: durable journal / crash recovery

    private func journalRecords() -> [JobJournalRecord] {
        jobs.map { job in
            JobJournalRecord(job: job, plan: job.launchPlanSnapshot)
        }
    }

    static func isFileActivityEvent(_ event: String?) -> Bool {
        ["file_started", "file_progress", "file_done", "file_skipped_duplicate",
         "file_skipped_content_match", "source_reread_progress", "verify_progress",
         "verification_failed", "source_inconsistent", "name_collision",
         "file_kept_both", "file_failed"].contains(event ?? "")
    }

    private static func journalRelevantEvent(_ event: String?) -> Bool {
        switch event {
        case "job_started", "source_warning", "identity_ambiguous",
             "refused_label_collision", "job_failed", "source_reread_started",
             "attestation", "manifests_written", "report_written", "report_failed":
            // Not "finalizing" or "offload_complete": finalizeTerminal saves
            // the settled job moments later, and each save is an fsync on
            // the main thread.
            return true
        default:
            return false
        }
    }

    /// Journal writes are intentionally synchronous on the main actor: the
    /// document is bounded and the rename/fsync boundary must precede an
    /// engine launch or a terminal safety surface. A failed write blocks the
    /// next transfer and remains visible instead of becoming a best-effort log.
    @discardableResult
    private func persistJournal() -> Bool {
        switch journal.save(records: journalRecords()) {
        case .success:
            journalError = nil
            jobEvents.sample(self)
            return true
        case .failure:
            journalError = journal.failure ?? journal.rejection ?? "Job history unavailable"
            objectWillChange.send()
            return false
        }
    }

    private func loadJournalAndRecover() {
        orphanRecoveryError = nil
        planlessRecoveryLabels = []
        guard journal.acquireInstanceLock() else {
            journalError = journal.failure ?? "Another copy of Dumptruck is using the job history"
            return
        }
        switch journal.load() {
        case .empty:
            journalError = nil
        case .invalid(let message):
            journalError = message
            return
        case .loaded(let document):
            var restored: [Job] = []
            var recoveryBlocks: [String] = []
            func recordWasLive(_ record: JobJournalRecord) -> Bool {
                JobPhase(rawValue: record.phase).map {
                    $0 == .queued || $0 == .starting || $0 == .copying
                        || $0 == .sourceVerify || $0 == .reports
                } ?? true
            }
            func launchIdentity(_ record: JobJournalRecord,
                                _ plan: JournalLaunchPlan) -> OrphanEngineLaunchIdentity {
                OrphanEngineLaunchIdentity(
                    executablePath: plan.enginePython,
                    currentDirectory: plan.engineRoot,
                    arguments: plan.args,
                    runID: record.runID)
            }
            // A record still reading "queued" never launched: launchQueued
            // commits .starting to the journal before any engine runs, so
            // there is no engine to look for.
            func neverLaunched(_ record: JobJournalRecord) -> Bool {
                record.phase == JobPhase.queued.rawValue
            }
            // Parallel jobs leave one engine each; every live record's identity
            // is passed in so one record's orphan does not block another's.
            var liveIdentities: [UUID: OrphanEngineLaunchIdentity] = [:]
            for record in document.records where recordWasLive(record) && !neverLaunched(record) {
                if let plan = record.plan { liveIdentities[record.runID] = launchIdentity(record, plan) }
            }
            for record in document.records {
                let wasLive = recordWasLive(record)
                if wasLive && !neverLaunched(record) {
                    guard let plan = record.plan else {
                        recoveryBlocks.append("job \(record.label) has no frozen launch plan")
                        planlessRecoveryLabels.append(record.label)
                        restored.append(restoreJob(record, interrupted: true))
                        continue
                    }
                    let others = liveIdentities.filter { $0.key != record.runID }.map(\.value)
                    if let reason = interruptedEngineBlock(label: record.label, plan: plan,
                                                           runID: record.runID,
                                                           otherLiveIdentities: others) {
                        recoveryBlocks.append(reason)
                        // Not ruled out: keep the record live in the journal
                        // so the next launch recovers it (round 7, R7-02).
                        let job = restoreJob(record, interrupted: true)
                        job.unresolvedRecoveryPhase = record.phase
                        restored.append(job)
                        continue
                    }
                }
                restored.append(restoreJob(record, interrupted: wasLive))
            }
            jobs = restored
            journalError = nil
            if !recoveryBlocks.isEmpty {
                orphanRecoveryError = recoveryBlocks.joined(separator: " ")
            }
            // Recovery is itself a durable state transition. If this save
            // fails, the in-memory failed cards remain visible but no new run
            // can start because journalError/orphanRecoveryError remains visible.
            if restored.contains(where: { !$0.isRunning && $0.errorCount > 0 }) {
                _ = persistJournal()
            }
        }
    }

    /// Cards whose interrupted record had no launch plan. Nothing can rule
    /// their engine out, so Check Again keeps them blocked until a relaunch.
    private var planlessRecoveryLabels: [String] = []

    private static func orphanIdentity(plan: JournalLaunchPlan, runID: UUID) -> OrphanEngineLaunchIdentity {
        OrphanEngineLaunchIdentity(
            executablePath: plan.enginePython,
            currentDirectory: plan.engineRoot,
            arguments: plan.args,
            runID: runID)
    }

    /// nil when no engine from that run can still be writing; otherwise why not.
    /// `otherLiveIdentities` are the other unresolved records' engines, so
    /// parallel orphans from one crash do not block each other.
    private func interruptedEngineBlock(label: String, plan: JournalLaunchPlan, runID: UUID,
                                        otherLiveIdentities: [OrphanEngineLaunchIdentity] = []) -> String? {
        let identity = Self.orphanIdentity(plan: plan, runID: runID)
        switch OrphanEngineRecovery().recover(identity: identity,
                                              otherLiveIdentities: otherLiveIdentities) {
        case .noMatchingProcess, .terminated:
            return nil
        case .blocked(let reason):
            return "job \(label): \(reason)"
        }
    }

    /// Check Again: the blocked recovery ran once at launch, and a copy that
    /// has since finished used to lock Start until Dumptruck was reopened.
    func retryOrphanRecovery() {
        guard orphanRecoveryError != nil else { return }
        var remaining = planlessRecoveryLabels.map { "job \($0) has no frozen launch plan" }
        var cleared = false
        let unresolved = jobs.filter { $0.unresolvedRecoveryPhase != nil }
        for job in unresolved {
            let others = unresolved.filter { $0.id != job.id }.compactMap { other in
                other.launchPlanSnapshot.map { Self.orphanIdentity(plan: $0, runID: other.runID) }
            }
            if let plan = job.launchPlanSnapshot,
               let reason = interruptedEngineBlock(label: job.label, plan: plan, runID: job.runID,
                                                   otherLiveIdentities: others) {
                remaining.append(reason)
            } else if job.launchPlanSnapshot == nil {
                remaining.append("job \(job.label) has no frozen launch plan")
            } else {
                job.unresolvedRecoveryPhase = nil
                cleared = true
            }
        }
        orphanRecoveryError = remaining.isEmpty ? nil : remaining.joined(separator: " ")
        if cleared { _ = persistJournal() }
        if orphanRecoveryError == nil { startNextQueued() }
    }

    /// What Start says while recovery is blocked, in words an operator can act on.
    /// The raw reasons stay in orphanRecoveryError.
    var orphanRecoveryBlockedReason: String? {
        guard orphanRecoveryError != nil else { return nil }
        let labels = jobs.filter { $0.unresolvedRecoveryPhase != nil }.map(\.label) + planlessRecoveryLabels
        let named = labels.isEmpty ? "" : " (\(labels.joined(separator: ", ")))"
        return "A copy from before Dumptruck closed may still be running\(named). "
            + "Wait for it to finish, then press Check Again or reopen Dumptruck."
    }

    /// `session` is set only by `resumeReview`, after the card and copies
    /// were read again. Everything else restores as history.
    private func restoreJob(_ record: JobJournalRecord, interrupted: Bool, session: UUID? = nil) -> Job {
        let phase = JobPhase(rawValue: record.phase) ?? .failed
        let job = Job(label: record.label, sourcePath: record.sourcePath,
                      destinations: record.destinations,
                      // A relaunched app has no source assignment session in
                      // common with a historical run. Nil prevents any old
                      // completion from authorizing a newly mounted card.
                      sourceAssignmentID: session, id: record.id,
                      runID: record.runID, createdDate: record.createdDate,
                      destinationWithdrawal: session == nil ? record.recordedWithdrawal : nil)
        if session == nil { job.markRestoredFromJournal() }
        // The interrupted marker must survive LATER relaunches too: once the
        // recovered record persists as terminal-failed, the next restore no
        // longer classifies it live, so the fact rides in the record itself
        // (codex verify F5).
        if interrupted || record.interrupted == true {
            job.markRestoredInterrupted()
            job.recoveredAt = record.recoveredAt ?? (interrupted ? Date() : nil)
        }
        job.launchPlanSnapshot = record.plan
        job.currentFile = record.currentFile
        job.bytesTotal = record.bytesTotal
        job.bytesFinished = record.bytesFinished
        job.currentFileDone = record.currentFileDone
        job.filesTotal = record.filesTotal
        job.filesCopied = record.filesCopied
        job.filesSkipped = record.filesSkipped
        job.filesFailed = record.filesFailed
        job.trustedPrior = record.trustedPrior
        job.fullyVerified = interrupted ? false : record.fullyVerified
        job.safeToWipe = interrupted ? false : record.safeToWipe
        job.approvals = record.approvals ?? []
        job.transferScope = record.transferScope
        job.physicalDevices = record.physicalDevices
        job.sawOffloadComplete = record.finalReport ?? false
        job.copiesOnSourceDisk = record.copiesOnSourceDisk ?? 0
        job.mediaFlushConfirmed = record.mediaFlushConfirmed
        job.sourceReadCount = record.sourceReadCount
        job.wipeBlockers = record.wipeBlockers
        job.reportPath = record.reportPath
        job.reportFailed = record.reportFailed
        job.reportPaths = record.reportPaths ?? (record.reportPath.map { [$0] } ?? [])
        job.manifestPaths = record.manifestPaths ?? []
        job.receiptPath = record.receiptPath ?? record.reportPath.map { ($0 as NSString).deletingPathExtension + ".receipt.json" }
        job.laneRoots = record.laneRoots
        job.archiveSources = record.archiveSources
        job.laterVerification = record.laterVerification
        job.custodyFailures = record.custodyFailures ?? [:]
        if let later = record.laterVerification, !later.isClean {
            job.custodyFailures[later.folder] = later
        }
        job.destProgress = record.destinationSummary.mapValues(\.progress)
        job.startedDate = record.startedDate
        job.finishedDate = record.finishedDate
        job.rereadDone = record.rereadDone
        job.rereadTotal = record.rereadTotal
        job.sourceMutatedAfterStart = record.sourceMutatedAfterStart
        job.stopRequested = record.stopRequested
        // A resumed review proved the copies again, so an old withdrawal must
        // not come back from its warning line at the next launch.
        job.replaceMessages(record.messages.filter {
            session == nil || !$0.text.hasPrefix(JobJournalRecord.withdrawalPrefix)
        }.map { message in
            JobMessage(severity: message.severity == "error" ? .error : .warning,
                       text: message.text)
        }, errorTotal: record.errorTotal, warningTotal: record.warningTotal)
        job.emptyClipCount = max(0, record.emptyClipCount ?? 0)
        if interrupted {
            let recoveryBlocker = "transfer interrupted before terminal verification"
            job.stopRequested = false
            job.pendingTerminalOk = false
            job.pendingFullyVerified = false
            job.pendingSafeToWipe = false
            job.phase = .failed
            job.fullyVerified = false
            job.safeToWipe = false
            if !job.wipeBlockers.contains(recoveryBlocker) {
                job.wipeBlockers.append(recoveryBlocker)
            }
            if phase == .queued {
                // Still "queued" in the journal means no engine ever ran for
                // it: launchQueued commits the move out of the queue before
                // launching. Saying "relaunched before this transfer settled"
                // over a card that never started read as a failed copy. The
                // verdict stays FAILED so it can never pass for a backup
                // (Joshua, 2026-09-28).
                job.error("Never started: Dumptruck quit while this card was queued. "
                          + "Nothing was copied. " + Job.Verdict.failed.displayLine)
            } else {
                job.error("Dumptruck was relaunched before this transfer finished. "
                          + Job.Verdict.failed.displayLine)
            }
            // finishedDate stays NIL: the relaunch instant is a recovery,
            // not a completion, and stamping it here made History and the
            // CSV export present a fabricated finish time (codex verify F5).
            // `recoveredAt` (set above) carries the recovery moment.
        } else {
            job.phase = phase
            if !job.safeToWipe, job.wipeBlockers.isEmpty, !job.isRunning {
                job.wipeBlockers.append("terminal verification did not authorize clearing")
            }
        }
        return job
    }

    /// History preserves the dated result. A live surface must not offer
    /// clearance until the same checks that permit eject pass.
    func liveClearanceNote(for job: Job) -> String? {
        guard job.verdict == .safeToWipe, !job.restoredFromJournal,
              job.destinationAuthorityWithdrawn == nil else { return nil }
        if job.destinationCheckPending { return VerdictBadge.checkingLine }
        if isCurrentSourceVerdict(job) { return nil }
        if sourcePath == job.sourcePath, sourceChangedSinceVerification {
            return "Card changed. Offload again to include new files."
        }
        if runsNewestFirst({ $0.sourcePath == job.sourcePath }).first?.id != job.id {
            // The newer job may be another card with the same name, so its
            // result must not be offered as this card's.
            return "A newer job ran from this card or another with the same name. "
                + "This result can't confirm the card is safe to clear. Keep the card, or use Copy Again for this job in Job History."
        }
        if journalError != nil {
            return "Dumptruck can't save job history. This result can't confirm the card is safe to clear. Keep the card."
        }
        // A change can end the watch as easily as a new card in the source rail.
        return "The card or its copies may have changed since this offload. "
            + "This result can't confirm the card is safe to clear. Keep the card, or use Copy Again for this job in Job History."
    }

    /// Whether a settled job is still authoritative for the card currently
    /// staged in the source rail. Centralized because the rail echo, the job-
    /// card eject button, and notification actions must all fail closed on a
    /// remount or a later same-source run.
    func isCurrentSourceVerdict(_ job: Job) -> Bool {
        // A current mount identity is necessary but not sufficient: the
        // terminal verdict must also have crossed the durable journal commit.
        guard journalError == nil else { return false }
        // And the copies the verdict rests on must still be where it put
        // them, unchanged since the verdict settled (round-3 R3-01: an
        // unmounted or rewritten destination left "this card can be wiped"
        // on the rail).
        guard job.destinationAuthorityWithdrawn == nil else { return false }
        if job.needsReleaseWatch, !destinationWatchersReady(for: job) { return false }
        if sourcePath == job.sourcePath {
            guard sourceMutationMonitoringActive,
                  job.verdictIsFresh(for: sourceAssignmentID) else { return false }
        } else {
            // Batch flow: the path was never staged, so authority comes from
            // the batch session registry — and only while a post-terminal
            // mutation watcher is live on that path. No watcher, no currency.
            guard let session = batchSourceSessions[job.sourcePath],
                  batchAuthorityMonitors[job.sourcePath] != nil,
                  job.verdictIsFresh(for: session) else { return false }
        }
        return runsNewestFirst({ $0.sourcePath == job.sourcePath }).first?.id == job.id
    }

    /// A mutation, unmount, or re-stage of a batch source retires its session:
    /// every surface reading `isCurrentSourceVerdict` fails closed at once.
    private func retireBatchSourceAuthority(for path: String) {
        guard batchSourceSessions[path] != nil || batchAuthorityMonitors[path] != nil
        else { return }
        batchSourceSessions[path] = UUID()
        batchAuthorityMonitors.removeValue(forKey: path)?.stop()
        stopDestinationMonitoring(forSource: path)
        retireSafeNotifications(for: path)
        objectWillChange.send()
        updateDockTile()
    }

    /// Armed before the job watcher stops so a batch card is never unwatched
    /// between the engine's exit and its post-terminal watcher (same rule as
    /// handOffStagedVerdict).
    private func prearmBatchAuthorityMonitor(for job: Job) -> SourceMutationMonitor? {
        guard sourcePath != job.sourcePath,
              batchSourceSessions[job.sourcePath] != nil,
              batchAuthorityMonitors[job.sourcePath] == nil else { return nil }
        let path = job.sourcePath
        return SourceMutationMonitor(
            path: path, filter: .sourceJunk(root: path), handler: { [weak self] in
            Task { @MainActor [weak self] in
                self?.retireBatchSourceAuthority(for: path)
            }
        })
    }

    /// Called from finalizeTerminal for batch jobs that settled SAFE while
    /// their session is still live. Failing to start the watcher fails closed:
    /// the verdict simply never becomes current.
    private func startBatchAuthorityMonitoring(for job: Job, prearmed: SourceMutationMonitor?) {
        // Verified batch cards get the same watcher, so "is this verdict
        // still about this card" has an answer for them too. It only tracks
        // freshness: every wipe surface still requires .safeToWipe itself.
        guard sourcePath != job.sourcePath,
              job.verdict == .safeToWipe || job.verdict == .verifiedKeepCard,
              let session = batchSourceSessions[job.sourcePath],
              job.verdictIsFresh(for: session),
              batchAuthorityMonitors[job.sourcePath] == nil else {
            prearmed?.stop()
            return
        }
        // Could not arm before the handoff: the verdict never becomes current.
        guard let monitor = prearmed else { return }
        // Checked here, not left to the handler: its main-actor task cannot run
        // until finalizeTerminal returns, after notify and the verdict gates.
        // The flush counts a change made during the journal save that the
        // stream had not delivered yet.
        monitor.flush()
        guard monitor.isReady else {
            monitor.stop()
            // The card changed while this result was being saved, before the
            // operator saw it. That is a change during the job: the result
            // cannot stand as verified, in the window or in the history.
            job.noteSourceMutation()
            job.enforceSourceMutationFailure()
            job.warnIfReportPredatesSourceMutation()
            if !persistJournal() {
                job.enforceJournalPersistenceFailure(journalError ?? "Job history unavailable")
            }
            retireBatchSourceAuthority(for: job.sourcePath)
            return
        }
        batchAuthorityMonitors[job.sourcePath] = monitor
    }

    /// Toolbar entry point: never a silent no-op. SwiftUI toolbar items cache
    /// their disabled state past our invalidations (smoke-test finding: a
    /// stale-disabled Start ate clicks after Settings changes and completed
    /// jobs), so the button stays clickable and EXPLAINS itself when blocked.
    /// One Start with its own verification mode, "fast" or "full", for the
    /// control socket's `start --verify`. The saved preference is left as
    /// it is; only the plans built during this press read the override.
    func startOrExplain(verifyMode: String?) {
        withVerifyOverride(verifyMode) { startOrExplain() }
    }

    /// Plans built inside `body` use `mode` ("fast", "full", or nil for the
    /// saved setting). Nothing outside `body` sees it.
    func withVerifyOverride<T>(_ mode: String?, _ body: () -> T) -> T {
        let previous = startVerifyOverride
        startVerifyOverride = mode
        defer { startVerifyOverride = previous }
        return body()
    }

    /// Set only for the length of one `startOrExplain(verifyMode:)` call.
    private(set) var startVerifyOverride: String?

    /// Whether a plan built now runs size-only: the override when a press
    /// carries one, else the saved Verification setting.
    var plansFastVerify: Bool {
        if let override = startVerifyOverride { return override == "fast" }
        return UserDefaults.standard.string(forKey: Pref.verifyMode) == "fast"
    }

    func startOrExplain() {
        if startRunsBatch {
            // Everything staged starts on one click: the card on the bench
            // when it is its own card, then the batch.
            // What kept the bench card back must outlive the batch's own
            // success, which clears the explanation.
            var benchProblem: String?
            if stagedCardStartsBesideBatch {
                if let reason = startBlockedReason {
                    benchProblem = reason
                } else {
                    start()
                    benchProblem = lastSetupError
                }
            }
            startBatchOrExplain()
            if let benchProblem, lastSetupError == nil {
                explainRefusal(benchProblem)
            }
            return
        }
        startStagedCardOrExplain()
    }

    /// A refused Start is shown in the strip and spoken too: new strip text
    /// is not read out by VoiceOver on its own.
    private func explainRefusal(_ reason: String) {
        lastSetupError = reason
        startGateExplanation = reason
        announce(reason)
    }

    /// Start for the card on the bench alone.
    func startStagedCardOrExplain() {
        if let reason = startBlockedReason {
            // A card read in progress settles by itself in seconds; pressing
            // Start a moment early must not throw away a staged retry.
            if stagedRetryPlan != nil, reason != Self.readingCardReason { clearStagedRetry() }
            explainRefusal(reason)
            return
        }
        start()
    }

    /// The batch window's Start, reached from the toolbar or ⌘R. When no
    /// card can start (every card refused, a name that changed at the queue
    /// edge) the batch window opens, where the cards are listed.
    func startBatchOrExplain() {
        if let reason = batchStartBlockedReason {
            explainRefusal(reason)
            if batchStagingModel.hasRefusedCard { openBatchWindow() }
            return
        }
        switch batchStagingModel.queueBatch(appModel: self) {
        case .success:
            // Cards that could not start stay on the rail; say which and why
            // without opening a window over the transfers that just began.
            let held = batchStagingModel.heldBackLine
            lastSetupError = held
            startGateExplanation = held
        case .failure(let error):
            let reason = batchStagingModel.generalError ?? error.description
            explainRefusal(reason)
            openBatchWindow()
        }
    }

    /// A refusal Start raised after its gate, kept with the bench it was
    /// raised for. The footer said Ready under a banner saying Start was
    /// refused; it now shows the refusal until the bench changes.
    private struct StartRefusal: Equatable {
        let reason: String
        let source: String?
        let destinations: [String]
        let folder: String
        let label: String
    }
    @Published private var startRefusal: StartRefusal?

    var postGateStartRefusal: String? {
        guard let r = startRefusal, r.source == sourcePath, r.destinations == destinationPaths,
              r.folder == destinationFolderRelativePath, r.label == label else { return nil }
        return r.reason
    }

    private func refuseStartAfterGate(_ reason: String) {
        lastSetupError = reason
        startRefusal = StartRefusal(reason: reason, source: sourcePath, destinations: destinationPaths,
                                    folder: destinationFolderRelativePath, label: label)
    }

    func start(fast: Bool = false) {
        guard canStart else {
            // A staged historical retry is one-shot safety context. Any
            // refusal before the identity check (source mutation, recovery
            // interlock, journal failure, etc.) must disarm it rather than
            // let a later Settings change accidentally launch it.
            if stagedRetryPlan != nil { clearStagedRetry() }
            return
        }
        guard let src = sourcePath else { return }
        lastSetupError = nil
        lastEjectError = nil
        startRefusal = nil
        let plan: LaunchPlan
        if let staged = stagedRetryPlan,
           staged.src == src,
           staged.rawRoots == destinationPaths,
           staged.mirroredFolder == destinationFolderRelativePath,
           staged.cardLabel == label {
            // Keep the pinned roots and rendered folder. The visible retry
            // choice decides whether current or saved settings supply flags.
            guard validateRetryPlan(staged),
                  let current = currentEnginePlanForRetry(staged) else {
                // Say why at the button and under the bench, not only in the
                // banner beside a footer that still reads Ready.
                let reason = lastSetupError ?? "The staged retry can no longer be started."
                clearStagedRetry()
                refuseStartAfterGate(reason)
                return
            }
            plan = current
        } else {
            // Capture the one-click continuation's frozen render BEFORE
            // clearStagedRetry(), which — like every staging invalidation —
            // clears it, then restore it for the build. Without this the
            // override died one line before buildPlan read it, silently
            // reverting Continue to a fresh render (codex F1's hazard,
            // re-found by inspection the same day the fix shipped: fix-wave
            // regressions are why every fix batch gets its own review).
            let frozenContinuationRender = continuationFreeze
            clearStagedRetry()
            continuationFreeze = frozenContinuationRender
            // Trimmed once here: Start's check trims, so "A001 " passed it
            // and made a second folder that looks like A001 in Finder.
            switch planUnderFreeName(src: src, rawRoots: destinationPaths,
                                     base: label.trimmingCharacters(in: .whitespacesAndNewlines),
                                     fast: fast) {
            case .failure(let e):
                refuseStartAfterGate(e.message)
                return
            case .success(let named):
                plan = named.plan
                // The job, the journal and the engine all take the name
                // from here, so the bench shows the one the card got.
                if named.label != label { label = named.label }
            }
        }
        // One-shot consumed: the plan (fresh or retry) is frozen now. The
        // bench stops offering the retry, or a second Start would run it again.
        clearStagedRetry()
        retryClearedNote = nil
        sourceChangedSinceVerification = false
        // Queue check happens BEFORE the job is inserted: the predicate must
        // never count the job being started (round-4: every first job queued
        // itself forever and nothing could ever drain the queue).
        let isRunningTransfer = jobs.contains { $0.isRunning && $0.phase != .queued }
        // A dispatch pause is global: Start may stage more work, but it must
        // not launch an engine even if the ordinary queue preference is Off.
        let mustQueue = isDispatchPaused
            || (UserDefaults.standard.string(forKey: Pref.queueMode) == "single"
                && isRunningTransfer)
        let job = Job(label: label, sourcePath: src, destinations: plan.dests,
                      sourceAssignmentID: sourceAssignmentID)
        job.launchPlanSnapshot = journalPlan(plan)
        // The journal validates every record it saves and, by design, a
        // failed save disables writes for the rest of the process. That gate
        // is for disk failures. A record the journal would refuse on shape
        // (label, paths, plan) must never be inserted in the first place:
        // it used to be, and one bad card name locked every later transfer
        // until relaunch (Codex desktop QA 2026-09-15, DT-QA-02).
        guard JobJournal.recordShapeIsValid(
            JobJournalRecord(job: job, plan: job.launchPlanSnapshot)) else {
            refuseStartAfterGate("This transfer can't be saved to history. Check the card name "
                + "and destination folders, then try again.")
            clearStagedRetry()
            return
        }
        if mustQueue {
            job.phase = .queued
            if let lastQueued = jobs.lastIndex(where: { $0.phase == .queued }) {
                jobs.insert(job, at: lastQueued + 1)
            } else {
                jobs.insert(job, at: 0)
            }
        } else {
            jobs.insert(job, at: 0)
        }
        guard startJobSourceMonitoring(job) else {
            job.phase = .failed
            job.error("Dumptruck couldn't watch the card for changes, so it didn't start this copy. Reconnect the card and start again.")
            finalizeTerminal(job)
            return
        }
        guard persistJournal() else {
            _ = stopJobSourceMonitoring(job.id)
            jobs.removeAll { $0.id == job.id }
            queuedParams.removeValue(forKey: job.id)
            let reason = journalError ?? "Job history unavailable"
            // As in queueBatch: a refused snapshot leaves the journal
            // writable, so saving the jobs without this one clears the block.
            if journal.failure == nil { _ = persistJournal() }
            refuseStartAfterGate(reason)
            updateSleepAssertion()
            updateDockTile()
            return
        }
        updateSleepAssertion()
        updateDockTile()
        // The card is copying now, so it leaves the batch: starting the
        // batch later would send it again and fail that second job.
        batchStagingModel.dropCandidatesAlreadyCopying(appModel: self)
        if mustQueue {
            queuedParams[job.id] = plan
            persistJournal()
            return
        }
        launch(job: job, plan: plan)
    }

    /// Drains the queue by the Queueing preference. "One transfer at a
    /// time" launches the first queued job, and only when nothing else is
    /// active. "Off" launches every queued job: a batch used to ignore the
    /// preference and always ran its cards one after another (Joshua,
    /// 2026-09-21).
    func startNextQueued(drives: [String: BackupDrive]? = nil) {
        guard !isDispatchPaused else { return }
        guard orphanRecoveryError == nil else { return }
        let oneAtATime = UserDefaults.standard.string(forKey: Pref.queueMode) == "single"
        // The where clause is re-evaluated per element: a launch that fails
        // its preflight re-enters here through finalizeTerminal and may have
        // already launched (or failed) the jobs after it.
        for job in jobs where job.phase == .queued {
            if oneAtATime, jobs.contains(where: { $0.isRunning && $0.phase != .queued }) { return }
            if canLaunchBesideArchive(job, drives: drives) { launchQueued(job) }
        }
    }

    private func launchQueued(_ job: Job) {
        guard let plan = queuedParams.removeValue(forKey: job.id)
                ?? (job.launchPlanSnapshot.map(launchPlan)) else { return }
        // Held, not failed, while diskutil ejects a drive it uses: the eject
        // ending drains the queue again and the checks below decide.
        if ejectInFlightReason(source: plan.src, destinations: plan.rawRoots) != nil {
            queuedParams[job.id] = plan
            return
        }
        // The world may have changed while this job waited: never launch at a
        // vanished source/destination (the engine would refuse, but refuse
        // here with a clearer message and keep the queue draining).
        let fm = FileManager.default
        func goneLine(_ path: String) -> String {
            Self.destinationDriveIsGone(path, mountedVolumePaths: Self.mountedVolumePaths())
                ? "\(endpointName(path)) was disconnected while this copy waited in the queue. Nothing was copied. Reconnect it and start again."
                : "The folder \(volumeRelativePath(path)) was removed or moved while this copy waited in the queue. Nothing was copied. Restore it and start again."
        }
        if !fm.fileExists(atPath: plan.src) {
            job.phase = .failed
            job.error(goneLine(plan.src))
            finalizeTerminal(job)
            return
        }
        if let attrs = try? fm.attributesOfItem(atPath: plan.src),
           (attrs[.type] as? FileAttributeType) == .typeSymbolicLink {
            job.phase = .failed
            job.error("\(volumeRelativePath(plan.src)) was replaced by a link while this copy waited in the queue. Nothing was copied. Add the card and start again.")
            finalizeTerminal(job)
            return
        }
        if let gone = plan.rawRoots.first(where: { !fm.fileExists(atPath: $0) }) {
            job.phase = .failed
            job.error(goneLine(gone))
            finalizeTerminal(job)
            return
        }
        // Existence is not identity: the same PATH can now be a different
        // volume (card swapped, drive replaced). Pins must match — and an
        // identity we can no longer ESTABLISH fails closed, so UUID-less
        // volumes (network/FUSE/odd removables) can't slip a swap through.
        func identityHolds(_ path: String, uuid: String?, fid: String?) -> Bool {
            if let uuid, Self.volumeUUID(path) != uuid { return false }
            guard let fid else { return false }  // never pinned = never queued-launchable
            return Self.fileID(path) == fid
        }
        if !identityHolds(plan.src, uuid: plan.srcVolumeUUID, fid: plan.srcFileID) {
            job.phase = .failed
            job.error("\(volumeRelativePath(plan.src)) was reconnected or replaced while this copy waited in the queue. "
                      + "Dumptruck can't tell if it's the same card, so nothing was copied. Add it and start again.")
            finalizeTerminal(job)
            return
        }
        for (i, root) in plan.rawRoots.enumerated() {
            if !identityHolds(root, uuid: plan.rootVolumeUUIDs[i], fid: plan.rootFileIDs[i]) {
                job.phase = .failed
                job.error("\(volumeRelativePath(root)) was reconnected or replaced while this copy waited in the queue. "
                          + "Nothing was copied. Check the destinations and start again.")
                finalizeTerminal(job)
                return
            }
        }
        // Re-contain the rendered destinations: a symlink planted at the
        // template path while the job waited must never redirect the engine.
        for (root, dest) in zip(plan.rawRoots, plan.dests)
        where DestinationPathCheck.firstUnsafeComponent(dest) != nil
            || DestinationPathCheck.unsafeComponent(from: root, to: dest) != nil {
            job.phase = .failed
            job.error("The destination folder \(volumeRelativePath(dest)) is now a link or can't be read. "
                      + "Nothing was copied. Choose another folder and start again.")
            finalizeTerminal(job)
            return
        }
        // Commit the move out of the queue before any engine can touch
        // media, as start() does for a direct launch. After a crash, a record
        // still reading "queued" is then provably one that never started,
        // which is what the relaunch message tells the operator
        // (Joshua, 2026-09-28).
        job.phase = .starting
        guard persistJournal() else {
            job.phase = .failed
            job.error("The job history couldn't record the launch, so it was not started. "
                      + Job.Verdict.failed.displayLine)
            finalizeTerminal(job)
            return
        }
        launch(job: job, plan: plan)
    }

    /// Every terminal transition funnels here: notification, sleep assertion,
    /// and queue advancement must happen on ALL endings, launch failures included.
    /// Every ending passes through here exactly once. The guard makes that a
    /// property of the code, not of the callers: a Stop click racing a clean
    /// exit reached this funnel twice (round-24 finding — duplicate sounds,
    /// notification, persist; no safety impact, contract violation only).
    private var finalizedJobIDs: Set<UUID> = []

    func commitTerminalRecord(_ job: Job) {
        // Never let a reader observe a successful terminal event from a
        // record that failed to reach the journal.
        if !persistJournal() {
            job.enforceJournalPersistenceFailure(journalError ?? "Job history unavailable")
            jobEvents.sample(self)
            retireCurrentSourceAuthority(for: job.sourcePath)
        }
    }

    private func finalizeTerminal(_ job: Job) {
        guard finalizedJobIDs.insert(job.id).inserted else { return }
        // A settled job is not paused, however its engine ended.
        job.markResumed()
        let batchHandoff = prearmBatchAuthorityMonitor(for: job)
        pauseRefusals[job.id] = nil
        let monitorSawMutation = stopJobSourceMonitoring(job.id)
        // A change the batch handoff watcher has already seen is judged here,
        // before the result is first saved, so no SAFE record is written for it.
        batchHandoff?.flush()
        let handoffSawMutation = batchHandoff.map { !$0.isReady } ?? false
        if monitorSawMutation || handoffSawMutation || job.sourceMutatedAfterStart {
            job.noteSourceMutation()
            // Pulling a card reaches the file watch as a change to its files.
            if Self.destinationDriveIsGone(job.sourcePath, mountedVolumePaths: Self.mountedVolumePaths()) {
                job.warn(Job.cardRemoved + (job.startedDate == nil ? Job.beforeStart : "during the copy."))
            }
            job.enforceSourceMutationFailure()
            job.warnIfReportPredatesSourceMutation()
            retireCurrentSourceAuthority(for: job.sourcePath)
        }
        job.finishedDate = Date()
        // Copying today's source does not prove that every entry from an old
        // damaged custody check was covered. Only a clean custody reread
        // retires that warning, including on a trusted continuation. Carry
        // earlier damage again now that the engine has created the lanes:
        // at job_started a lane may not exist yet, so a name the filesystem
        // treats as the same folder could only be matched by spelling.
        Self.carryCustodyFailures(into: job, from: jobs.filter { $0.id != job.id })
        if job.hasCustodyFailure {
            job.safeToWipe = false
            // Keep "found damage" in the wording: ejectHold matches on it.
            let reason = "a previous check found damage in a copy; run Verify Old Copies before clearing"
            if !job.wipeBlockers.contains(reason) { job.wipeBlockers.append(reason) }
        }
        // Saved in one write with this job's own result, so quitting between
        // the two can't lose it.
        recordDamagedArchiveSource(job)
        commitTerminalRecord(job)
        // A SAFE batch verdict earns currency only under a live post-terminal
        // watcher on its card; starting it here, after the durable commit and
        // the mutation checks above, keeps every surface fail-closed.
        startBatchAuthorityMonitoring(for: job, prearmed: batchHandoff)
        // Any earlier verdict for this card is superseded whatever this one
        // says; its watchers go with it.
        stopDestinationMonitoring(forSource: job.sourcePath, except: job.id)
        armDestinationAuthority(for: job)
        shootBook.record(job)
        recordBackupState(job)
        job.verifiedFileHashes.removeAll()
        job.savedAsPaths.removeAll()
        job.verifiedFileIdentities.removeAll()
        objectWillChange.send()  // re-gate the Start button + eject locks NOW
        // Even a fast check posts its completion back to the main actor.
        // Let that one path release all the success cues together.
        if job.verdict == .safeToWipe, jobDestinationMonitors[job.id] != nil {
            pendingDestinationNotifications.insert(job.id)
        } else { notify(job: job) }
        refreshNotificationStatus()
        noteFinishedForAllDone(job)
        updateSleepAssertion()
        updateDockTile()
        refreshVolumes()  // free-space gauges reflect the bytes just written
        // A mutation event during the active run already retired every safety
        // surface. Once the engine owns no file handles, refresh the staged
        // card metadata too; otherwise its file/byte count remains pre-change.
        if sourceChangedSinceVerification,
           sourcePath == job.sourcePath {
            inspect(job.sourcePath)
        }
        // A verified loose set has done its job: the originals never moved
        // and the copies are proven, so the clones go and the rail clears
        // (clearing first stops the source monitor, which would otherwise
        // report the removal as a source mutation). A failed run keeps its
        // set so a retry can re-run the same files.
        if LooseSourceStaging.isStagedSet(job.sourcePath),
           job.phase == .done, job.fullyVerified {
            if sourcePath == job.sourcePath { clearSource() }
            if LooseSourceStaging.remove(job.sourcePath) {
                folderEndpoints.removeAll { $0.path == job.sourcePath }
            }
        }
        startNextQueued()
        scheduleBackupDispatch()
    }

    // MARK: dock presence

    /// One shared settled-presence result for the Dock and menu-bar HUD.
    /// Outstanding failed/unverified work wins.  Otherwise only the newest
    /// settled SAFE verdict for the currently staged, actively monitored source
    /// may remain visible; journal-restored or unassigned history is silent.
    /// The job whose outstanding bad verdict drives the Dock "!" and the HUD
    /// warning. Journal-restored history is silent here (it already fails
    /// closed on every action surface, and a cross-session FAILED pinned as a
    /// present-tense warning forever is alert fatigue, not safety — round-24
    /// finding, both reviewers). Failures from THIS app session keep warning
    /// until the operator quits or removes the record, or until a later run
    /// of the same card settles without a bad verdict: a failure the DIT
    /// already retried successfully is history, and the "!" pinned to it
    /// all session taught people to ignore the "!" (Joshua, 2026-09-28).
    /// An unretried failure, or one whose retry also failed or is still
    /// running, keeps warning.
    var settledBadVerdictJob: Job? {
        let settled = jobs.filter { !$0.isRunning && !$0.restoredFromJournal }
        let outstanding = settled.filter { !Self.badVerdictIsSuperseded($0, in: settled) }
        return outstanding.first(where: { $0.verdict == .failed })
            ?? outstanding.first(where: { $0.verdict == .unverified })
            ?? outstanding.first(where: { $0.verifiedNeedsAttention || $0.safeWithdrawnByCopyChange })
    }

    /// Whether a later settled run of the same source path ended without a
    /// bad verdict. "Later" is creation order in this session: `jobs` is not
    /// strictly newest-first once a retry queues behind waiting cards, and
    /// a tie never supersedes.
    static func badVerdictIsSuperseded(_ bad: Job, in settled: [Job]) -> Bool {
        settled.contains { later in
            later.id != bad.id
                && later.sourcePath == bad.sourcePath
                && later.createdUptime > bad.createdUptime
                // A resumed review is an older offload, not a retry.
                && later.recheckedAt == nil
                && !later.isRunning
                && later.verdict != .failed && later.verdict != .unverified
                && !later.verifiedNeedsAttention && !later.safeWithdrawnByCopyChange
        }
    }

    var settledBadVerdict: Job.Verdict? {
        settledBadVerdictJob?.verdict
    }

    var latestCurrentSafeVerdict: Job.Verdict? { latestCurrentSafeJob?.verdict }

    /// The job behind the current SAFE verdict, so the menu bar can name it.
    var latestCurrentSafeJob: Job? {
        guard settledBadVerdict == nil else { return nil }
        // Only the staged card's history competes for the staged card's ✓ —
        // a newer SAFE on a different (batch) card must not hide it.
        let latest = jobs
            .filter { !$0.isRunning && $0.sourcePath == sourcePath }
            .max { ($0.finishedDate ?? .distantPast) < ($1.finishedDate ?? .distantPast) }
        guard let latest,
              latest.verdict == .safeToWipe,
              latest.filesFailed == 0,
              isCurrentSourceVerdict(latest) else { return nil }
        return latest
    }

    var settledPresenceVerdict: Job.Verdict? {
        settledBadVerdict ?? latestCurrentSafeVerdict
    }

    /// Badge arbitration is independent of whether the Dock is also drawing
    /// live progress.  A safety warning must survive a newer active job; only
    /// when no bad verdict is outstanding may the active-count badge win.
    func dockBadge(activeJobCount: Int) -> String? {
        if settledBadVerdict != nil { return "!" }
        if activeJobCount > 0 { return "\(activeJobCount)" }
        return latestCurrentSafeVerdict == .safeToWipe ? "✓" : nil
    }

    /// Updated by the existing one-second throughput tick. Determinate bars
    /// use only the active phase's byte counters; starting, queued, and report
    /// phases use a moving segment because the engine grants no percentage.
    private func updateDockTile() {
        guard let app = NSApp else { return }
        let tile = app.dockTile
        let running = jobs.filter { $0.isRunning }
        if !running.isEmpty {
            dockProgressView.frame = NSRect(origin: .zero, size: tile.size)
            // Paused work holds still here too.
            if running.contains(where: { !$0.isPaused }) {
                dockProgressView.advance(progress: dockProgress(for: running))
            }
            tile.contentView = dockProgressView
            // Queued jobs are not "working" — badge only active transfers
            // (Kimi F6/F7: one surface, one meaning). An older outstanding
            // failed/unverified verdict remains the higher-priority warning.
            let active = running.filter { $0.phase != .queued }.count
            tile.badgeLabel = dockBadge(activeJobCount: active)
            tile.display()
            return
        }

        // A dock checkmark is readable across a room as "safe to clear" — so
        // ONLY .safeToWipe earns it. Plain VERIFIED gets no badge: "keep the
        // card" cannot ride on a one-character glyph (agy audit, CRITICAL 2).
        let badge = dockBadge(activeJobCount: 0)
        // Idle gating: no running jobs and nothing to change — skip the
        // WindowServer round-trip entirely (1 Hz timer keeps firing).
        if tile.contentView == nil && tile.badgeLabel == badge { return }
        tile.contentView = nil
        tile.badgeLabel = badge
        tile.display()
    }

    private func dockProgress(for jobs: [Job]) -> Double? {
        let values: [Double?] = jobs.map { job in
            switch job.phase {
            case .copying:
                return job.fraction
            case .sourceVerify where job.rereadTotal > 0:
                return min(1, Double(job.rereadDone) / Double(job.rereadTotal))
            default:
                return nil
            }
        }
        guard values.allSatisfy({ $0 != nil }) else { return nil }
        return values.compactMap { $0 }.reduce(0, +) / Double(values.count)
    }

    // MARK: sound effects

    /// Bundled truck SFX (Magnific-generated, assets/sfx/): engine start on
    /// launch, gravel-dump + chime on a verified finish, backup beeper on
    /// failure. Held strongly so playback survives the call.
    private var activeSound: NSSound?

    private func playSound(named name: String) {
        guard UserDefaults.standard.bool(forKey: Pref.soundEffects),
              let url = Bundle.main.url(forResource: name, withExtension: "mp3",
                                        subdirectory: "sfx") else { return }
        let sound = NSSound(contentsOf: url, byReference: true)
        sound?.volume = 0.35
        activeSound = sound
        sound?.play()
    }

    /// Uptime of the last job launch, sounded or not.
    private var lastJobStartUptime: TimeInterval?
    /// Uptime of the last finish or failure sound, so the next card's start
    /// sound does not play over it.
    private var lastVerdictSoundUptime: TimeInterval?

    /// A batch launching eight cards at once played eight overlapping
    /// engine starts. One start sound per burst: skip it when another job
    /// started within the last second (Joshua, 2026-09-28).
    func playStartSound() {
        let now = ProcessInfo.processInfo.systemUptime
        defer { lastJobStartUptime = now }
        if let v = lastVerdictSoundUptime, now - v < 2 { return }
        if let last = lastJobStartUptime, now - last < 1 { return }
        playSound(named: "offload_start")
    }

    private func playSound(for job: Job) {
        switch job.verdict {
        case .safeToWipe, .verifiedKeepCard:
            lastVerdictSoundUptime = ProcessInfo.processInfo.systemUptime
            playSound(named: "offload_done")
        // The operator pressed Stop; the backup beeper is for failures
        // nobody asked for. The card still reads FAILED (Joshua, 2026-09-28).
        case .failed where job.stopRequested: break
        case .unverified, .failed:
            lastVerdictSoundUptime = ProcessInfo.processInfo.systemUptime
            playSound(named: "offload_failed")
        case .running: break
        }
    }

    /// Destination anchors with the shared mirrored folder and Organize
    /// template applied for display
    /// previews (the engine appends the card-name folder itself — the
    /// continuation key). {VolumeName} renders from the given source.
    /// Extra folders that take no Organize template. A staged retry of a
    /// 0.5.9 record keeps the layout it was frozen with (the template below
    /// the extra folder) so its preview and Start write where the saved
    /// plan does (Astra review of 07dc275).
    func organizationExemptRoots(_ extras: [String]) -> [String] {
        guard let staged = stagedRetryPlan else { return extras }
        return extras.filter { root in
            guard let i = staged.rawRoots.firstIndex(of: root), i < staged.dests.count else {
                return true
            }
            let saved = staged.dests[i]
            return saved == root || saved == (root as NSString).resolvingSymlinksInPath
        }
    }

    func effectiveDestinations(_ roots: [String], forSource src: String?,
                               extraRoots: [String]? = nil) -> [String] {
        let extras = extraRoots ?? exactDestinationRoots
        let d = UserDefaults.standard
        let template = d.string(forKey: Pref.folderTemplate) ?? ""
        let project = d.string(forKey: Pref.projectName) ?? ""
        let volName = src.map(LooseSourceStaging.templateVolumeName) ?? ""
        // A staged historical retry owns the rendered organization path. Do
        // not let a later Settings edit silently redirect it before Start.
        let sub: String
        if let staged = stagedRetryPlan {
            sub = staged.organizationFolder
        } else {
            let context = TemplateContext(
                project: project,
                volumeName: volName,
                cardLabel: label,
                date: Date(),
                cameraFormat: (inspection?.formatName == "?" ? "" : (inspection?.formatName ?? "")).replacingOccurrences(of: "/", with: "-"),
                reel: inspection?.reelName ?? "",
                jobID: stagedRetryJobID?.uuidString.prefix(8).uppercased() ?? "PREVIEW"
            )
            sub = TemplateRenderer.render(template, context: context)
        }
        return roots.map {
            DestinationFolderProjection.project(
                root: $0,
                mirroredFolder: DestinationFolderProjection.mirroredFolder(
                    destinationFolderRelativePath, for: $0, exactRoots: extras),
                organizationFolder: DestinationFolderProjection.organizationFolder(
                    sub, for: $0, exactRoots: organizationExemptRoots(extras)))
        }
    }

    struct PlanError: Error { let message: String }

    /// Single-card Start's plan under the first name whose card folder is
    /// free on every destination: the name asked for, then "C001_2",
    /// "C001_3"… A folder that holds another card's footage is not a reason
    /// to stop the copy; the card goes beside it under the next number, the
    /// way a batch already names its cards (Joshua, 2026-11-09). A folder a
    /// transfer in this window is already writing counts as taken too.
    func planUnderFreeName(
        src: String,
        rawRoots: [String],
        base: String,
        fast: Bool = false,
        registry: [CardFolderClaims.Record] = CardFolderClaims.loadRegistry()
    ) -> Result<(plan: LaunchPlan, label: String), PlanError> {
        let datasetID = LooseSourceStaging.isStagedSet(src) ? nil : inspection?.datasetID
        let busyJobs = jobs.filter { $0.isRunning && $0.sourcePath != src }
        let busy = Set(busyJobs.flatMap(verdictLaneRoots).map(BatchCardNaming.labelKey))
        // Busy lanes as path keys too: a card folder inside another card's
        // folder misfiles one card's footage under the other's custody.
        let resolve: (String) -> String = { ($0 as NSString).resolvingSymlinksInPath }
        let busyLanes = busyJobs.flatMap { job in
            verdictLaneRoots(job).map { (job: job, keys: BatchCardNaming.pathKeys($0, resolve: resolve)) }
        }
        // Folders this same card wrote since it was staged. The card was
        // read before its first copy put it on record, so `datasetID` is nil
        // and its own folder looked like another card's: a second Start made
        // a whole second copy in C001_2 (audit, 2026-12-28).
        let ownLanes = LooseSourceStaging.isStagedSet(src) ? [] : jobs
            // The engine records the folder just before it attests. A run
            // stopped earlier left files with no owner on record, and the
            // engine would refuse that folder.
            .filter { !$0.isRunning && $0.sawAttestation && $0.sourcePath == src
                && $0.verdictIsFresh(for: sourceAssignmentID) }
            .flatMap(verdictLaneRoots)
        for attempt in 1...BatchCardNaming.maxSuffix {
            let candidate = BatchCardNaming.numbered(base, attempt)
            switch buildPlan(src: src, rawRoots: rawRoots, cardLabel: candidate, fast: fast) {
            case .failure(let error):
                return .failure(error)
            case .success(let plan):
                // Another number cannot fix a lane under a busy card folder:
                // the parent folder stays the same.
                for dest in plan.dests {
                    let lane = (dest as NSString).appendingPathComponent(candidate)
                    let keys = BatchCardNaming.pathKeys(lane, resolve: resolve)
                    if let outer = busyLanes.first(where: { BatchCardNaming.isInside(keys, $0.keys) }) {
                        let name = outer.job.label
                        return .failure(PlanError(message: "\(lane) would sit inside \(name)'s card folder, "
                            + "which another transfer is still writing. Change the Organize template "
                            + "or destination folder, or wait for \(name) to finish."))
                    }
                }
                let taken = plan.dests.contains { dest in
                    let lane = (dest as NSString).appendingPathComponent(candidate)
                    let keys = BatchCardNaming.pathKeys(lane, resolve: resolve)
                    return busy.contains(BatchCardNaming.labelKey(lane))
                        || busyLanes.contains { BatchCardNaming.isInside($0.keys, keys) }
                        || (!(ownLanes.contains(lane) && CardFolderClaims.claims(on: lane, registry: registry) == 1)
                            && CardFolderClaims.isTaken(lane: lane, label: candidate,
                                                        datasetID: datasetID, registry: registry))
                }
                if !taken { return .success((plan, candidate)) }
            }
        }
        return .failure(PlanError(message: BatchLabelAllocator.exhaustedRefusal(label: base)))
    }

    func buildPlan(
        src: String,
        rawRoots: [String],
        cardLabel: String,
        fast: Bool = false,
        inspection: CardInspection? = nil,
        context: TemplateContext? = nil
    ) -> Result<LaunchPlan, PlanError> {
        let d = UserDefaults.standard
        let targetInspection = inspection ?? self.inspection
        // Freeze one context before rendering any destination. In particular,
        // Date/JobID must not be sampled once for the preview and again for
        // the actual argv; a queued job must have one immutable organization
        // path across UI, journal, and engine.
        let frozenContext = context ?? TemplateContext(
            project: d.string(forKey: Pref.projectName) ?? "",
            volumeName: LooseSourceStaging.templateVolumeName(for: src),
            cardLabel: cardLabel,
            date: Date(),
            cameraFormat: (targetInspection?.formatName == "?" ? "" : (targetInspection?.formatName ?? "")).replacingOccurrences(of: "/", with: "-"),
            reel: targetInspection?.reelName ?? "",
            jobID: UUID().uuidString.prefix(8).uppercased()
        )
        // Precedence: a staged retry's frozen path, then a one-click
        // continuation's MATCHED render (codex F1 — never re-render what the
        // banner already promised), then a fresh render. Batch plans pass
        // their own context and take neither. The freeze is consumed ONLY
        // when every frozen field still matches the plan being built —
        // anything drifted (codex verify F3) falls through to a fresh
        // render instead of resurrecting a stale promise.
        let freezeRender: String? = {
            guard context == nil, let f = continuationFreeze,
                  f.sourcePath == src,
                  f.label == cardLabel,
                  f.relativePath == destinationFolderRelativePath,
                  Set(f.anchors) == Set(rawRoots) else { return nil }
            return f.organizationRender
        }()
        let organizationFolder = (context == nil
                ? (stagedRetryPlan?.organizationFolder ?? freezeRender)
                : nil)
            ?? TemplateRenderer.render(
                d.string(forKey: Pref.folderTemplate) ?? "",
                context: frozenContext)
        // Render + containment-check each destination. Template text cannot
        // traverse (the renderer strips . / ..), but a rendered folder that
        // already exists as a SYMLINK can point anywhere — resolve and require
        // the real path to stay under the real root, and store the resolved
        // path so the eject interlock guards the volume actually written to.
        let planExactRoots = exactDestinationRoots.filter { rawRoots.contains($0) }
        var dests: [String] = []
        for root in rawRoots {
            let mirrored = DestinationFolderProjection.mirroredFolder(
                destinationFolderRelativePath, for: root, exactRoots: planExactRoots)
            let rendered = DestinationFolderProjection.project(
                root: root,
                mirroredFolder: mirrored,
                // Only the staged retry itself (no explicit batch context)
                // keeps a 0.5.9 layout; a batch card queued meanwhile is a
                // fresh plan (Astra review of 588d97b).
                organizationFolder: DestinationFolderProjection.organizationFolder(
                    organizationFolder, for: root,
                    exactRoots: context == nil
                        ? organizationExemptRoots(planExactRoots) : planExactRoots))
            let mirroredBase = DestinationFolderProjection.project(
                root: root,
                mirroredFolder: mirrored,
                organizationFolder: "")
            if !mirrored.isEmpty,
               DestinationPathCheck.unsafeComponent(from: root, to: mirroredBase) != nil {
                return .failure(PlanError(message:
                    "Destination folder changed to a symlink: \(mirroredBase). "
                    + "Choose the real folder again."))
            }
            // The path as rendered, not Foundation's resolved spelling: that
            // rewrote existing folders to their on-disk capitals and left a
            // symlinked parent unresolved when the last folder was new.
            let resolved = URL(fileURLWithPath: rendered).standardizedFileURL.path
            if let unsafe = DestinationPathCheck.firstUnsafeComponent(resolved)
                ?? DestinationPathCheck.unsafeComponent(from: root, to: resolved) {
                return .failure(PlanError(message:
                    "Destination folder escapes its drive through a symlink: "
                    + "\(unsafe) is a symlink or cannot be read. Refused."))
            }
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: root, isDirectory: &isDir),
                  isDir.boolValue else {
                return .failure(PlanError(message:
                    "Destination \(root) is not a folder that exists. Is the drive mounted?"))
            }
            // Planning only VALIDATES — rendered template folders are created
            // in launch(), immediately before the engine runs, so a plan that
            // fails or waits in the queue leaves no artifacts behind.
            dests.append(resolved)
        }
        if LaunchPlanValidation.cardFoldersOverlap(
            dests, cardLabel: cardLabel,
            caseSensitive: rawRoots.map(LaunchPlanValidation.isCaseSensitive)) {
            return .failure(PlanError(message:
                "Two destinations on the same drive would put one card folder inside "
                + "the other. Choose an extra folder outside the other destination."))
        }

        var args = ["-m", "dumptruck.cli", "offload", src] + dests
        args += ["--label", cardLabel, "--json"]
        let shoot = shootBook.context(project: d.string(forKey: Pref.projectName) ?? "")
        guard shoot.valid else {
            return .failure(PlanError(message: "Check the shoot day and project name."))
        }
        args += shoot.arguments
        if LooseSourceStaging.isStagedSet(src) { args.append("--loose-files") }
        args += LooseSourceStaging.engineFlags(for: src)
        if fast || plansFastVerify { args.append("--fast") }
        if !d.bool(forKey: Pref.sourceReread) {
            args.append("--no-source-verify")
        }
        if d.bool(forKey: Pref.reverifyExisting) || shootBook.settings(shoot.project).secondary != nil {
            args.append("--reverify-existing")
        }
        if let extras = d.string(forKey: Pref.extraHashes), !extras.isEmpty {
            args += ["--hash", extras]
        }
        if d.object(forKey: Pref.makeReports) != nil, !d.bool(forKey: Pref.makeReports) {
            args.append("--no-report")
        } else {
            if d.object(forKey: Pref.thumbnails) != nil, !d.bool(forKey: Pref.thumbnails) {
                args.append("--no-thumbs")
            }
            if d.bool(forKey: Pref.slateFirst) { args.append("--slate-first") }
        }
        return .success(LaunchPlan(src: src, rawRoots: rawRoots, dests: dests, args: args,
                                   cardLabel: cardLabel,
                                   mirroredFolder: destinationFolderRelativePath,
                                   organizationFolder: organizationFolder,
                                   exactRoots: planExactRoots,
                                   enginePython: enginePython, engineRoot: engineRoot,
                                   srcVolumeUUID: Self.volumeUUID(src),
                                   rootVolumeUUIDs: rawRoots.map { Self.volumeUUID($0) },
                                   srcFileID: Self.fileID(src),
                                   rootFileIDs: rawRoots.map { Self.fileID($0) }, shoot: shoot))
    }

    @discardableResult
    func queueBatch(plans: [(candidate: BatchSourceCandidate, plan: LaunchPlan)],
                    backupDrives: [String: BackupDrive]? = nil) -> Result<[Job], BatchQueueError> {
        guard !plans.isEmpty else { return .failure(.emptyBatch) }
        guard journalError == nil else {
            return .failure(.journalPersistenceFailed(journalError ?? "Job history unavailable"))
        }
        guard orphanRecoveryError == nil else {
            return .failure(.recoveryBlocked(orphanRecoveryBlockedReason ?? "Interrupted engine recovery is blocked"))
        }

        var newJobs: [Job] = []
        for item in plans {
            let job = Job(
                label: item.candidate.effectiveLabel,
                sourcePath: item.candidate.path,
                destinations: item.plan.dests,
                sourceAssignmentID: item.candidate.assignmentID
            )
            job.phase = .queued
            job.launchPlanSnapshot = journalPlan(item.plan)
            newJobs.append(job)
        }

        let priorJobs = jobs
        if let lastQueued = jobs.lastIndex(where: { $0.phase == .queued }) {
            jobs.insert(contentsOf: newJobs, at: lastQueued + 1)
        } else {
            jobs.insert(contentsOf: newJobs, at: 0)
        }

        var startedMonitorIDs: [UUID] = []
        var unwatched: String?
        for job in newJobs {
            if startJobSourceMonitoring(job) {
                startedMonitorIDs.append(job.id)
            } else {
                unwatched = job.label
                break
            }
        }

        if let unwatched {
            for id in startedMonitorIDs {
                _ = stopJobSourceMonitoring(id)
            }
            jobs = priorJobs
            let reason = "Dumptruck couldn't watch \(unwatched) for changes, so the batch didn't start. Reconnect that card and try again."
            lastSetupError = reason
            return .failure(.monitorFailed(reason))
        }

        // Register each candidate's session so its eventual verdict can prove
        // currency. Any prior authority on the same path is superseded.
        var priorSessions: [String: UUID?] = [:]
        for item in plans {
            let path = item.candidate.path
            if priorSessions[path] == nil {
                priorSessions[path] = .some(batchSourceSessions[path])
            }
            batchAuthorityMonitors.removeValue(forKey: path)?.stop()
            batchSourceSessions[path] = item.candidate.assignmentID
        }

        for (index, job) in newJobs.enumerated() {
            queuedParams[job.id] = plans[index].plan
        }

        guard persistJournal() else {
            for job in newJobs {
                _ = stopJobSourceMonitoring(job.id)
                queuedParams.removeValue(forKey: job.id)
            }
            for (path, prior) in priorSessions {
                if let prior { batchSourceSessions[path] = prior }
                else { batchSourceSessions.removeValue(forKey: path) }
            }
            jobs = priorJobs
            let reason = journalError ?? "Job history unavailable"
            // A refused snapshot leaves the journal writable: saving the
            // prior jobs again clears the block, so one bad batch card does
            // not stop every later Start. A failed write stays failed.
            if journal.failure == nil { _ = persistJournal() }
            lastSetupError = reason
            updateSleepAssertion()
            updateDockTile()
            return .failure(.journalPersistenceFailed(reason))
        }

        // A staged card that was promoted into this batch (drop onto an
        // occupied rail) now belongs to its batch job: the batch session is
        // the authority, and isCurrentSourceVerdict's single-source branch
        // would otherwise fail closed forever on the assignment mismatch.
        if let src = sourcePath, plans.contains(where: { $0.candidate.path == src }) {
            clearSource()
        }

        updateSleepAssertion()
        updateDockTile()
        objectWillChange.send()

        startNextQueued(drives: backupDrives)

        return .success(newJobs)
    }

    func chooseBatchSources() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = true
        panel.prompt = "Stage Batch Sources"
        if panel.runModal() == .OK {
            let paths = panel.urls.map(\.path)
            guard !paths.isEmpty else { return }
            stageBatchSources(paths: paths)
        }
    }

    func stageBatchSources(paths: [String], openWindow: Bool = true) {
        // Same ingress standardization as every drop entry (codex verify
        // rounds 3-4) — with order-preserving dedupe.
        let standardized = Self.standardizedDropPaths(paths)
        batchStagingModel.addCandidates(paths: standardized, appModel: self)
        if openWindow { openBatchWindow() }
    }

    /// Bring the Batch Sources window forward. Explicit actions only (the
    /// Batch Sources… picker, the rail's Review button): fronting it on every
    /// rail drop stole focus from the main window, so the next drag off the
    /// Connected shelf only re-activated that window and never started
    /// (Joshua, 2026-09-28: "doesnt let me continue dragging drives").
    func openBatchWindow() {
        batchStagingShown = true
        batchStagingOpenRequests += 1
    }

    /// Where a drop on the sources rail goes.
    enum SourceDropRoute: Equatable {
        /// One item onto an empty rail (or the staged card dropped again,
        /// which re-mints its session): the direct single-source path.
        case assign(String)
        /// Everything else: the batch sheet, staged card first so the
        /// order on screen matches the order the cards were dragged. A
        /// staged card that already ran is left out (see routeSourceDrop).
        case batch([String])
    }

    /// Pure routing for a sources-rail drop. Joshua (2026-09-14): cards get
    /// plugged in several at a time and dragged over one after another, and
    /// the second drag REPLACED the first. A drop onto an occupied rail now
    /// promotes the staged card and the new item together into the batch
    /// sheet, which keeps accepting drops, so nothing already on the rail is
    /// ever silently swapped out. Batch candidates already pending (the
    /// sheet is open) join the same list.
    ///
    /// `stagedAlreadyRan`: the staged card's current session already has a
    /// job (queued, running or settled). Pulling THAT card into the batch
    /// was wrong (Joshua, 2026-09-28): its lane folder already exists, so
    /// the batch refused it and stalled, and as a batch candidate its SAFE
    /// eject locked. It is never a batch candidate. One dropped card is
    /// simply the next card and takes the bench: a finished SAFE card keeps
    /// its verdict through handOffStagedVerdict, so nothing is lost. Several
    /// dropped cards batch without it.
    static func routeSourceDrop(_ rawPaths: [String],
                                staged: String?,
                                pendingBatch: [String],
                                stagedAlreadyRan: Bool = false,
                                retryStaged: Bool = false) -> SourceDropRoute? {
        let dropped = standardizedDropPaths(rawPaths)
        guard !dropped.isEmpty else { return nil }
        // Keep the retry on the bench. Its pinned folders and verification
        // flags have to go through currentEnginePlanForRetry, even if the
        // only other card arrived in a single click.
        if retryStaged { return .batch(standardizedDropPaths(pendingBatch + dropped)) }
        if dropped.count == 1, pendingBatch.isEmpty,
           staged == nil || staged == dropped[0] || stagedAlreadyRan {
            return .assign(dropped[0])
        }
        var ordered: [String] = []
        if let staged, !stagedAlreadyRan { ordered.append(staged) }
        ordered.append(contentsOf: pendingBatch)
        ordered.append(contentsOf: dropped)
        return .batch(standardizedDropPaths(ordered))
    }

    /// True when the staged card's CURRENT session already produced a job,
    /// queued, running or settled. The job carries the session it was
    /// started under, so a remount or a write to the card (which mint a new
    /// session) makes it a fresh card again.
    var stagedSourceAlreadyRan: Bool {
        guard let src = sourcePath, let session = sourceAssignmentID else { return false }
        return jobs.contains { $0.sourcePath == src && $0.verdictIsFresh(for: session) }
    }

    /// The staged card's name when its newest copy is verified to every
    /// destination on the bench, so Start has nothing new to copy. Start
    /// stays clickable: it re-checks the card and copies anything added.
    var stagedCardAlreadyCopied: String? {
        guard !startRunsBatch, stagedRetryPlan == nil, startBlockedReason == nil,
              let src = sourcePath, let session = sourceAssignmentID,
              let latest = runsNewestFirst({
                  $0.sourcePath == src && $0.verdictIsFresh(for: session)
              }).first,
              !latest.isRunning, latest.fullyVerified, !latest.hasCustodyFailure,
              latest.destinationAuthorityWithdrawn == nil, latest.label == label else { return nil }
        let copied = Set(latest.destinations)
        guard effectiveDestinations(destinationPaths, forSource: src).allSatisfy(copied.contains) else { return nil }
        return latest.label
    }

    /// A retry cannot double as an ordinary batch card. Check before
    /// changing roles, removing a wider selection or staging picked files.
    func retryConflict(with sources: [String]) -> String? {
        guard let plan = stagedRetryPlan else { return nil }
        if sources.contains(where: { path in
            pathsOverlap(path, plan.src) || plan.rawRoots.contains { pathsOverlap(path, $0) }
        }) {
            return "Start or remove the retry for \(plan.cardLabel) before using its source or destinations here."
        }
        return nil
    }

    /// A drop on the sources rail, any count. Returns false with
    /// lastSetupError set when an item cannot be a source at all; the card
    /// already on the rail is untouched either way and stays staged until
    /// the batch it joined is actually queued (see queueBatch), so a
    /// cancelled sheet loses nothing.
    @discardableResult
    func stageDroppedSources(_ rawPaths: [String]) -> SourceDropRoute? {
        if let reason = retryConflict(with: rawPaths) {
            lastSetupError = reason
            return nil
        }
        let split: (ordered: [String], stagedSet: String?)
        do {
            split = try Self.splitDroppedPaths(rawPaths)
        } catch {
            lastSetupError = error.localizedDescription
            return nil
        }
        let ordered = split.ordered
        let stagedSet = split.stagedSet
        guard !ordered.isEmpty else { return nil }
        func discardStagedSet() {
            if let stagedSet { LooseSourceStaging.remove(stagedSet) }
        }
        releaseStaged(ordered, except: .source)
        // Files picked from inside a staged card are a narrower choice of
        // that card, not a second card: they take its place. Batching the
        // two copied the whole card and then the picks again (beta tester,
        // 2026-11-03).
        let narrowed = stagedSet == nil ? [] : Self.sourcesNarrowed(
            byPicked: Self.droppedFiles(rawPaths),
            among: [sourcePath].compactMap { $0 } + batchStagingModel.candidates.map(\.path))
        let narrowedCandidates = batchStagingModel.candidates.filter { narrowed.contains($0.path) }
        func dropNarrowedCandidates() {
            for candidate in narrowedCandidates {
                batchStagingModel.removeCandidate(id: candidate.id, appModel: self)
                releaseLooseSourceIfUnused(candidate.path)
            }
        }
        guard let route = Self.routeSourceDrop(
            ordered,
            staged: sourcePath.flatMap { narrowed.contains($0) ? nil : $0 },
            pendingBatch: batchStagingModel.candidates.map(\.path).filter { !narrowed.contains($0) },
            stagedAlreadyRan: stagedSourceAlreadyRan, retryStaged: stagedRetryPlan != nil) else {
            discardStagedSet()
            return nil
        }
        switch route {
        case .assign(let path):
            if assign(path, as: .source) {
                dropNarrowedCandidates()
                return route
            }
            discardStagedSet()
            return nil
        case .batch(let paths):
            // Refuse the whole drop on the first item that can never be a
            // source (a running transfer's tree, a destination), same
            // all-or-nothing rule as the destinations rail.
            for path in ordered {
                if let reason = assignmentBlockedReason(path, as: .source) {
                    lastSetupError = reason
                    discardStagedSet()
                    return nil
                }
            }
            lastSetupError = nil
            dropNarrowedCandidates()
            if let src = sourcePath, narrowed.contains(src) { clearSource() }
            // The cards collect in the rail's batch list; the window stays
            // where it is so the next drag works (see openBatchWindow).
            let pending = Set(batchStagingModel.candidates.map(\.path))
            stageBatchSources(paths: paths.filter { !pending.contains($0) || ordered.contains($0) },
                              openWindow: false)
            return route
        }
    }

    /// The Batch Sources window's drop: batch candidates the dropped files
    /// sit inside leave the list, so the picks replace them there too.
    func removeCandidatesNarrowed(byDropped rawPaths: [String]) {
        let narrowed = Self.sourcesNarrowed(byPicked: Self.droppedFiles(rawPaths),
                                            among: stagedSourcePaths)
        if let src = sourcePath, narrowed.contains(src) { clearSource() }
        for candidate in batchStagingModel.candidates where narrowed.contains(candidate.path) {
            batchStagingModel.removeCandidate(id: candidate.id, appModel: self)
            releaseLooseSourceIfUnused(candidate.path)
        }
    }

    /// The regular files in a drop, standardized, in drop order.
    static func droppedFiles(_ rawPaths: [String]) -> [String] {
        standardizedDropPaths(rawPaths).filter { path in
            var st = stat()
            return lstat(path, &st) == 0 && st.st_mode & S_IFMT == S_IFREG
        }
    }

    /// Staged sources that every picked file sits inside. A staged set
    /// counts by the drive folder it reads from, so picking again from the
    /// same drive folder replaces the earlier pick too. Pure path work.
    static func sourcesNarrowed(byPicked files: [String], among sources: [String]) -> Set<String> {
        guard !files.isEmpty else { return [] }
        return Set(sources.filter { source in
            let location = LooseSourceStaging.sourceLocation(of: source)
            return files.allSatisfy { pathIsAtOrInsideLexically($0, root: location) }
        })
    }

    /// One drop, two kinds of item. Loose files (2026-09-15) become ONE
    /// staged set, a real folder of clones the engine treats as a card , 
    /// and take the first file's place in drag order. Folders pass straight
    /// through. A refused set throws and stages nothing. Shared by the rail
    /// and the batch sheet so files behave the same wherever they land
    /// (Opus review 2026-09-15, finding 3).
    static func splitDroppedPaths(_ rawPaths: [String]) throws
        -> (ordered: [String], stagedSet: String?) {
        let dropped = standardizedDropPaths(rawPaths)
        var ordered: [String] = []
        var files: [String] = []
        var fileSlot: Int?
        for path in dropped {
            var st = stat()
            if lstat(path, &st) == 0, st.st_mode & S_IFMT == S_IFREG {
                if fileSlot == nil { fileSlot = ordered.count; ordered.append("") }
                files.append(path)
            } else {
                ordered.append(path)
            }
        }
        guard !files.isEmpty, let slot = fileSlot else { return (ordered, nil) }
        let set = try LooseSourceStaging.stage(files: files)
        ordered[slot] = set
        return (ordered, set)
    }

    /// A staged loose set is scratch: once nothing refers to it (no job of
    /// any phase, not on the rail, not a batch candidate) its clones go.
    /// The originals were never touched. Removal refuses anything outside
    /// the staging root, so this can never delete real footage.
    func releaseLooseSourceIfUnused(_ path: String?) {
        guard let path, LooseSourceStaging.isStagedSet(path) else { return }
        guard sourcePath != path,
              !jobs.contains(where: { $0.sourcePath == path }),
              !batchStagingModel.candidates.contains(where: { $0.path == path }) else { return }
        if LooseSourceStaging.remove(path) {
            folderEndpoints.removeAll { $0.path == path }
        }
    }

    /// Engine children by job — the app must never lose ownership of a
    /// process it started (quit guard + protocol-mismatch termination).
    private var runningProcesses: [UUID: Process] = [:]

    func terminateAllEngines() {
        stopAllDestinationMonitoring()
        if let p = inspectionProcess, p.isRunning { p.terminate() }
        inspectionProcess = nil
        for p in runningProcesses.values where p.isRunning { Self.terminateEngine(p) }
    }

    /// SIGTERM waits at the door of a suspended process until it runs
    /// again. Every engine terminate goes through here, so a paused
    /// transfer stops, drains its pipes and reports like any other. SIGCONT
    /// to a process that is already running does nothing.
    nonisolated static func terminateEngine(_ process: Process) {
        let pid = process.processIdentifier
        // Never signal pid 0 or below: that addresses a process group.
        if process.isRunning, pid > 0 { _ = Darwin.kill(pid, SIGCONT) }
        process.terminate()
    }

    // MARK: - Pause and resume a running transfer

    /// Pause covers the phases that move bytes, from the engine's job_started
    /// on. A pause that lands in the engine's device queries is safe: diskutil
    /// and smbutil ask once more after a timeout.
    func canPause(_ job: Job) -> Bool {
        guard !job.isPaused, !job.stopRequested,
              job.phase == .copying || job.phase == .sourceVerify,
              let process = runningProcesses[job.id], process.isRunning else { return false }
        return true
    }

    /// Suspend the transfer's engine where it stands. Its open files stay
    /// open and nothing is lost; the card and drives stay locked because the
    /// job is still in flight.
    @discardableResult
    func pause(job: Job) -> Bool {
        guard canPause(job), let process = runningProcesses[job.id] else { return false }
        let pid = process.processIdentifier
        guard pid > 0, Darwin.kill(pid, SIGSTOP) == 0 else {
            lastSetupError = "Could not pause \(job.label). The transfer is still running."
            pauseRefusals[job.id] = "Could not pause: the copy did not respond. It is still running."
            return false
        }
        pauseRefusals[job.id] = nil
        job.markPaused()
        jobEvents.sample(self)
        objectWillChange.send()
        updateDockTile()
        return true
    }

    /// Why a Pause click failed, shown under that card's Pause button, not
    /// only in the window banner (no silent buttons, 2026-11-19).
    @Published private(set) var pauseRefusals: [UUID: String] = [:]

    /// Why Pause is unavailable for a running card, for the disabled
    /// button's tooltip. nil when Pause would work.
    func pauseBlockedReason(_ job: Job) -> String? {
        guard !canPause(job) else { return nil }
        if job.isPaused { return "Already paused." }
        if job.stopRequested { return "Stopping, so it can't be paused." }
        if job.phase != .copying && job.phase != .sourceVerify {
            return "Pause works only while files are copying or the card is read a second time."
        }
        return "This transfer isn't running, so it can't be paused."
    }

    func resume(job: Job) {
        pauseRefusals[job.id] = nil
        guard job.isPaused else { return }
        if let process = runningProcesses[job.id], process.isRunning {
            let pid = process.processIdentifier
            if pid > 0 { _ = Darwin.kill(pid, SIGCONT) }
        }
        job.markResumed()
        scheduleBackupDispatch()
        jobEvents.sample(self)
        objectWillChange.send()
        updateDockTile()
    }

    /// The running engine's process id. Package visibility for the check
    /// suite, which proves the signals on a real process.
    func enginePID(for job: Job) -> Int32? {
        guard let process = runningProcesses[job.id], process.isRunning else { return nil }
        return process.processIdentifier
    }

    var pausableJobs: [Job] { jobs.filter(canPause) }
    var pausedJobs: [Job] { jobs.filter(\.isPaused) }

    /// The menu's one switch: with anything paused it resumes them all,
    /// otherwise it pauses everything that can be paused.
    func toggleAllPauses() {
        let paused = pausedJobs
        if !paused.isEmpty {
            paused.forEach(resume)
        } else {
            pausableJobs.forEach { pause(job: $0) }
        }
    }

    private func launch(job: Job, plan: LaunchPlan) {
        allDoneJobIDs = []  // new work: the last summary is over
        requestNotificationPermissionIfUndetermined()
        job.phase = .starting
        shootBook.record(job)

        // Create the rendered template folders NOW — validated at plan time,
        // materialized only when a run actually begins. Failure cleans up any
        // directories this call itself created (empty ones only).
        var createdRoots: [(path: String, fileID: String)] = []
        for (i, dest) in plan.dests.enumerated() {
            // Planning checked this path; a symlink planted since then must
            // not carry the folders (and the card) onto another drive. Every
            // destination, roots and extra folders included.
            if let unsafe = DestinationPathCheck.firstUnsafeComponent(dest)
                ?? DestinationPathCheck.unsafeComponent(from: plan.rawRoots[i], to: dest) {
                for c in createdRoots { self.cleanupCreatedRoot(c, for: job.id) }
                job.phase = .failed
                job.error("The destination folder \(volumeRelativePath(unsafe)) is a link or can't be read. Nothing was copied. Choose another folder and start again.")
                finalizeTerminal(job)
                return
            }
            if dest != plan.rawRoots[i], !FileManager.default.fileExists(atPath: dest) {
                // remember the topmost missing component for cleanup
                var top = dest
                while true {
                    let parent = (top as NSString).deletingLastPathComponent
                    if parent == plan.rawRoots[i] || FileManager.default.fileExists(atPath: parent) { break }
                    top = parent
                }
                do {
                    try FileManager.default.createDirectory(
                        atPath: dest, withIntermediateDirectories: true)
                    if let fid = Self.fileID(top) {
                        createdRoots.append((top, fid))
                    }
                } catch {
                    for c in createdRoots {
                        self.cleanupCreatedRoot(c, for: job.id)
                    }
                    job.phase = .failed
                    job.error("Could not create \(dest). \(error.localizedDescription)")
                    finalizeTerminal(job)
                    return
                }
            }
        }

        // The run token is only appended at the process boundary. It is
        // persisted separately and lets a future launch find this exact
        // orphan without trusting a PID.
        let args = plan.args + ["--gui-run-id", job.runID.uuidString]
        let p = Process()
        p.executableURL = URL(fileURLWithPath: plan.enginePython)
        p.arguments = args
        p.currentDirectoryURL = URL(fileURLWithPath: plan.engineRoot)
        p.environment = EngineRootResolver.processEnvironment(root: plan.engineRoot)
        let outPipe = Pipe()
        let errPipe = Pipe()
        p.standardOutput = outPipe
        p.standardError = errPipe

        // All pipe handling funnels through one serial queue (bug-hunt finding:
        // concurrent mutation of the line buffer + events lost at termination).
        let stream = EnginePipeState(jobID: job.id)
        let jobID = job.id

        @Sendable nonisolated func processBuffer(final: Bool) {
            while let nl = stream.buffer.firstIndex(of: 0x0A) {
                let line = stream.buffer.prefix(upTo: nl)
                stream.buffer.removeSubrange(...nl)
                dispatchLine(line)
            }
            if final, !stream.buffer.isEmpty {
                dispatchLine(stream.buffer)
                stream.buffer.removeAll()
            }
            if stream.buffer.count > 16 * 1024 * 1024, !stream.streamFailed {
                stream.streamFailed = true
                stream.buffer.removeAll()
                AppModel.terminateEngine(p)
            }
        }
        @Sendable nonisolated func dispatchLine(_ line: Data) {
            guard !line.isEmpty else { return }
            let parsed = (try? JSONSerialization.jsonObject(with: line) as? [String: Any])
                .map(EnginePathSpelling.respell(event:))
            // Lines queue here and one main-actor pass applies everything
            // that has arrived. A task per line, each awaiting the last, ran
            // one event per SwiftUI layout pass once the UI fell behind: two
            // cards left a backlog the app never drained, and it sat at 100%
            // CPU showing cards that had finished (Joshua, 2026-10-12).
            stream.pendingLines.append(parsed)
            guard !stream.drainScheduled else { return }
            stream.drainScheduled = true
            let prior = stream.eventTail
            let next = Task { @MainActor [weak self] in
                if let prior { await prior.value }
                let batch: [[String: Any]?] = stream.queue.sync {
                    let lines = stream.pendingLines
                    stream.pendingLines.removeAll()
                    stream.drainScheduled = false
                    return lines
                }
                guard let self,
                      let job = self.jobs.first(where: { $0.id == jobID }) else { return }
                var modelChanged = false
                var journalDirty = false
                @MainActor func apply(_ parsed: [String: Any]?) {
                    let obj: [String: Any]
                    switch Self.applyFraming(parsed, to: job) {
                    case .stop(let terminate):
                        if terminate { AppModel.terminateEngine(p) }
                        return
                    case .proceed(let framed):
                        obj = framed
                    }
                    let event = obj["event"] as? String
                    guard Self.apply(event: obj, to: job) else {
                        // A safety-bearing event with missing/mistyped required
                        // fields is a protocol violation, not a default: a v3
                        // terminal event without its verdict Booleans used to
                        // leave earlier optimistic state standing (round-15 PR
                        // review finding 2 — fail-open on malformed terminal).
                        job.engineProtocolOK = false
                        job.error("Engine sent a malformed \(event ?? "?") event. "
                                  + "Result not trusted.")
                        AppModel.terminateEngine(p)
                        return
                    }
                    if event == "job_started" {
                        // Earlier damage follows the card folder, however its
                        // capitals were spelled: match by folder identity and
                        // re-key it under this job's own lane.
                        Self.carryCustodyFailures(into: job,
                                                  from: self.jobs.filter { $0.id != job.id })
                        self.scheduleBackupDispatch()
                    }
                    // Job is its OWN ObservableObject: views observing the MODEL
                    // (toolbar Start gate, eject locks) never see job mutations
                    // unless we forward them (smoke-test finding: Start stayed
                    // disabled forever after a job completed). Progress floods
                    // are skipped — nothing model-level depends on them.
                    let e = event
                    if !Self.isFileActivityEvent(e) { modelChanged = true }
                    if Self.journalRelevantEvent(e) { journalDirty = true }
                }
                // One journal save per drained batch: a card with hundreds
                // of source warnings used to rewrite and fsync the whole
                // journal on the main actor once per warning. Terminal
                // verdicts still save in finalizeTerminal before publishing.
                let known = job.messages.count
                for parsed in batch { apply(parsed) }
                // A failed archive is saved here before finalizeTerminal runs,
                // so damage it found in a backup has to go in the same write.
                // While the archive still runs, the first damaged clip is
                // enough: a long archive must not leave the card safe to
                // clear until it ends. finalizeTerminal records the full count.
                if job.isArchive, job.messages.count != known || journalDirty, !job.isRunning || !job.archiveDamageRecorded {
                    self.recordDamagedArchiveSource(job)
                }
                if journalDirty { _ = self.persistJournal() }
                if modelChanged { self.objectWillChange.send() }
                self.tickHUD()
            }
            stream.eventTail = next
        }

        let readers = DispatchGroup()
        readers.enter()
        readers.enter()
        DispatchQueue.global(qos: .utility).async {
            while true {
                // `read(upToCount:)` waits for the requested byte count or
                // EOF on a Pipe on macOS. Engine protocol traffic is usually
                // far smaller than 64 KiB, so that made a live copy remain at
                // "Starting" until the child exited. availableData returns as
                // soon as any bytes arrive while still using empty Data for
                // EOF, which is the streaming behavior this reader needs.
                let data = EnginePipeReader.nextChunk(from: outPipe.fileHandleForReading)
                guard !data.isEmpty else { break }
                stream.queue.async {
                    stream.buffer.append(data)
                    processBuffer(final: false)
                }
            }
            readers.leave()
        }
        DispatchQueue.global(qos: .utility).async {
            while true {
                let data = EnginePipeReader.nextChunk(from: errPipe.fileHandleForReading)
                guard !data.isEmpty else { break }
                stream.queue.async {
                    let chunk = String(decoding: data, as: UTF8.self)
                    stream.stderrText = String((stream.stderrText + chunk).suffix(1_048_576))
                }
            }
            readers.leave()
        }
        // Destination preparation is complete before the child starts; freeze
        // the cleanup list so the termination queue never captures a mutable
        // task-local variable across actor boundaries.
        let rootsCreatedForJob = createdRoots
        p.terminationHandler = { [weak self] proc in
            // Both descriptors have a single streaming owner. Finalization is
            // queued only after both reached EOF and all earlier chunks are on
            // the parser queue, so terminal events cannot be lost or reordered.
            readers.notify(queue: stream.queue) {
                processBuffer(final: true)
                let stderrSnapshot = stream.stderrText
                let tail = stream.eventTail
                Task { @MainActor in
                    if let tail { await tail.value }
                    guard let self,
                          let job = self.jobs.first(where: { $0.id == jobID }) else { return }
                    self.runningProcesses.removeValue(forKey: job.id)
                    let openReport = Self.settleTermination(
                        job, exitStatus: proc.terminationStatus,
                        uncaughtSignal: proc.terminationReason == .uncaughtSignal,
                        streamFailed: stream.streamFailed, stderr: stderrSnapshot)
                    if openReport,
                       UserDefaults.standard.bool(forKey: Pref.openReportWhenDone),
                       let r = job.reportPath {
                        // Open behind the current app: in a batch every
                        // finished card stole focus from whatever the
                        // DIT was typing (Joshua, 2026-09-28).
                        let configuration = NSWorkspace.OpenConfiguration()
                        configuration.activates = false
                        NSWorkspace.shared.open(URL(fileURLWithPath: r),
                                                configuration: configuration,
                                                completionHandler: nil)
                    }
                    if job.phase == .failed || job.phase == .refused {
                        for c in rootsCreatedForJob {
                            self.cleanupCreatedRoot(c, for: job.id)
                        }
                    }
                    self.finalizeTerminal(job)
                }
            }
        }
        do {
            try p.run()
            try? outPipe.fileHandleForWriting.close()
            try? errPipe.fileHandleForWriting.close()
            runningProcesses[job.id] = p
            // Only the bench's own card folds the bench away. A queued or
            // batch job launching must not hide a different card the
            // operator is setting up (Joshua, 2026-09-28).
            if job.sourcePath == sourcePath, job.verdictIsFresh(for: sourceAssignmentID) {
                benchCollapsed = true
            }
            playStartSound()
            if job.stopRequested {
                Self.terminateEngine(p)
            }
        } catch {
            try? outPipe.fileHandleForWriting.close()
            try? errPipe.fileHandleForWriting.close()
            for c in createdRoots {
                cleanupCreatedRoot(c, for: job.id)
            }
            job.phase = .failed
            job.error("Could not launch the engine. \(error.localizedDescription)")
            // A launch failure is a terminal transition like any other: it
            // must advance the queue, not strand every job behind it.
            finalizeTerminal(job)
        }
    }

    /// Remove a directory only when its whole subtree contains no files AT
    /// ALL — including .dumptruck-job.lock: a locked directory belongs to an
    /// engine (possibly another job's, in its pre-copy window) and is NEVER
    /// garbage (round-9 finding 1: the lock exemption let one job's cleanup
    /// delete a running peer's live card folder). The cost is a leftover
    /// empty template tree after some failures — cosmetic, and conservative.
    private static func removeIfEmptyTree(_ path: String, expectedFileID: String) {
        // Bottom-up ATOMIC rmdir only — never a recursive removeItem after an
        // emptiness check (check-then-delete race: a file created by anyone
        // between the scan and the delete would be destroyed; round-10
        // finding 4). rmdir(2) fails ENOTEMPTY the instant anything exists,
        // so a concurrent creation preserves the tree by construction.
        let fm = FileManager.default
        guard fileID(path) == expectedFileID else { return }
        var dirs: [String] = []
        if let e = fm.enumerator(atPath: path) {
            for case let sub as String in e {
                var isDir: ObjCBool = false
                let full = (path as NSString).appendingPathComponent(sub)
                if fm.fileExists(atPath: full, isDirectory: &isDir) {
                    if isDir.boolValue {
                        dirs.append(full)
                    } else {
                        return  // ANY file lives here — never delete
                    }
                }
            }
        }
        for d in dirs.sorted(by: { $0.count > $1.count }) {
            Darwin.rmdir(d)  // ENOTEMPTY = something appeared: leave it
        }
        if fileID(path) == expectedFileID { Darwin.rmdir(path) }
    }

    /// Cleanup gate: never touch a created root that any OTHER job — running
    /// or finished — uses as a source or destination.
    private func cleanupCreatedRoot(_ c: (path: String, fileID: String), for jobID: UUID) {
        let inUse = jobs.contains { other in
            other.id != jobID && ([other.sourcePath] + other.destinations).contains {
                pathsOverlap($0, c.path)
            }
        }
        guard !inUse else { return }
        Self.removeIfEmptyTree(c.path, expectedFileID: c.fileID)
    }

    /// The Mac must never sleep mid-transfer (a suspended copy is an ambiguous copy).
    private func updateSleepAssertion() {
        let anyRunning = jobs.contains { $0.isRunning }
        if anyRunning, sleepAssertion == nil {
            sleepAssertion = ProcessInfo.processInfo.beginActivity(
                options: [.userInitiated, .suddenTerminationDisabled, .automaticTerminationDisabled],
                reason: "Dumptruck transfer in progress")
        } else if !anyRunning, let token = sleepAssertion {
            ProcessInfo.processInfo.endActivity(token)
            sleepAssertion = nil
        }
    }

    func noteSystemWillSleep() {
        sleptAt = Date()
        jobsRunningAtSleep = jobs.filter { $0.isRunning && $0.phase != .queued }.map(\.id)
    }

    /// A warning only: the engine's own checks decide whether a copy that
    /// paused for sleep still verified, so the verdict is left alone.
    func noteSystemDidWake() {
        defer { sleptAt = nil; jobsRunningAtSleep = [] }
        guard let from = sleptAt, !jobsRunningAtSleep.isEmpty else { return }
        let fromText = from.formatted(date: .omitted, time: .shortened)
        let toText = Date().formatted(date: .omitted, time: .shortened)
        for job in jobs where jobsRunningAtSleep.contains(job.id) {
            job.warn("The Mac slept from \(fromText) to \(toText) during this copy. The copy paused while it slept.")
        }
        _ = persistJournal()
    }

    /// Warning text for a report the engine could not write, without its
    /// Python wording. The receipts are the evidence pointer, so say so when
    /// the engine names them.
    static func reportFailureLine(_ raw: String?) -> String {
        let text = (raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let subject = text.lowercased().contains("receipt")
            ? "The report and receipts couldn't be saved" : "The report couldn't be saved"
        var reason = "no reason was given"
        if text.contains("no report target was writable") || text.contains("no receipt target was writable") {
            reason = "no destination had room or permission for it"
        } else if !text.isEmpty {
            reason = String(text
                .replacingOccurrences(of: #"^\[Errno \d+\] "#, with: "", options: .regularExpression)
                .suffix(200))
        }
        return "\(subject) (\(reason)). The copies and their checksums are not affected."
    }

    /// One sentence for a file the engine could not copy or verify, in the
    /// operator's words. The engine's event names ("name_collision: …") used
    /// to be shown as they came (Joshua, 2026-11-09).
    static func fileProblemLine(event: String, path: String,
                                destination: String?, detail: String?,
                                reason: String? = nil) -> String {
        let place = destination.map { " on \($0)" } ?? ""
        // Drop the system's "[Errno 13] " lead and trailing quoted file name.
        let plain = detail?
            .replacingOccurrences(of: #"^\[Errno \d+\] "#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #": '[^']*'$"#, with: "", options: .regularExpression)
        let why = plain.map { " (\($0))" } ?? ""
        switch event {
        case "verification_failed":
            // The engine sets an error only when the copy could not be read
            // back; a drive fault must not read as a checksum mismatch.
            if detail != nil {
                return "Dumptruck couldn't read back the copy of \(path)\(place)\(why). "
                    + "That copy was discarded; the card still has the file. Check that drive."
            }
            return "The copy of \(path)\(place) did not match the card. "
                + "That copy was discarded; the card still has the file."
        case "source_inconsistent":
            return "\(path) read differently twice from the card. The card or reader may be failing."
        case "trusted_divergence":
            return "\(path)\(place) no longer matches the copy recorded earlier. "
                + "It was not skipped; compare the two before clearing the card."
        case "name_collision":
            switch reason {
            case "race":
                return "\(path) was not copied\(place): a file with that name appeared there "
                    + "while it was being saved. The file there was left as it is."
            case "unreadable":
                return "\(path) was not copied\(place): a file with that name is already there "
                    + "and could not be read to compare. The file there was left as it is."
            default:
                return "\(path) was not copied\(place): a file with that name is already there "
                    + "and a second copy could not be saved beside it. The file there was left as it is."
            }
        default:
            if let destination, path == "(manifest)" {
                return Job.checksumListFailed + "\(destination)\(why)."
            }
            if let destination, path == "(backup)", let detail { return "\(destination): \(detail)" }
            // A file still changing on the card is explained in full by the
            // engine, file name and next step included.
            if event == "file_failed", let detail, detail.contains("changed on the card") {
                return detail
            }
            return "\(path) could not be copied\(place)\(why)."
        }
    }

    /// What the stream reader does with one parsed line after the framing
    /// rules ran: apply the event, or stop and maybe end the engine.
    enum FramingOutcome {
        case proceed([String: Any])
        case stop(terminate: Bool)
    }

    /// Stream framing rules, kept out of the reader closure so a check can
    /// drive them. Records any error on the job itself.
    static func applyFraming(_ parsed: [String: Any]?, to job: Job) -> FramingOutcome {
        // Strict stream framing (round-11 finding 5): a malformed
        // nonempty line, a second hello, or ANY event after the
        // terminal one is a protocol violation. Fail closed, never
        // silently skip or re-apply.
        guard let obj = parsed else {
            job.engineProtocolOK = false
            if job.errorCount == 0 {
                job.error("Copy engine sent unreadable output. Result not trusted.")
            }
            return .stop(terminate: true)
        }
        let event = obj["event"] as? String
        if job.sawOffloadComplete {
            job.engineProtocolOK = false
            job.error("Copy engine kept sending updates after finishing. Result not trusted.")
            return .stop(terminate: true)
        }
        if event == "engine_hello" {
            if job.sawEngineHello {
                job.engineProtocolOK = false
                job.error("Copy engine repeated its startup message. Result not trusted.")
                return .stop(terminate: true)
            }
            job.sawEngineHello = true
            job.engineProtocolOK = (obj["protocol"] as? Int)
                == EngineContract.protocolVersion
            if !job.engineProtocolOK {
                job.error("Engine protocol mismatch. This app needs protocol "
                          + "\(EngineContract.protocolVersion). "
                          + "Update the engine folder (Settings > Engine).")
                return .stop(terminate: true)
            }
            return .stop(terminate: false)
        }
        // The hello is a handshake, not decoration: no engine event is
        // meaningful until the required protocol was established, and the hello
        // must be the first event in the stream.
        guard job.sawEngineHello, job.engineProtocolOK else {
            if job.errorCount == 0 {
                job.error("Copy engine sent data before connecting properly. "
                          + "Result not trusted.")
            }
            return .stop(terminate: true)
        }
        if event == "offload_complete",
           (obj["protocol"] as? Int) != EngineContract.protocolVersion {
            job.engineProtocolOK = false
            job.error("Copy engine finished with a version mismatch. Result not trusted.")
            return .stop(terminate: true)
        }
        return .proceed(obj)
    }

    /// Settles a job once its engine exited, kept out of the termination
    /// handler so a check can drive it. Returns true only when a clean,
    /// complete run published its pending result and the report may open.
    @discardableResult
    static func settleTermination(_ job: Job, exitStatus: Int32, uncaughtSignal: Bool,
                                  streamFailed: Bool, stderr stderrSnapshot: String) -> Bool {
        if job.stopRequested {
            // An operator Stop is authoritative even if the child
            // happened to finish cleanly before SIGTERM landed.
            // A racing terminal frame must never upgrade an
            // explicitly abandoned attempt back to DONE/SAFE.
            job.phase = .failed
            job.fullyVerified = false
            job.safeToWipe = false
            if job.errorCount == 0 {
                job.error(Job.stoppedMessage)
            }
        } else if exitStatus != 0 || streamFailed {
            // Exit code is authority: a nonzero exit can never
            // leave a verified/ejectable state behind.
            if job.phase != .refused { job.phase = .failed }
            job.fullyVerified = false
            job.safeToWipe = false
            if job.errorCount == 0 {
                if streamFailed {
                    job.error("Copy engine sent an unreadable message. "
                              + "Result not trusted.")
                } else if !job.sawEngineHello && !uncaughtSignal {
                    // No hello means the engine never started its
                    // protocol, usually a different version. The
                    // raw tail (argparse usage, a traceback) goes
                    // in as a quieter detail line.
                    job.error("The engine did not start. It may be a different version "
                              + "from this app: check Settings > Engine.")
                    if !stderrSnapshot.isEmpty {
                        job.warn(String(stderrSnapshot.suffix(600)))
                    }
                } else if uncaughtSignal {
                    job.error("Copy engine stopped unexpectedly (signal \(exitStatus)) "
                              + "before reporting a final result. Copy is incomplete.")
                } else if !stderrSnapshot.isEmpty {
                    job.error(String(stderrSnapshot.suffix(600)))
                } else {
                    job.error("Copy engine exited with error \(exitStatus) "
                              + "before reporting a final result. Copy is incomplete.")
                }
            } else if job.sawAttestation && !job.sawOffloadComplete {
                // Says why a drive with every file verified is still red.
                job.error("This copy ended before Dumptruck's final check. Keep the card.")
            }
        } else if !job.sawEngineHello || !job.sawOffloadComplete
                    || !job.engineProtocolOK {
            // Exit 0 WITHOUT the terminal event is an engine that
            // never finished its protocol (version skew, wedged
            // run): whatever flags arrived, nothing is proven.
            job.phase = .failed
            job.fullyVerified = false
            job.safeToWipe = false
            if job.engineProtocolOK {
                job.error("Copy engine exited before finishing. "
                          + "Result not trusted. Check Settings > Engine.")
            }
        } else if job.isRunning {
            // ONLY NOW (clean exit, protocol complete) apply the
            // pending terminal result and unlock eject/quit state.
            // (A job already terminal via refused/job_failed events
            // keeps that phase.)
            if let fv = job.pendingFullyVerified { job.fullyVerified = fv }
            if let sw = job.pendingSafeToWipe { job.safeToWipe = sw }
            job.phase = job.pendingTerminalOk ? .done : .failed
            return job.pendingTerminalOk
        }
        return false
    }

    // JSONSerialization bridges 0 and 1 to Bool. They are not proof that
    // the engine actually reported a Boolean verdict.
    private static func eventBool(_ value: Any?) -> Bool? {
        guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }
        return number.boolValue
    }

    /// Returns false when a safety-bearing event is missing required fields —
    /// the caller must treat that as a protocol violation and fail closed.
    static func apply(event obj: [String: Any], to job: Job) -> Bool {
        defer { job.publishProgress() }
        if let raw = obj["empty_clip_count"] {
            guard eventBool(raw) == nil, let count = raw as? Int, count >= 0 else { return false }
            // The count is repeated in case the warning list is capped. Never let a later message hide it.
            job.emptyClipCount = max(job.emptyClipCount, count)
        }
        switch obj["event"] as? String {
        case "card_recognized", "camera_history_preserved":
            break
        case "finalizing", "finalizing_started":
            job.phase = .reports
            job.currentFile = ""
            job.stopThroughput()
        case "identity_ambiguous":
            job.warn("Card matches more than one earlier card. Treated as new; check the card name.")
        case "refused_label_collision", "job_failed":
            job.phase = obj["event"] as? String == "job_failed" ? .failed : .refused
            let raw = (obj["message"] ?? obj["error"]) as? String
                ?? "The copy engine stopped without saying why. Keep the card and try again."
            job.error(Self.permissionMessage(raw) ?? raw)
        case "job_started":
            job.phase = .copying
            job.bytesTotal = (obj["bytes"] as? NSNumber)?.int64Value ?? 0
            job.filesTotal = obj["files"] as? Int ?? 0
            // Ordered card roots — the lane group's spine (one lane per
            // destination, engine-authoritative order).
            job.laneRoots = obj["destinations"] as? [String] ?? []
            job.startedDate = Date()
            job.recordThroughput(0, phase: "copy")
        case "source_warning":
            if let msg = obj["message"] as? String { job.warn(msg) }
        case "file_started":
            job.currentFile = obj["path"] as? String ?? ""
            job.currentFileDone = 0
            job.noteFileActivity()
            job.filesStarted += 1
        case "file_progress":
            // path and done are REQUIRED in protocol 3: a pathless event used
            // to charge its bytes to whatever file happened to be displayed
            // (round-15 PR review finding 5).
            guard let path = obj["path"] as? String,
                  let done = (obj["done"] as? NSNumber)?.int64Value else {
                return false
            }
            if path == job.currentFile { job.currentFileDone = done }
            job.recordCopyProgress(path: path, done: done)
            // A second read of a file saved beside another adds no bytes
            // (they were counted once), but it is still the card moving.
            job.notePipelineActivity(verifyingCopy: false)
            job.recordThroughput(job.copyBytesRead, phase: "copy")
        case "file_done":
            if let path = obj["path"] as? String,
               let text = obj["xxh64"] as? String, text.count == 16,
               let hash = UInt64(text, radix: 16) {
                job.verifiedFileHashes[path] = hash
                if let savedAs = obj["saved_as"] as? [String: String] {
                    for (root, rel) in savedAs { job.savedAsPaths[root, default: [:]][path] = rel }
                }
                if let identity = obj["identity"] as? [String: [String: Any]] {
                    for (root, fields) in identity {
                        if let id = DestinationFileIdentity(json: fields) {
                            job.verifiedFileIdentities[root, default: [:]][path] = id
                        }
                    }
                }
            }
            job.bytesFinished += (obj["bytes"] as? NSNumber)?.int64Value ?? 0
            job.notePipelineActivity(verifyingCopy: false)
            // Pipelined verification: file N's done event lands while file N+1
            // is already streaming — never zero the counter of a LATER file.
            if let donePath = obj["path"] as? String {
                if donePath == job.currentFile { job.currentFileDone = 0 }
                // Nothing legitimate follows a file's done event — drop its
                // progress entry so 100k-file cards stay bounded (round-15
                // PR review finding 4).
                job.finishCopyProgress(path: donePath)
                job.finishReadBack(path: donePath)
            }
            switch obj["outcome"] as? String {
            case "verified", "size-only": job.filesCopied += 1
            case "skipped": job.filesSkipped += 1
            default: job.filesFailed += 1
            }
            // Per-destination VERIFIED accumulation for the lanes — the
            // engine already ships the per-root status map on every
            // file_done; no engine change, no protocol change.
            if let status = obj["status"] as? [String: String] {
                let bytes = (obj["bytes"] as? NSNumber)?.int64Value ?? 0
                for (root, s) in status {
                    job.recordDestinationStatus(root: root, status: s, bytes: bytes)
                }
            }
        case "file_skipped_duplicate":
            let bytes = (obj["bytes"] as? NSNumber)?.int64Value ?? 0
            job.bytesFinished += bytes
            job.filesSkipped += 1
            job.recordTrustedSkipForAllDestinations(bytes: bytes)
        case "file_skipped_content_match":
            break  // bytes for this file arrive with its file_done event
        case "verify_progress":
            // Heartbeat only: bytes read back from a destination. Never
            // evidence, never counted into any total — it just tells the
            // stall readout the pipeline is moving.
            job.notePipelineActivity(verifyingCopy: true)
            if let root = obj["destination"] as? String, let path = obj["path"] as? String,
               let done = (obj["done"] as? NSNumber)?.int64Value,
               let size = (obj["size"] as? NSNumber)?.int64Value {
                job.noteReadBack(root: root, path: path, done: done, size: size)
            }
        case "file_kept_both":
            // A different file already had this name, so the engine saved
            // this one beside it ("C0001_2.MP4") and verified it like any
            // other. Nothing failed and nothing was replaced: the file's
            // done event counts it, and the report says where it went.
            break
        case "verification_failed", "source_inconsistent", "name_collision", "file_failed",
             "trusted_divergence":
            // Remember how the engine words this same failure so job_done
            // does not add it again. Path plus destination, because one file
            // can fail on two destinations and both must stay listed.
            let problemPath = obj["path"] as? String ?? ""
            if let lost = obj["withdrawn"] {
                guard obj["event"] as? String == "file_failed", let fields = lost as? [String: Any],
                      job.withdrawFile(path: problemPath, lost: fields) else { return false }
            }
            if problemPath != "(manifest)" {
                if let d = obj["destination"] as? String {
                    job.reportedProblemPrefixes.insert("\(problemPath) -> \(d): ")
                } else if obj["event"] as? String == "source_inconsistent" {
                    job.reportedProblemPrefixes.insert("\(problemPath): SOURCE INCONSISTENT ")
                } else if obj["event"] as? String == "file_failed" {
                    // A source read failure is worded "path: source read
                    // failed" or "path -> card: source read failed". The
                    // " -> " entry matches only that wording, so another
                    // card's write or commit failure for this file stays.
                    job.reportedProblemPrefixes.insert("\(problemPath): source read failed: ")
                    job.reportedProblemPrefixes.insert("\(problemPath) -> ")
                }
            }
            job.error(fileProblemLine(
                event: obj["event"] as? String ?? "",
                path: obj["path"] as? String ?? "a file",
                destination: obj["destination"] as? String,
                detail: obj["error"] as? String,
                reason: obj["reason"] as? String))
        case "source_reread_started":
            job.phase = .sourceVerify
            job.currentFile = ""
            job.rereadTotal = (obj["total"] as? NSNumber)?.int64Value ?? 0
            job.rereadDone = 0
            job.recordThroughput(0, phase: "reread")
        case "source_reread_progress":
            job.rereadDone = (obj["done"] as? NSNumber)?.int64Value ?? job.rereadDone
            if job.rereadTotal == 0 {
                job.rereadTotal = (obj["total"] as? NSNumber)?.int64Value ?? 0
            }
            job.recordThroughput(job.rereadDone, phase: "reread")
            job.noteFileActivity()
        case "media_analyzed":
            // Report progress only; it never touches safety state.
            guard job.phase == .reports else { break }
            job.reportDone = obj["n"] as? Int ?? job.reportDone
            job.reportTotal = obj["of"] as? Int ?? job.reportTotal
            job.currentFile = obj["path"] as? String ?? ""
        case "job_done":
            job.phase = .reports
            job.stopThroughput()
            job.fullyVerified = obj["fully_verified"] as? Bool ?? false
            job.archiveSources = job.fullyVerified
                ? ArchiveReading.readings(obj["archive_sources"], roots: job.laneRoots) : nil
            if let errs = obj["errors"] as? [String] {
                let seen = Set(job.messages.map(\.text))
                job.appendMessages(errs.filter { e in
                    !seen.contains(e)
                        && !job.reportedProblemPrefixes.contains(where: { pre in
                            e.hasPrefix(pre)
                                && (!pre.hasSuffix(" -> ") || e.contains(": source read failed: "))
                        })
                }.map { JobMessage(severity: .error, text: $0) })
                // The engine sends at most a few hundred; the receipt has all.
                if let total = (obj["errors_total"] as? NSNumber)?.intValue, total > errs.count {
                    job.appendMessages([JobMessage(severity: .error,
                        text: "\(total - errs.count) more errors are listed in the receipt.")])
                }
            }
            if let warns = obj["warnings"] as? [String] {
                let seen = Set(job.messages.map(\.text))
                job.appendMessages(warns.filter { !seen.contains($0) }.map { JobMessage(severity: .warning, text: $0) })
                if let total = (obj["warnings_total"] as? NSNumber)?.intValue, total > warns.count {
                    job.appendMessages([JobMessage(severity: .warning,
                        text: "\(total - warns.count) more warnings are listed in the receipt.")])
                }
            }
        case "attestation":
            // An older engine override can report whole-card clearance
            // without proving that its source read bypassed the Mac's cache
            // or that the backups are separate from the source disk.
            guard let safe = eventBool(obj["safe_to_wipe_source"]),
                  let blockers = obj["safe_to_wipe_blockers"] as? [String] else { return false }
            let eligible = eventBool(obj["eligible_for_approval"]) == true
            let devices = obj["distinct_physical_devices"] as? Int ?? 0
            let scope = (obj["source_scope"] as? String).flatMap(TransferScope.init(rawValue:))
            if safe || eligible {
                guard eligible, scope == .wholeCard, devices >= 2, devices <= job.destinations.count,
                      eventBool(obj["source_disk_identified"]) == true,
                      eventBool(obj["source_fd_nocache"]) == true,
                      eventBool(obj["write_fd_nocache"]) == true,
                      eventBool(obj["verify_fd_nocache"]) == true,
                      eventBool(obj["destination_readback"]) == true else { return false }
            }
            if let context = job.launchPlanSnapshot?.shoot {
                let policy = context.rules
                guard obj["required_copies"] as? Int == policy.copies,
                      eventBool(obj["requires_qc"]) == policy.requireQC,
                      eventBool(obj["requires_editorial"]) == policy.requireEditorial,
                      safe == (eligible && policy.approvals.isEmpty) else { return false }
                if eligible {
                    guard context.parentRun == nil, devices >= policy.copies,
                          Set(blockers) == Set(policy.approvals.map(\.blocker)) else { return false }
                }
            }
            // Validate the entire frame before mutating the live job. A
            // withdrawal during reporting can only remove permission.
            guard !job.sawAttestation || !eligible,
                  job.acceptAttestation(safe: safe, blockers: blockers) else { return false }
            job.physicalDevices = devices
            job.transferScope = scope
            job.copiesOnSourceDisk = obj["copies_on_source_disk"] as? Int ?? 0
            job.eligibleForApproval = eligible && job.launchPlanSnapshot?.shoot != nil
            job.mediaFlushConfirmed = obj["full_flush_before_close"] as? Bool
            job.sourceReadCount = obj["source_read_count"] as? Int
            job.trustedPrior = obj["files_trusted_from_prior_generations"] as? Int ?? 0
        case "manifests_written":
            guard let paths = obj["paths"] as? [String],
                  // The helper above validates the persisted Job state, so
                  // validate this untrusted engine payload against the same
                  // frozen scopes before accepting it.
                  let incoming = JobEvidenceParser.validatedManifestPaths(
                    paths, label: job.label, destinations: job.destinations,
                    laneRoots: job.laneRoots),
                  incoming == paths else {
                return false
            }
            job.manifestPaths = paths
        case "report_written":
            guard let paths = obj["paths"] as? [String],
                  let incoming = JobEvidenceParser.validatedReportPaths(
                    paths, label: job.label, destinations: job.destinations,
                    laneRoots: job.laneRoots),
                  incoming == paths else {
                return false
            }
            job.reportPaths = paths
            job.reportPath = paths.first(where: {
                ($0 as NSString).pathExtension.lowercased() == "html"
            }) ?? paths.first
            if let htmlPath = paths.first(where: {
                ($0 as NSString).pathExtension.lowercased() == "html"
            }) {
                let receiptCandidate = (htmlPath as NSString).deletingPathExtension + ".receipt.json"
                job.receiptPath = receiptCandidate
            }
            // Protocol 3 engines from round 6 on name the receipts they
            // wrote; with reports off that is the only evidence pointer.
            if let receiptPaths = obj["receipt_paths"] as? [String],
               let validated = JobEvidenceParser.validatedReceiptPaths(
                    receiptPaths, label: job.label, destinations: job.destinations,
                    laneRoots: job.laneRoots),
               let first = validated.first {
                job.receiptPath = first
            }
        case "report_failed":
            job.reportFailed = true
            job.warn(reportFailureLine(obj["error"] as? String))
        case "offload_complete":
            // THE terminal event — but only a PENDING result until the process
            // exits cleanly. Unlocking .done/safeToWipe here would open eject
            // and quit while a (possibly skewed/faulty) engine is still alive
            // and may yet exit nonzero (round-10 finding 3). The termination
            // handler applies this after EOF + protocol + exit-status checks.
            // Strict v3 decode: every terminal verdict field is REQUIRED. A
            // terminal event missing them used to skip the pending
            // assignments and leave earlier optimistic values standing —
            // missing authority failed OPEN (round-15 PR review finding 2).
            if let invalid = obj["invalidated_destinations"] {
                guard let roots = invalid as? [String], Set(roots).isSubset(of: job.laneRoots),
                      eventBool(obj["ok"]) == false, eventBool(obj["fully_verified"]) == false,
                      eventBool(obj["safe_to_wipe_source"]) == false else { return false }
                job.withdrawDestinations(roots)
            }
            guard let ok = eventBool(obj["ok"]),
                  let fv = eventBool(obj["fully_verified"]),
                  let sw = eventBool(obj["safe_to_wipe_source"]) else { return false }
            // Older protocol 3 engines report only the attestation. When a final card decision
            // is present, the app and the command line must agree before the app can clear it.
            if let raw = obj["safe_to_clear"] {
                guard eventBool(raw) == (sw && job.emptyClipCount == 0) else { return false }
            }
            // A share can stop counting after the attestation, so the last
            // count may only go down. Older engines do not send it.
            if let raw = obj["distinct_physical_devices"] {
                guard eventBool(raw) == nil, let devices = raw as? Int, devices >= (sw ? 2 : 0) else { return false }
                job.physicalDevices = min(job.physicalDevices, devices)
            }
            return job.acceptTerminal(ok: ok, fullyVerified: fv, safeToWipe: sw)
        default:
            break
        }
        return true
    }

    /// Spoken by VoiceOver; finishing a job had no spoken result at all.
    private func announce(_ text: String) {
        guard Bundle.main.bundleIdentifier != nil else { return }
        // High priority so a game announcement cannot cut off a safety notice.
        var spoken = AttributedString(text)
        spoken.accessibilitySpeechAnnouncementPriority = .high
        AccessibilityNotification.Announcement(spoken).post()
    }

    /// Macs where the banner can never appear: the column says so once
    /// instead of leaving a finished job silent (tester feedback, 2026-11-03).
    func refreshNotificationStatus() {
        guard Bundle.main.bundleIdentifier != nil else { return }
        UNUserNotificationCenter.current().getNotificationSettings { [weak self] settings in
            let denied = settings.authorizationStatus == .denied
            Task { @MainActor [weak self] in
                if self?.notificationsOff != denied { self?.notificationsOff = denied }
            }
        }
    }

    /// Ask at the first Start, while the operator is at the Mac, not when the
    /// first job finishes and nobody is there to click Allow. Notify still
    /// asks if this prompt was dismissed.
    private func requestNotificationPermissionIfUndetermined() {
        guard Bundle.main.bundleIdentifier != nil,
              UserDefaults.standard.object(forKey: Pref.notifyOnCompletion) == nil
                || UserDefaults.standard.bool(forKey: Pref.notifyOnCompletion) else { return }
        let center = UNUserNotificationCenter.current()
        center.getNotificationSettings { [weak self] settings in
            guard settings.authorizationStatus == .notDetermined else { return }
            center.requestAuthorization(options: [.alert, .sound]) { [weak self] _, _ in
                Task { @MainActor [weak self] in self?.refreshNotificationStatus() }
            }
        }
    }

    nonisolated static func showsNotificationsOffHint(off: Bool, notifyOnCompletion: Bool,
                                                      dismissed: Bool, hasLiveJobs: Bool) -> Bool {
        off && notifyOnCompletion && !dismissed && hasLiveJobs
    }

    func dismissAllDone() { allDoneJobIDs = [] }

    /// Settled job cards the operator dismissed from the column, each keyed
    /// to the alarm state it had at that moment. A failed transfer had no
    /// way off the screen (beta tester, 2026-11-03). Nothing is deleted:
    /// History keeps the record, and a card whose alarm state changes after
    /// the dismissal (a later damage finding) comes back.
    @Published private(set) var dismissedJobAlarms: [UUID: String] = [:]

    func dismissJob(_ job: Job) {
        guard !job.isRunning else { return }
        dismissedJobAlarms[job.id] = JobDismissal.alarmKey(job)
        dismissedJobAlarms = dismissedJobAlarms.filter { id, _ in jobs.contains { $0.id == id } }
    }

    func isDismissed(_ job: Job) -> Bool {
        JobDismissal.isHidden(job, dismissedAs: dismissedJobAlarms[job.id])
    }

    /// Called for each settled job. When the last running or queued job
    /// settles, everything that finished since the Mac was last idle becomes
    /// one summary. Internal for the check suite.
    func noteFinishedForAllDone(_ job: Job) {
        guard !job.restoredFromJournal else { return }
        finishedSinceIdle.insert(job.id)
        settleAllDoneIfIdle()
    }

    /// Queued jobs count as running, so a one-at-a-time batch stays open
    /// until its last card settles or is removed from the queue.
    func settleAllDoneIfIdle() {
        guard !finishedSinceIdle.isEmpty, pendingDestinationNotifications.isEmpty,
              !jobs.contains(where: { $0.isRunning }) else { return }
        let finished = jobs.filter { finishedSinceIdle.contains($0.id) }
        finishedSinceIdle = []
        allDoneJobIDs = Set(finished.map(\.id))
        guard let summary = allDoneSummary else { return }
        announce(summary.line)
        // Nobody needs a banner for a batch they stopped themselves.
        guard !finished.allSatisfy({ $0.stopRequested }),
              Bundle.main.bundleIdentifier != nil,
              UserDefaults.standard.object(forKey: Pref.notifyOnCompletion) == nil
                || UserDefaults.standard.bool(forKey: Pref.notifyOnCompletion) else { return }
        let content = UNMutableNotificationContent()
        content.title = "Dumptruck"
        content.body = summary.line
        // Only the newest batch keeps a banner, so one retirement can never
        // leave an older all-clear behind.
        if let previous = allDoneNotificationID {
            UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [previous])
        }
        let identifier = "all-done-\(UUID().uuidString)"
        allDoneNotificationID = identifier
        let request = UNNotificationRequest(identifier: identifier,
                                            content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request)
    }

    private func notifyWithheld(job: Job, speak: Bool) {
        let message = "Keep the card. Check the copies before clearing it."
        if speak { announce("\(job.label): \(message)") }
        // A pending check that ends without a verdict needs a cue, but
        // the success chime would imply that the check passed.
        Haptics.level()
        if UserDefaults.standard.bool(forKey: Pref.soundEffects) {
            lastVerdictSoundUptime = ProcessInfo.processInfo.systemUptime
            activeSound = NSSound(named: "Tink")
            activeSound?.volume = 0.35
            activeSound?.play()
        }
        dispatchWebhookNotification(for: job, withheldSafe: true)
        postCompletionBanner(for: job, keepCardMessage: message)
    }

    private func notify(job: Job) {
        // Completion channels must not send a fresh SAFE claim after the
        // destination check refused current authority, including webhooks.
        // VoiceOver is the same claim out loud, so it waits here too.
        if job.verdict == .safeToWipe, !isCurrentSourceVerdict(job) {
            notifyWithheld(job: job, speak: true)
            return
        }
        playSound(for: job)
        switch job.verdict {
        case .safeToWipe: Haptics.verdictSuccess()
        case .verifiedKeepCard where !job.verifiedNeedsAttention: Haptics.verdictSuccess()
        case .failed where !job.stopRequested: Haptics.verdictFailure()
        case .running, .failed, .unverified, .verifiedKeepCard: break
        }
        announce(job.spokenResult)
        // Auto-eject only on the strongest outcome, never on anything lesser.
        if UserDefaults.standard.bool(forKey: Pref.autoEjectWhenSafe),
           job.verdict == .safeToWipe,
           let vol = volumes.first(where: { $0.path == job.sourcePath }),
           canEject(vol) {
            eject(vol, approval: .currentSource(job.id))
        }
        dispatchWebhookNotification(for: job)
        postCompletionBanner(for: job, keepCardMessage: job.verdict == .verifiedKeepCard ? job.emptyClipWarning : nil)
    }

    private func postCompletionBanner(for job: Job, keepCardMessage: String? = nil) {
        // A Stop the operator pressed a moment ago needs no time-sensitive
        // "FAILED — DO NOT WIPE" banner. The webhook above still reports it:
        // someone watching remotely did not press Stop (Joshua, 2026-09-28).
        guard !job.stopRequested else { return }
        guard Bundle.main.bundleIdentifier != nil else { return }
        guard UserDefaults.standard.object(forKey: Pref.notifyOnCompletion) == nil
              || UserDefaults.standard.bool(forKey: Pref.notifyOnCompletion) else { return }
        let content = UNMutableNotificationContent()
        content.title = "Dumptruck: \(job.label)"
        let hasReport = job.reportPath != nil
        let bannerVerdict: Job.Verdict = keepCardMessage == nil ? job.verdict : .verifiedKeepCard
        switch bannerVerdict {
        case .safeToWipe:
            content.body = job.verdict.displayLine
            content.categoryIdentifier = hasReport
                ? CompletionNotification.safeCategory
                : CompletionNotification.safeNoReportCategory
        // Bodies come from Verdict.displayLine — the one shared mapping
        // (agy audit HIGH 3; Kimi F15).
        case .verifiedKeepCard:
            content.body = keepCardMessage ?? job.displayVerdictLine
            content.categoryIdentifier = hasReport
                ? CompletionNotification.reportCategory
                : CompletionNotification.noReportCategory
        case .unverified:
            content.body = job.verdict.displayLine
            content.categoryIdentifier = hasReport
                ? CompletionNotification.reportCategory
                : CompletionNotification.noReportCategory
        case .failed:
            content.body = job.displayVerdictLine
            content.categoryIdentifier = hasReport
                ? CompletionNotification.reportCategory
                : CompletionNotification.noReportCategory
            content.interruptionLevel = .timeSensitive
        case .running:
            return
        }
        var userInfo: [String: Any] = [
            CompletionNotification.jobIDKey: job.id.uuidString
        ]
        if let reportPath = job.reportPath {
            // Lets Open Report survive an app relaunch. Eject never uses this
            // fallback; it still requires a live, current source assignment.
            userInfo[CompletionNotification.reportPathKey] = reportPath
        }
        content.userInfo = userInfo
        // One sound per completion. With the truck effects on, notify
        // already played the done or failure clip, and the system chime on
        // top of it was a second sound for the same event. With them off,
        // the system sound is the only audible cue, and macOS lets the
        // operator silence it per app in Notifications settings
        // (Joshua, 2026-09-28). AppDelegate.willPresent follows the same rule.
        content.sound = UserDefaults.standard.bool(forKey: Pref.soundEffects)
            ? nil
            : .default
        let center = UNUserNotificationCenter.current()
        center.setNotificationCategories(Self.notificationCategories)
        let request = UNNotificationRequest(
            identifier: job.id.uuidString, content: content, trigger: nil)
        let jobID = job.id
        let requiresCurrentSourceAuthority = bannerVerdict == .safeToWipe
        center.getNotificationSettings { settings in
            switch settings.authorizationStatus {
            case .notDetermined:
                center.requestAuthorization(options: [.alert, .sound]) { allowed, _ in
                    if allowed {
                        self.addNotificationIfStillAuthoritative(
                            request, jobID: jobID,
                            requiresCurrentSourceAuthority: requiresCurrentSourceAuthority)
                    }
                }
            case .authorized, .provisional, .ephemeral:
                self.addNotificationIfStillAuthoritative(
                    request, jobID: jobID,
                    requiresCurrentSourceAuthority: requiresCurrentSourceAuthority)
            case .denied:
                break
            @unknown default:
                break
            }
        }
    }

    private func dispatchWebhookNotification(for job: Job, withheldSafe: Bool = false) {
        guard UserDefaults.standard.bool(forKey: Pref.webhookEnabled) else { return }
        let endpoint = UserDefaults.standard.string(forKey: Pref.webhookURL) ?? ""
        let trimmedEndpoint = endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedEndpoint.isEmpty else {
            recordWebhookWarning("Remote webhook enabled but endpoint URL is empty", for: job)
            return
        }
        let payload = WebhookPayload.from(job: job, withheldSafe: withheldSafe)
        var secret = KeychainWebhookSecretStore.shared.loadSecret()
        // The secret goes only to the server it was saved for, so editing
        // the URL never hands an old token to a new host.
        let savedOrigin = UserDefaults.standard.string(forKey: Pref.webhookSecretOrigin) ?? ""
        if secret != nil {
            if !WebhookEndpointValidator.secretAllowed(savedOrigin: savedOrigin, endpoint: trimmedEndpoint) {
                secret = nil
                recordWebhookWarning("Webhook sent without the bearer secret: the URL now points at a different server than the secret was saved for. Re-enter the secret in Settings > General.", for: job)
            } else if savedOrigin.isEmpty, let origin = WebhookEndpointValidator.origin(of: trimmedEndpoint) {
                UserDefaults.standard.set(origin, forKey: Pref.webhookSecretOrigin)
            }
        }
        let jobID = job.id
        Task { @MainActor [weak self, weak job] in
            let result = await WebhookNotificationService.shared.deliver(
                payload: payload,
                endpointURLString: trimmedEndpoint,
                bearerSecret: secret
            )
            if case .failed(let warning) = result {
                guard let self, let job,
                      self.jobs.contains(where: { $0.id == jobID }) else { return }
                self.recordWebhookWarning(warning, for: job)
            }
        }
    }

    /// Webhook delivery is an observability side effect. Its failure is a
    /// warning, never an engine error: this helper persists the warning after
    /// terminal finalization without touching verdict, report, queue, or
    /// eject authority.
    private func recordWebhookWarning(_ warning: String, for job: Job) {
        guard jobs.contains(where: { $0.id == job.id }) else { return }
        job.warn(warning)
        _ = persistJournal()
        objectWillChange.send()
    }

    private nonisolated func addNotificationIfStillAuthoritative(
        _ request: UNNotificationRequest,
        jobID: UUID,
        requiresCurrentSourceAuthority: Bool
    ) {
        Task { @MainActor [weak self] in
            guard let self,
                  let job = self.jobs.first(where: { $0.id == jobID }) else { return }
            // A SAFE banner still waiting here must not post after a demotion.
            if requiresCurrentSourceAuthority,
               job.verdict != .safeToWipe || !self.isCurrentSourceVerdict(job) { return }
            try? await UNUserNotificationCenter.current().add(request)
        }
    }

    /// A SAFE notification is another eject-authority surface, not merely a
    /// historical log line. Remove it when this mount path is re-assigned or
    /// changes in place; its action is independently guarded as defense in depth.
    private func retireSafeNotifications(for sourcePath: String, revoking revoked: UUID? = nil) {
        // The batch line reads its jobs; let the strip redraw, and take back
        // an all-clear banner that may no longer be true.
        if !allDoneJobIDs.isEmpty { objectWillChange.send() }
        if Bundle.main.bundleIdentifier != nil, let id = allDoneNotificationID {
            UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [id])
            allDoneNotificationID = nil
        }
        guard Bundle.main.bundleIdentifier != nil else { return }
        var identifiers = jobs
            .filter { $0.sourcePath == sourcePath && $0.verdict == .safeToWipe }
            .map { $0.id.uuidString }
        // A job demoted just before this call no longer reads SAFE, but its
        // banner still does.
        if let revoked, !identifiers.contains(revoked.uuidString) {
            identifiers.append(revoked.uuidString)
        }
        guard !identifiers.isEmpty else { return }
        let center = UNUserNotificationCenter.current()
        center.removeDeliveredNotifications(withIdentifiers: identifiers)
        center.removePendingNotificationRequests(withIdentifiers: identifiers)
    }

    private static let notificationCategories: Set<UNNotificationCategory> = {
        let open = UNNotificationAction(
            identifier: CompletionNotification.openReportAction,
            title: "Open Report", options: [.foreground])
        let eject = UNNotificationAction(
            identifier: CompletionNotification.ejectCardAction,
            title: "Eject Card", options: [.foreground])
        return [
            UNNotificationCategory(identifier: CompletionNotification.reportCategory,
                                   actions: [open], intentIdentifiers: []),
            UNNotificationCategory(identifier: CompletionNotification.noReportCategory,
                                   actions: [], intentIdentifiers: []),
            UNNotificationCategory(identifier: CompletionNotification.safeCategory,
                                   actions: [open, eject], intentIdentifiers: []),
            UNNotificationCategory(identifier: CompletionNotification.safeNoReportCategory,
                                   actions: [eject], intentIdentifiers: []),
        ]
    }()

    func handleNotificationAction(
        _ actionIdentifier: String,
        jobID: String?,
        reportPath: String?
    ) {
        let job = jobID
            .flatMap(UUID.init(uuidString:))
            .flatMap { id in jobs.first(where: { $0.id == id }) }
        switch actionIdentifier {
        case CompletionNotification.openReportAction:
            guard let report = job?.reportPath ?? reportPath,
                  FileManager.default.fileExists(atPath: report) else {
                lastSetupError = "That completion report is no longer available."
                return
            }
            NSWorkspace.shared.open(URL(fileURLWithPath: report))
        case CompletionNotification.ejectCardAction:
            guard let job else {
                lastEjectError = "Eject blocked: the completed job is no longer available."
                return
            }
            guard job.verdict == .safeToWipe else {
                lastEjectError = "Eject blocked: this job is no longer "
                    + Job.Verdict.safeToWipe.displayLine + "."
                return
            }
            // Notification actions can live for hours. Never let an old SAFE
            // notification act on a later same-path mount or on a card that
            // has since started another run. The current assignment session
            // and newest job must both still be the notification's job.
            guard isCurrentSourceVerdict(job) else {
                lastEjectError = "Eject blocked: this notification is stale for the card now mounted."
                return
            }
            guard let volume = volumes.first(where: { $0.path == job.sourcePath }) else {
                lastEjectError = "Eject blocked: the source volume is no longer mounted."
                return
            }
            guard canEject(volume) else {
                lastEjectError = "Eject blocked: the source is in use or its verified state changed."
                return
            }
            eject(volume, approval: .currentSource(job.id))
        default:
            break
        }
    }

    // MARK: eject

    /// The interlock: a volume participating in ANY running job — as source OR
    /// destination, at any depth — never ejects silently; a source ejects only
    /// once every one of its jobs reached a terminal verified state.
    /// Whether a rail shows an eject control at all (one-click or forced).
    /// External drives count whatever Cocoa's "ejectable" flag says: it is
    /// false for every USB hard drive, so the two round-3 QA destinations
    /// had no eject control (R3-05). A whole-volume source stays ejectable
    /// regardless, as before.
    func offersEject(_ volume: Volume) -> Bool {
        // diskutil eject operates on local disks, not SMB/NFS mounts.
        volume.isLocal && (volume.isEjectable || volume.isExternal
            || jobs.contains(where: { $0.sourcePath == volume.path }))
    }

    /// The jobs matching `include`, newest run first. `jobs` is DISPLAY
    /// order, and a retry queued behind waiting cards is inserted below its
    /// own older failure, so "first match" read the failure as the latest
    /// run: the retry's SAFE could never become current, eject stayed
    /// locked and the rail stayed silent (Joshua, 2026-09-28). This
    /// session's jobs order by creation time; records restored from the
    /// journal are older than all of them and keep their saved order.
    func runsNewestFirst(_ include: (Job) -> Bool) -> [Job] {
        jobs.enumerated()
            .filter { include($0.element) }
            .sorted { a, b in
                let aRestored = a.element.restoredFromJournal
                let bRestored = b.element.restoredFromJournal
                if aRestored != bRestored { return !aRestored }
                if !aRestored, a.element.createdUptime != b.element.createdUptime {
                    return a.element.createdUptime > b.element.createdUptime
                }
                return a.offset < b.offset
            }
            .map(\.element)
    }

    /// The end-of-day pile: every mounted card that a settled job read as
    /// its source and that one-click eject already allows. Drives that only
    /// received copies are not cards and stay mounted; a card whose verdict
    /// is stale, running, or force-eject-only is left for its own control.
    /// Joshua, 2026-10-05: "an eject all for stuff that's dumped".
    var dumpedCardVolumes: [Volume] {
        volumes.filter { volume in
            jobs.contains { !$0.isRunning && pathsOverlap($0.sourcePath, volume.path)
                && runReadThisMount($0, volume) }
                && offersEject(volume) && canEject(volume)
        }
    }

    /// One click for the whole pile. Each eject re-checks its own gate, so a
    /// card whose verdict moved between render and click is skipped, not
    /// forced.
    func ejectDumpedCards(from control: UUID? = nil) {
        for volume in dumpedCardVolumes where canEject(volume) {
            guard let job = runsNewestFirst({
                sourceReads($0.sourcePath, volume.path) && runReadThisMount($0, volume)
            }).first else { continue }
            eject(volume, from: control, approval: .currentSource(job.id))
        }
    }

    /// Every mounted card whose last eject refusal belongs to `control`, so
    /// one button that ejects several cards can list each reason.
    func ejectRefusals(initiatedBy control: UUID) -> [(volume: Volume, reason: String)] {
        volumes.compactMap { volume in
            guard showsEjectRefusal(volume, control: control),
                  let reason = ejectRefusal(for: volume) else { return nil }
            return (volume, reason)
        }
    }

    /// A green card's Eject Source button. Re-checked at the click, since a
    /// continuation may have started since the row rendered; a refusal shows
    /// under that button, not only in the window banner.
    func ejectSource(of job: Job, from control: UUID) {
        guard let vol = volumes.first(where: { $0.path == job.sourcePath }) else { return }
        guard job.verdict == .safeToWipe, isCurrentSourceVerdict(job), canEject(vol) else {
            let key = Self.ejectRefusalKey(vol)
            ejectInitiators[key] = control
            ejectRefusals[key] = ejectHold(vol)?.summary
                ?? "The result for this card no longer applies. Use its eject button under Sources."
            return
        }
        eject(vol, from: control, approval: .currentSource(job.id))
    }

    /// Earlier custody damage on a card folder this job writes again stays
    /// on the new job, matched by folder identity so `show` and `Show` are
    /// one folder, and filed under the new job's own lane spelling.
    /// How a case-insensitive APFS volume compares names: Unicode case
    /// folding (so "ſ" matches "s") on canonically composed text.
    private static func foldedName(_ path: String) -> String {
        path.precomposedStringWithCanonicalMapping.folding(options: [.caseInsensitive], locale: nil)
    }

    static func carryCustodyFailures(into job: Job, from previousJobs: [Job]) {
        let laneIDs = job.laneRoots.map { ($0, fileID($0)) }
        for previous in previousJobs {
            for (lane, failure) in previous.custodyFailures {
                let laneID = fileID(lane)
                // By identity while both folders exist; by name, ignoring
                // capitals on a case-insensitive volume, when the old folder
                // is gone and the engine has not recreated this one yet.
                guard let ownLane = laneIDs.first(where: { own, ownID in
                    own == lane || (laneID != nil && ownID == laneID)
                        || (LaunchPlanValidation.caseSensitivityOfNearestFolder(own) != true
                            && foldedName(own) == foldedName(lane))
                })?.0 else { continue }
                if job.custodyFailures[ownLane].map({ $0.date < failure.date }) ?? true {
                    job.custodyFailures[ownLane] = failure.relabeled(folder: ownLane)
                }
            }
        }
    }

    /// A running job, or one restored after a crash whose engine could not
    /// be ruled out: that process may still be writing, so eject needs force.
    static func mayStillBeWriting(_ job: Job) -> Bool {
        job.isRunning || job.unresolvedRecoveryPhase != nil
    }

    func canEject(_ volume: Volume) -> Bool {
        guard !checkingMedia(volume.path) else { return false }
        // A confirmed force eject remains available, but no one-click or
        // automatic eject may rely on an undurable terminal verdict.
        guard journalError == nil else { return false }
        // Batch candidates are staged sources too. An older SAFE job at the
        // same path cannot authorize eject while a new batch is being prepared.
        if batchStagingModel.candidates.contains(where: { pathsOverlap($0.path, volume.path) }) {
            return false
        }
        let stagedAsSource = sourcePath.map { sourceReads($0, volume.path) } == true
        let involved = runsNewestFirst { job in
            // An engine that may still be running holds its source even if
            // the card was plugged in again after the job began.
            (sourceReads(job.sourcePath, volume.path)
                && (runReadThisMount(job, volume) || Self.mayStillBeWriting(job)))
                || job.destinations.contains(where: { pathsOverlap($0, volume.path) })
        }
        // A source staged but never verified (or re-staged/re-written since
        // verification) requires the explicit force-eject wall. Historical
        // jobs at the same mount path do not make this assignment safe.
        if involved.isEmpty { return !stagedAsSource }
        if involved.contains(where: Self.mayStillBeWriting) { return false }
        // jobs is newest-first. A later verified retry supersedes an older
        // failure for the same source; the reverse ordering must stay locked.
        let sourceJobs = involved.filter {
            sourceReads($0.sourcePath, volume.path) && runReadThisMount($0, volume)
        }
        // A historical source record is evidence for the searchable history,
        // not a current mount assignment. One-click source eject needs live
        // identity proof: either the staged session or a batch session with
        // its post-terminal watcher — both enforced by isCurrentSourceVerdict,
        // which restored or superseded records can never satisfy. Destination-
        // only history may still be ejected once no transfer is running.
        if let latest = sourceJobs.first {
            guard isCurrentSourceVerdict(latest) else { return false }
        } else {
            guard !stagedAsSource else { return false }
        }
        return Job.latestSourceRunsAllowEject(sourceJobs)
    }

    /// Only runs since this card was plugged in speak for it. A run created
    /// before its disk appeared read some earlier card mounted at the same
    /// path, or this card in an earlier session: either way it is the past.
    /// A turbo copy of an old "MixPre" card kept a freshly formatted MixPre
    /// card behind "Eject an UNVERIFIED card?" eleven days later (Joshua,
    /// 2026-11-20: "it shouldn't have anything to do with stuff in the
    /// past"). Unknown appearance time counts every run, as before, and so
    /// does a live transfer: a paused job can resume after a replug, and
    /// one that finished after the card appeared ran on this mount too.
    func runReadThisMount(_ job: Job, _ volume: Volume) -> Bool {
        guard !job.isRunning, let appeared = volume.appearedAt else { return true }
        if let finished = job.recheckedAt ?? job.finishedDate, finished > appeared { return true }
        return job.createdDate >= appeared
    }

    /// True when a job or staged source with this path reads from the
    /// volume. A selection set lives in the staging folder but reads from
    /// the drive it lists.
    private func sourceReads(_ sourcePath: String, _ volumePath: String) -> Bool {
        pathsOverlap(LooseSourceStaging.sourceLocation(of: sourcePath), volumePath)
    }

    /// Why `canEject` withheld the one-click eject. The eject control's
    /// tooltip and the warning sheet both read this one answer. The sheet
    /// used to know only "running" and "not fully verified", so a card
    /// verified to ONE drive fell through to "Eject an UNVERIFIED card?"
    /// with Force Eject as the only way out (Joshua, 2026-09-28).
    enum EjectHold {
        /// A transfer is reading this card or writing this drive right now.
        case transferRunning(Job, asSource: Bool)
        /// The newest run touching this volume ended FAILED or UNVERIFIED.
        case copiesUnverified(Job, asSource: Bool)
        /// A later Verify Old Copies run found damage in a copy.
        case custodyDamaged(Job)
        /// Verified, but the engine withheld SAFE TO WIPE. `singleDrive`
        /// only when the sole blocker is "one known physical device".
        case verifiedNotSafe(Job, singleDrive: Bool)
        /// A SAFE verdict exists but no longer vouches for this mount.
        case verdictNotCurrent(Job)
        /// A SAFE verdict whose post-verdict re-check of the copies has not
        /// finished yet. Ejecting the card is harmless; wiping must wait.
        case destinationCheckPending(Job)
        /// Staged for an offload that has not run.
        case notOffloaded
        /// The job journal failed, so no verdict is durable.
        case journalUnavailable

        /// A warning the operator accepted can cover only that warning
        /// about that job. A new risk requires its own confirmation.
        func matches(_ other: EjectHold) -> Bool {
            guard job?.id == other.job?.id else { return false }
            switch (self, other) {
            case (.transferRunning(_, let a), .transferRunning(_, let b)),
                 (.copiesUnverified(_, let a), .copiesUnverified(_, let b)),
                 (.verifiedNotSafe(_, let a), .verifiedNotSafe(_, let b)): return a == b
            case (.custodyDamaged, .custodyDamaged), (.verdictNotCurrent, .verdictNotCurrent),
                 (.destinationCheckPending, .destinationCheckPending),
                 (.notOffloaded, .notOffloaded), (.journalUnavailable, .journalUnavailable): return true
            default: return false
            }
        }

        var job: Job? {
            switch self {
            case .transferRunning(let job, _), .copiesUnverified(let job, _),
                 .custodyDamaged(let job), .verifiedNotSafe(let job, _),
                 .verdictNotCurrent(let job), .destinationCheckPending(let job):
                return job
            case .notOffloaded, .journalUnavailable:
                return nil
            }
        }

        /// One line for the eject control's tooltip.
        var summary: String {
            switch self {
            case .transferRunning: return "A transfer is using this drive. Eject asks first."
            case .copiesUnverified: return "Copies not verified. Eject asks first."
            case .custodyDamaged: return "A later check found a damaged copy. Eject asks first."
            case .verifiedNotSafe(_, let singleDrive):
                return singleDrive ? "Verified to one drive only. Keep the card."
                                   : "Verified, but not yet safe to clear. Keep the card."
            case .verdictNotCurrent: return "The earlier verdict no longer covers this card. Eject asks first."
            case .destinationCheckPending: return "Still re-checking the copies. Don't clear the card yet."
            case .notOffloaded: return "Not offloaded yet. Eject asks first."
            case .journalUnavailable: return "Job history unavailable. Eject asks first."
            }
        }

        /// The keep-the-card line for a one-click eject. Only a verified
        /// card ejects on one click and still needs keeping; the other
        /// summaries say "Eject asks first", which a one-click button can't.
        var keepReminder: String? {
            if case .verifiedNotSafe = self { return summary }
            return nil
        }
    }

    /// Labels of SAFE cards whose live copy watch has a lane on this drive:
    /// ejecting it ends that watch and the verdict stops being current. The
    /// one-click eject tooltip says so up front (Joshua, 2026-09-28).
    func safeWatchesEndedByEjecting(_ volume: Volume) -> [String] {
        jobs.filter { job in
            jobDestinationMonitors[job.id] != nil
                && job.destinationAuthorityWithdrawn == nil
                && verdictLaneRoots(job).contains { pathsOverlap($0, volume.path) }
        }
        .map(\.label)
    }

    func ejectHold(_ volume: Volume) -> EjectHold? {
        guard !canEject(volume) else { return nil }
        let involved = runsNewestFirst { job in
            // An engine that may still be running holds its source even if
            // the card was plugged in again after the job began.
            (sourceReads(job.sourcePath, volume.path)
                && (runReadThisMount(job, volume) || Self.mayStillBeWriting(job)))
                || job.destinations.contains(where: { pathsOverlap($0, volume.path) })
        }
        if let running = involved.first(where: Self.mayStillBeWriting) {
            return .transferRunning(running, asSource: sourceReads(running.sourcePath, volume.path))
        }
        if journalError != nil { return .journalUnavailable }
        // Same newest-per-source rule as latestSourceRunsAllowEject: an older
        // failure superseded by a later verified retry is history.
        var latestBySource: [String: Job] = [:]
        let sourceJobs = involved.filter {
            sourceReads($0.sourcePath, volume.path) && runReadThisMount($0, volume)
        }
        for job in sourceJobs where latestBySource[job.sourcePath] == nil {
            latestBySource[job.sourcePath] = job
        }
        let latest = sourceJobs.filter { latestBySource[$0.sourcePath]?.id == $0.id }
        if let bad = latest.first(where: { $0.verdict == .failed || $0.verdict == .unverified }) {
            return .copiesUnverified(bad, asSource: true)
        }
        // Before the staged check: re-staging a card that already has a
        // verified run must still say what that run proved.
        // Custody damage revokes SAFE but leaves fullyVerified standing, so
        // it would otherwise read as a proven copy with a benign blocker.
        if let damaged = latest.first(where: { $0.hasCustodyFailure
            || $0.wipeBlockers.contains { $0.contains("found damage") } }) {
            return .custodyDamaged(damaged)
        }
        if let kept = latest.first(where: { $0.verdict == .verifiedKeepCard }) {
            // "Backed up to one drive" only when that is the WHOLE story: the
            // engine also writes "span only 0" for unknown topology, and a
            // failed flush beside the device count is not a one-drive case.
            let singleDrive = kept.wipeBlockers
                == ["copies span only 1 known physical device(s); 2+ required"]
            return .verifiedNotSafe(kept, singleDrive: singleDrive)
        }
        if let stale = latest.first(where: { $0.verdict == .safeToWipe }) {
            // Only the live re-check is missing: its watchers are still up
            // (every retirement path clears the flag) and nothing has
            // withdrawn the verdict. "No longer covers this card" was the
            // wrong alarm for a check that is simply still running.
            if stale.destinationCheckPending, stale.destinationAuthorityWithdrawn == nil {
                return .destinationCheckPending(stale)
            }
            return .verdictNotCurrent(stale)
        }
        if let unverifiedCopy = involved.first(where: { !$0.fullyVerified }) {
            return .copiesUnverified(unverifiedCopy, asSource: false)
        }
        return .notOffloaded
    }

    /// Ejecting only ends a read. When the copy is already verified, or
    /// nothing has been copied from the volume, the eject control ejects on
    /// one click with no sheet: asking first there was friction with no
    /// risk behind it (tester feedback, 2026-11-03). Running, unverified,
    /// damaged, stale or still-checking cases keep the sheet. canEject and
    /// every wipe gate are unchanged.
    func ejectIsHarmless(_ volume: Volume) -> Bool {
        ejectIsHarmless(given: ejectHold(volume))
    }

    /// The same answer for a hold already read, so a view pays for one
    /// ejectHold walk instead of several.
    func ejectIsHarmless(given hold: EjectHold?) -> Bool {
        switch hold {
        case .verifiedNotSafe(let job, _):
            // Only while that verdict still describes the mounted card. A
            // card changed or re-staged since keeps its "keep the card" sheet,
            // and so does a result with something to look at.
            return isCurrentSourceVerdict(job) && !job.verifiedNeedsAttention
        case .notOffloaded: return true
        default: return false
        }
    }

    /// What an eject control shows, from one ejectHold read. `hold == nil`
    /// is canEject, because ejectHold returns nil only when canEject is true.
    /// Every rail row renders this, and each walk resolves symlinks per job.
    func ejectState(_ volume: Volume) -> (hold: EjectHold?, oneClick: Bool) {
        forDisplay {
            let hold = ejectHold(volume)
            return (hold, hold == nil || ejectIsHarmless(given: hold))
        }
    }

    /// A queued request carries only the approval it received. Automatic
    /// and bulk ejects must still have the same current SAFE job, even if
    /// this volume would otherwise allow a one-click eject.
    enum EjectApproval {
        case currentSource(UUID)
        case oneClick
        case confirmed(EjectHold)
    }

    /// `control` is the eject button that asked, if any; a refusal shows on
    /// that button. Callers without one (the CLI, auto-eject, notification
    /// actions) pass nil.
    func eject(_ volume: Volume, from control: UUID? = nil, approval: EjectApproval = .oneClick) {
        guard !ejectingVolumePaths.contains(volume.path) else { return }
        lastEjectError = nil
        ejectRefusals[Self.ejectRefusalKey(volume)] = nil
        ejectInitiators[Self.ejectRefusalKey(volume)] = control
        ejectingVolumePaths.insert(volume.path)
        // `diskutil eject` takes every volume on the physical disk with it,
        // so a sibling partition or APFS volume holding a queued job or a
        // staged destination would vanish too. When another mounted volume
        // shares the disk, unmount only this one; the disk ejects with the
        // last of its volumes. Ejects run one at a time, so two siblings
        // ejected together ("Eject Verified Cards") never both just unmount.
        let identity = Self.mountIdentity(volume)
        let prior = ejectTail
        ejectTail = Task { [weak self] in
            await prior?.value
            var (verb, seen) = await Task.detached {
                let mounts = Self.diskMounts(excluding: volume.path)
                return (Self.ejectVerb(for: volume.path, otherMountedPaths: mounts.map(\.on)),
                        Set(mounts.map { $0.on + "|" + $0.from }))
            }.value
            guard let self else { return }
            // A volume mounted while diskutil was being asked could be a
            // sibling: decide again from the current mounts (path and
            // device) before a disk-wide eject.
            while verb == "eject" {
                let mounts = Self.diskMounts(excluding: volume.path)
                let now = Set(mounts.map { $0.on + "|" + $0.from })
                if now == seen { break }
                seen = now
                verb = await Task.detached {
                    Self.ejectVerb(for: volume.path, otherMountedPaths: mounts.map(\.on))
                }.value
            }
            // Last, with no suspension between this check and diskutil.
            if let refusal = self.queuedEjectRefusal(volume, identity: identity,
                                                     approval: approval) {
                self.lastEjectError = "Eject failed for \(volume.name): \(refusal)"
                // Only while that path is still mounted: a gone volume has
                // no button, and a later mount there must not inherit this.
                if self.volumes.contains(where: { Self.ejectRefusalKey($0) == Self.ejectRefusalKey(volume) }) {
                    self.ejectRefusals[Self.ejectRefusalKey(volume)] = refusal
                }
                self.ejectingVolumePaths.remove(volume.path)
                return
            }
            self.diskutilInFlightPaths.insert(volume.path)
            await self.runDiskutil(verb, on: volume)
        }
    }

    /// Which mount this is: when macOS attached its disk and the volume's
    /// UUID. A card swapped into the same reader keeps the path but not both.
    static func mountIdentity(_ volume: Volume) -> String {
        let uuid = (try? URL(fileURLWithPath: volume.path)
            .resourceValues(forKeys: [.volumeUUIDStringKey]))?.volumeUUIDString ?? "?"
        // Read live from Disk Arbitration, not the cached volume list, so a
        // card swapped in before the list refreshes still differs.
        let appeared = Volume.appearanceDate(ofPath: volume.path)
            .map { String($0.timeIntervalSinceReferenceDate) } ?? "?"
        return appeared + "|" + uuid + "|" + (AppModel.deviceNumber(volume.path).map(String.init) ?? "?")
    }

    /// Checked right before diskutil runs, after any queued eject ahead of
    /// this one: the same mount must still be there, and only the transfer
    /// the caller forced past may still hold it.
    func queuedEjectRefusal(_ volume: Volume, identity: String, approval: EjectApproval) -> String? {
        if checkingMedia(volume.path) { return "Shoot Day is checking this drive. Wait for it to finish." }
        guard let current = volumes.first(where: { $0.path == volume.path }),
              current.appearedAt == volume.appearedAt,
              Self.mountIdentity(current) == identity else {
            return "the volume changed before it could be ejected; nothing was ejected"
        }
        let hold = ejectHold(current)
        if let hold, case .confirmed(let approved) = approval, approved.matches(hold) {
            return nil
        }
        if case .transferRunning = hold {
            return "a transfer started before it could be ejected. Nothing was ejected."
        }
        switch approval {
        case .currentSource(let id):
            guard hold == nil, let job = jobs.first(where: { $0.id == id }),
                  job.verdict == .safeToWipe, !job.destinationCheckPending,
                  runReadThisMount(job, current), sourceReads(job.sourcePath, current.path),
                  isCurrentSourceVerdict(job) else {
                return "the verified result changed while waiting. Keep the card."
            }
        case .oneClick, .confirmed:
            if let hold, !ejectIsHarmless(given: hold) { return hold.summary }
        }
        return nil
    }

    private var ejectTail: Task<Void, Never>?

    /// "unmount" when another mounted volume sits on the same physical disk,
    /// else "eject" (also when the disk cannot be identified).
    nonisolated static func ejectVerb(
        for path: String, otherMountedPaths: [String],
        info: (String) -> [String: Any]? = { diskutilInfo($0) }
    ) -> String {
        guard let mine = info(path).map(physicalDisks(fromDiskutilInfo:)), !mine.isEmpty else {
            return "eject"
        }
        // Never eject the startup disk's device (an external boot drive):
        // its own volumes are left out of the sibling list below.
        if !(info("/").map(physicalDisks(fromDiskutilInfo:)) ?? []).isDisjoint(with: mine) {
            return "unmount"
        }
        for other in otherMountedPaths
        where !(info(other).map(physicalDisks(fromDiskutilInfo:)) ?? []).isDisjoint(with: mine) {
            return "unmount"
        }
        return "eject"
    }

    /// The physical disks under a volume, from `diskutil info -plist`: an
    /// APFS volume's physical stores ("disk7s2" -> "disk7"), otherwise its
    /// parent whole disk ("disk5").
    nonisolated static func physicalDisks(fromDiskutilInfo info: [String: Any]) -> Set<String> {
        if let stores = info["APFSPhysicalStores"] as? [[String: Any]] {
            let disks = stores.compactMap { $0["APFSPhysicalStore"] as? String }.map(wholeDisk(of:))
            if !disks.isEmpty { return Set(disks) }
        }
        return (info["ParentWholeDisk"] as? String).map { [wholeDisk(of: $0)] } ?? []
    }

    nonisolated static func wholeDisk(of bsdName: String) -> String {
        let name = bsdName.hasPrefix("/dev/") ? String(bsdName.dropFirst(5)) : bsdName
        guard name.hasPrefix("disk") else { return name }
        return "disk" + name.dropFirst(4).prefix(while: \.isNumber)
    }

    /// Every mounted disk volume, hidden ones and mounts outside /Volumes
    /// included, except `path` and the startup disk's own volumes.
    nonisolated static func diskMounts(excluding path: String) -> [(on: String, from: String)] {
        var buffer: UnsafeMutablePointer<statfs>?
        let count = getmntinfo(&buffer, MNT_NOWAIT)
        guard count > 0, let buffer else { return [] }
        func text<T>(_ field: T) -> String {
            withUnsafeBytes(of: field) { String(cString: $0.bindMemory(to: CChar.self).baseAddress!) }
        }
        var mounts: [(on: String, from: String)] = []
        for index in 0..<Int(count) {
            let from = text(buffer[index].f_mntfromname)
            guard from.hasPrefix("/dev/disk") else { continue }
            mounts.append((text(buffer[index].f_mntonname), from))
        }
        let startup = mounts.first { $0.on == "/" }.map { wholeDisk(of: $0.from) }
        return mounts.filter { $0.on != path && wholeDisk(of: $0.from) != startup }
    }

    private nonisolated static func diskutilInfo(_ path: String) -> [String: Any]? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/sbin/diskutil")
        p.arguments = ["info", "-plist", path]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return nil }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else { return nil }
        return (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any]
    }

    /// Plain reason for a failed eject, written to read after both
    /// "<name> was not ejected: " and "Eject failed for <name>: ". Only the
    /// first "dissented by PID" line counts: the line after it names the
    /// holder's parent, which is usually launchd.
    nonisolated static func ejectFailureReason(_ output: String) -> String {
        let text = output.trimmingCharacters(in: .whitespacesAndNewlines)
        if let re = try? NSRegularExpression(pattern: #"dissented by PID \d+ \(([^)]+)\)"#,
                                             options: [.caseInsensitive]),
           let m = re.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
           let r = Range(m.range(at: 1), in: text) {
            let name = (String(text[r]) as NSString).lastPathComponent
            if ["mds", "mds_stores", "mdworker", "mdworker_shared"].contains(name) {
                return "Spotlight is still reading it. Wait a moment and eject again."
            }
            return "it is still open in \(name). Close it there and eject again."
        }
        let lines = text.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        return lines.last.map { String($0.suffix(200)) } ?? "The Mac gave no reason. Try again."
    }

    /// Runs diskutil and returns once it has finished and the volume list
    /// reflects it, so the next queued eject sees the result.
    /// diskutil's refusal is raw. When a live transfer still holds the
    /// volume, that transfer is the reason, so say it in plain words. A
    /// queued job has opened nothing yet, so diskutil's own reason stands,
    /// put plainly by ejectFailureReason.
    static func ejectFailureText(diskutilOutput: String, hold: EjectHold?, volumeName: String) -> String {
        if case .transferRunning(let job, let asSource) = hold, job.isRunning, job.phase != .queued {
            return asSource
                ? "A transfer of \(job.label) still has files open on \(volumeName). Stop the transfer first."
                : "A transfer of \(job.label) is still writing to \(volumeName). Stop the transfer first."
        }
        // The whole text: the app's name sits at the front of a long line.
        return ejectFailureReason(diskutilOutput)
    }

    private func runDiskutil(_ verb: String, on volume: Volume) async {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/sbin/diskutil")
        let out = Pipe()
        p.standardOutput = out
        p.standardError = out
        p.arguments = [verb, volume.path]
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            p.terminationHandler = { [weak self] proc in
                let text = String(data: out.fileHandleForReading.readDataToEndOfFile(),
                                  encoding: .utf8) ?? ""
                Task { @MainActor in
                    if proc.terminationStatus != 0, let self {
                        let refusal = Self.ejectFailureText(diskutilOutput: text,
                                                            hold: self.ejectHold(volume),
                                                            volumeName: volume.name)
                        self.lastEjectError = "Eject failed for \(volume.name): \(refusal)"
                        self.ejectRefusals[Self.ejectRefusalKey(volume)] = refusal
                    }
                    self?.refreshVolumes()
                    self?.ejectingVolumePaths.remove(volume.path)
                    self?.diskutilInFlightPaths.remove(volume.path)
                    self?.startNextQueued()
                    done.resume()
                }
            }
            do {
                try p.run()
                // Same EOF rule as every other Pipe here: without closing the
                // parent's write end, the termination handler's read never sees
                // EOF and silently strands one hung thread per eject (Kimi K3 PR
                // review F1's sibling — masked by the unmount notification also
                // refreshing the volume list).
                try? out.fileHandleForWriting.close()
            } catch {
                try? out.fileHandleForWriting.close()
                try? out.fileHandleForReading.close()
                lastEjectError = "Eject failed: \(error.localizedDescription)"
                ejectRefusals[Self.ejectRefusalKey(volume)] = error.localizedDescription
                ejectingVolumePaths.remove(volume.path)
                diskutilInFlightPaths.remove(volume.path)
                startNextQueued()
                done.resume()
            }
        }
    }
}

extension AppModel {
    /// A manual sign-off cannot change what the engine proved. It can
    /// resolve only the named holds on this exact, still-watched run.
    func approvalRefusal(_ job: Job) -> String? {
        if job.launchPlanSnapshot?.shoot?.rulesUnavailable == true || shootBook.error != nil {
            return "Project rules were unavailable. Keep the card and verify again after restoring Shoot Day."
        }
        guard job.awaitingApproval, jobs.contains(where: { $0 === job }) else {
            return "Only a live, fully verified card with pending approvals can be released."
        }
        // A roll shows sign-off for its newest offload alone.
        guard shootBook.data.rolls.contains(where: { $0.jobID == job.id && $0.runID == job.runID }) else {
            return "This roll was offloaded again. Review the newer offload."
        }
        guard job.cardListing != nil else { return "The card or a copy changed, or Dumptruck could not read the card. Check the card and copies again." }
        guard !job.destinationCheckPending, job.destinationAuthorityWithdrawn == nil,
              isCurrentSourceVerdict(job), destinationWatchersReady(for: job) else {
            return "Wait for the copy check to finish. If a drive or the card changed, verify the card again."
        }
        return nil
    }

    @discardableResult
    func approve(_ kind: ApprovalKind, for job: Job, reviewer: String,
                 by: String = NSFullUserName()) async -> String? {
        let name = reviewer.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.count <= 120,
              name.rangeOfCharacter(from: .controlCharacters) == nil else {
            return "Enter the name of the person who approved this card."
        }
        let notPending = "This approval isn’t pending.", changed = "The card or a copy changed. Check the card again."
        guard job.pendingApprovals.contains(kind) else { return notPending }
        if let reason = approvalRefusal(job) { return reason }
        let releases = job.pendingApprovals == [kind]
        if releases {
            // A change can be on disk before its event arrives. The sign-off
            // that releases the card looks at every file itself, waits for
            // changes made during that look, looks again, then asks the watches.
            let path = job.sourcePath, listing = job.cardListing
            let judges = (jobDestinationMonitors[job.id] ?? []).compactMap(\.judge)
            for pause: UInt64 in [0, 500_000_000] {
                try? await Task.sleep(nanoseconds: pause)
                let unchanged = await Task.detached {
                    CardListing(path) == listing && judges.allSatisfy { $0.looksUnchanged() }
                }.value
                guard unchanged else {
                    // The watches can miss this, such as a new date alone. Without
                    // the listing, only a new check can bring the sign-off back.
                    job.cardListing = nil
                    return changed
                }
            }
            // Anything can have happened to the job in the meantime.
            guard job.pendingApprovals == [kind] else { return notPending }
            guard approvalRefusal(job) == nil else { return changed }
        }
        let monitor = sourcePath == job.sourcePath ? sourceMutationMonitor : batchAuthorityMonitors[job.sourcePath]
        let copies = jobDestinationMonitors[job.id] ?? []
        func watchesAreQuiet() -> Bool {
            monitor?.flush()
            return monitor?.isReady == true && copies.allSatisfy { $0.isReady }
        }
        guard watchesAreQuiet() else { return changed }
        let held = job.wipeBlockers
        let prior = job.approvals
        job.approvals.append(CardApproval(kind: kind, reviewer: name, recordedBy: by,
                                          timestamp: Date(), runID: job.runID))
        job.wipeBlockers.removeAll { $0 == kind.blocker }
        job.safeToWipe = job.pendingApprovals.isEmpty && job.wipeBlockers.isEmpty
        func undo() {
            job.safeToWipe = false
            job.approvals = prior
            job.wipeBlockers = held
        }
        guard persistJournal() else {
            undo()
            return journalError ?? "Approval could not be saved. Keep the card."
        }
        // The roll's record must hold the sign-off before a card is released.
        let roll = shootBook.data.rolls.first { $0.runID == job.runID }
        guard shootBook.record(job) else {
            undo()
            _ = persistJournal()
            return shootBook.storageWarning ?? "Approval could not be saved. Keep the card."
        }
        // A change seen during either save must stop the release before it is announced.
        guard !releases || watchesAreQuiet() else {
            undo()
            _ = persistJournal()
            if let roll { shootBook.withdraw(to: roll) }
            return changed
        }
        objectWillChange.send()
        updateDockTile()
        if job.safeToWipe { notify(job: job) }
        return nil
    }

    /// Why a card cannot be logged as returned: only a release that still
    /// covers the connected card lets it go back to camera.
    func cardReturnRefusal(_ roll: DayRoll) -> String? {
        let job = jobs.first { $0.id == roll.jobID && $0.runID == roll.runID }
        guard let job, !job.restoredFromJournal, !job.destinationCheckPending,
              job.verdict == .safeToWipe, roll.releaseRecorded, isCurrentSourceVerdict(job) else {
            guard roll.releaseRecorded else { return "This card is not cleared for reuse. Keep it." }
            if job?.destinationCheckPending == true { return VerdictBadge.checkingLine }
            return "Can't log this return. This card's offload was verified, but Dumptruck can't confirm it anymore. Log returns while "
                + "the card and its drives are still connected. To reuse the card, offload it again."
        }
        return nil
    }

    /// Why the card and copies of an unfinished review cannot be checked now.
    func reviewRefusal(_ job: Job) -> String? {
        if let journalError { return journalError }
        if let error = shootBook.storageWarning { return error }
        guard job.onlyApprovalsPending, let plan = job.launchPlanSnapshot,
              jobs.contains(where: { $0 === job }) else {
            return "Only a fully verified card with pending approvals can be reviewed again."
        }
        guard shootBook.data.rolls.contains(where: { $0.runID == job.runID }) else {
            return "This roll was offloaded again. Review the newer offload."
        }
        guard !jobs.contains(where: { $0.isRunning && $0.sourcePath == job.sourcePath }) else {
            return "This card is being offloaded. Review the new offload when it finishes."
        }
        // The newest offload of a card decides about it, under its own rules.
        if let newer = jobs.first(where: { other in
            // A queued job that never started copied nothing.
            guard other !== job, other.startedDate != nil, other.createdDate > job.createdDate,
                  let its = other.launchPlanSnapshot, its.shoot?.parentRun == nil,
                  its.sourceVolumeUUID == plan.sourceVolumeUUID else { return false }
            // A run that was cut off never reported its scope. Its source does.
            let whole = other.transferScope.map { $0 == .wholeCard }
                ?? ((other.sourcePath as NSString).deletingLastPathComponent == "/Volumes")
            return other.sourcePath == job.sourcePath || (plan.sourceVolumeUUID != nil && whole)
        }) {
            return "This card was offloaded again as \(newer.label). Review that offload."
        }
        guard Self.fileID(job.sourcePath) != nil else {
            return "Connect the original card, \(volumeRelativePath(job.sourcePath))."
        }
        guard let card = plan.sourceVolumeUUID else {
            return "This card has no volume ID, so Dumptruck cannot identify it. Offload it again."
        }
        guard Self.volumeUUID(job.sourcePath) == card else {
            return "This is a different card with the same name. Connect the original card."
        }
        guard plan.rawRoots.count == plan.rootVolumeUUIDs.count,
              plan.rawRoots.count == plan.rootFileIDs.count else {
            return "The original drives were not recorded. Offload the card again."
        }
        for (root, uuid) in zip(plan.rawRoots, plan.rootVolumeUUIDs) {
            guard Self.fileID(root) != nil else { return "Connect the drive \(volumeRelativePath(root))." }
            guard Self.volumeUUID(root) == uuid else {
                return "\(volumeRelativePath(root)) is not the drive used for this offload. Connect the original drive."
            }
            // Network shares have no volume ID. The check still reads every file on them.
            let local = try? URL(fileURLWithPath: root).resourceValues(forKeys: [.volumeIsLocalKey]).volumeIsLocal
            guard uuid != nil || local == false else {
                return "\(volumeRelativePath(root)) has no volume ID, so Dumptruck cannot identify it. Offload the card again."
            }
        }
        return nil
    }

    /// The offload whose card can be read again now, or why it cannot.
    func cardForReread(_ run: String) -> Result<Job, PlanError> {
        guard let job = jobs.first(where: { $0.runID == UUID(uuidString: run) }),
              let plan = job.launchPlanSnapshot else {
            return .failure(PlanError(message: "This offload is no longer in job history, so Dumptruck cannot tell which card it came from."))
        }
        guard !job.isRunning else { return .failure(PlanError(message: "Wait for the offload to finish.")) }
        guard Self.fileID(job.sourcePath) != nil else {
            return .failure(PlanError(message: "Connect the original card, \(volumeRelativePath(job.sourcePath))."))
        }
        guard let card = plan.sourceVolumeUUID else {
            return .failure(PlanError(message: "This card has no volume ID, so Dumptruck cannot identify it."))
        }
        guard Self.volumeUUID(job.sourcePath) == card else {
            return .failure(PlanError(message: "This is a different card with the same name. Connect the original card."))
        }
        return .success(job)
    }

    /// The card gave other data than the copies hold, twice. Damaged frames
    /// alone never change clearance. A copy that does not match its card does,
    /// in every offload of this card that recorded the same data.
    func recordReadError(_ clip: String, runID: UUID, card: UUID) {
        let volume = jobs.first { $0.runID == card }?.launchPlanSnapshot?.sourceVolumeUUID
        for job in jobs where job.runID == runID && job.phase == .done && job.fullyVerified
            && (runID == card || job.launchPlanSnapshot?.sourceVolumeUUID == volume) {
            withdrawDestinationAuthority(job, reason: Job.readErrorPrefix + "\(clip) when reread")
        }
    }

    /// Watches the card from before the first read of a review check.
    func watchCardForReview(_ path: String) -> SourceMutationMonitor? {
        SourceMutationMonitor(path: path, filter: .sourceJunk(root: path)) { [weak self] in
            // Does nothing until resumeReview registers this watch.
            Task { @MainActor [weak self] in self?.retireBatchSourceAuthority(for: path) }
        }
    }

    /// Puts a review back in progress after `dumptruck.review` read the card
    /// and every copy again. The new evidence replaces the old in full, and
    /// both sides stay watched from before those reads until sign-off.
    /// Returns the reason when the review cannot resume.
    func resumeReview(_ old: Job, proof: ReviewProof, watch: SourceMutationMonitor) -> String? {
        let path = old.sourcePath
        let changed = "The card changed during the check. Check it again."
        if let reason = reviewRefusal(old) { watch.stop(); return reason }
        guard var plan = old.launchPlanSnapshot, let index = jobs.firstIndex(where: { $0 === old }),
              proof.hashes.count == old.filesTotal, proof.bytes == old.bytesTotal,
              verdictLaneRoots(old).allSatisfy({ proof.identities[$0]?.count == old.filesTotal }) else {
            watch.stop()
            return "The check did not cover every file. Offload the card again."
        }
        let session: UUID
        if sourcePath == path {
            // The staged card has its own watch. One that already saw a
            // change cannot vouch for the card, so stage the card again first.
            sourceMutationMonitor?.flush()
            if sourceMutationMonitor?.isReady != true { rereadStagedSource() }
            watch.flush()
            let unchanged = watch.isReady
            guard sourcePath == path, sourceMutationMonitor?.isReady == true,
                  let staged = sourceAssignmentID, unchanged else { watch.stop(); return changed }
            watch.stop()
            session = staged
        } else {
            watch.flush()
            guard watch.isReady else { watch.stop(); return changed }
            batchAuthorityMonitors[path]?.stop()
            session = UUID()
            batchSourceSessions[path] = session
            batchAuthorityMonitors[path] = watch
        }
        // Device numbers can change when a drive is connected again. The
        // volume IDs were checked above and the files were just read.
        plan.sourceFileID = Self.fileID(path)
        plan.rootFileIDs = plan.rawRoots.map(Self.fileID)
        let job = restoreJob(JobJournalRecord(job: old, plan: plan), interrupted: false, session: session)
        job.recheckedAt = Date()
        job.cardListing = proof.card
        job.verifiedFileHashes = proof.hashes
        job.savedAsPaths = proof.savedAs
        job.verifiedFileIdentities = proof.identities
        Self.carryCustodyFailures(into: job, from: jobs)
        let accepted = Self.apply(event: proof.attestation, to: job)
        let signed = Set(job.approvals.map(\.kind.blocker))
        job.wipeBlockers.removeAll { signed.contains($0) }
        guard accepted, job.awaitingApproval else {
            retireBatchSourceAuthority(for: path)
            return "The check did not confirm this card. Keep it and offload it again."
        }
        jobs[index] = job
        guard persistJournal() else {
            jobs[index] = old
            retireBatchSourceAuthority(for: path)
            return journalError ?? "Job history unavailable"
        }
        stopDestinationMonitoring(forSource: path)
        armDestinationAuthority(for: job)
        job.verifiedFileHashes.removeAll()
        job.savedAsPaths.removeAll()
        job.verifiedFileIdentities.removeAll()
        // The watch starts on whatever folder is there now. It has to be the
        // one that was read, on the drive that was counted.
        if let moved = verdictLaneRoots(job).first(where: { ReviewProof.folderID($0) != proof.folders[$0] }) {
            withdrawDestinationAuthority(job, reason: "destination \(volumeRelativePath(moved)) "
                                         + "was replaced after it was checked", root: moved)
        }
        shootBook.record(job)
        if job.destinationAuthorityWithdrawn == nil,
           let roll = shootBook.data.rolls.first(where: { $0.runID == job.runID }) {
            shootBook.editRoll(roll.id) {
                $0.log.append(.init(text: "Card and copies read again. Every file matched."))
            }
        }
        objectWillChange.send()
        updateDockTile()
        return job.destinationAuthorityWithdrawn
    }
}

extension AppModel {
    /// What the destinations rail and `dumptruck-ctl` both say about the
    /// staged destinations. Warnings only: Start stays open.
    var destinationWarnings: [String] {
        var out: [String] = []
        if !sameDriveDestinationPaths.isEmpty {
            out.append("Folders on the same volume can’t count as separate backups.")
        }
        let readOnly = readOnlyDestinationPaths
        if !readOnly.isEmpty {
            out.append("\(readOnly.map(endpointDisplayName).joined(separator: ", ")) "
                + (readOnly.count == 1 ? "is" : "are")
                + " read-only, so the copy will fail there. macOS can't write to NTFS or locked drives.")
        }
        return out
    }
}
