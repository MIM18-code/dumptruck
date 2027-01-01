import Foundation
import SwiftUI

/// Frozen on a launch plan. Changing tomorrow's policy cannot release a
/// previous job, or relax the requirements of a job waiting in the queue.
struct ClearanceRules: Codable, Hashable {
    var copies = 2
    var requireQC = false
    var requireEditorial = false

    var approvals: [ApprovalKind] {
        ApprovalKind.allCases.filter { $0 == .qc ? requireQC : requireEditorial }
    }

    var summary: String {
        (["\(copies) independent copies required"] + approvals.map(\.title)).joined(separator: " + ")
    }
}

enum ApprovalKind: String, Codable, CaseIterable, Hashable {
    case qc, editorial

    var title: String { self == .qc ? "Picture and sound QC" : "Editorial sign-off" }
    var blocker: String { "Pending approval: " + (self == .qc ? "picture and sound QC" : "editorial sign-off") }
}

struct CardApproval: Codable, Hashable {
    let kind: ApprovalKind
    let reviewer: String
    let recordedBy: String
    let timestamp: Date
    let runID: UUID
}

struct ShootContext: Codable, Hashable {
    var project: String
    var day: String
    var rules: ClearanceRules
    // Set only on a secondary copy. It is never a new camera roll.
    var parentRun: UUID? = nil
    var rulesUnavailable: Bool? = nil

    static func dateKey(_ date: Date = Date()) -> String {
        let calendar = Calendar(identifier: .gregorian)
        let c = calendar.dateComponents(in: .current, from: date)
        return String(format: "%04d-%02d-%02d", c.year!, c.month!, c.day!)
    }

    var valid: Bool {
        [2, 3].contains(rules.copies) && project.utf8.count <= 512
            && !project.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
            && day.range(of: #"^\d{4}-\d{2}-\d{2}$"#, options: .regularExpression) != nil
    }

    var arguments: [String] {
        var args = ["--min-copies", String(rules.copies), "--project=\(project)", "--shoot-day=\(day)"]
        if rules.requireQC { args.append("--hold-for-qc") }
        if rules.requireEditorial { args.append("--hold-for-editorial") }
        if let parentRun { args.append("--secondary-of=\(parentRun.uuidString)") }
        return args
    }
}

/// Who the log names for a change made with `dumptruck-ctl`.
func commandLineOperator() -> String { NSFullUserName() + " (command line)" }

struct CardLogEntry: Codable, Hashable {
    var at = Date()
    var by = NSFullUserName()
    let text: String
}

enum TransferScope: String, Codable {
    case wholeCard = "whole_volume", folder, picks = "picked_files"

    var title: String {
        switch self {
        case .wholeCard: "Whole card"
        case .folder: "Folder only"
        case .picks: "Selected files"
        }
    }
}

struct DayRoll: Identifiable, Codable, Hashable {
    enum Stage: String, Codable, CaseIterable {
        case expected = "Expected", received = "Received", copying = "Copying"
        case verified = "Verified", attention = "Check copy"
        case handedOff = "Handed off", returned = "Returned"
    }

    var id = UUID()
    var project: String
    var day: String
    var department: String
    var label: String
    var stage: Stage = .expected
    var releaseRecorded = false
    var jobID: UUID?
    var runID: UUID?
    var scope: TransferScope?
    var sourcePath: String?
    var volumeIDs: [String: String]?
    var archiveSources: [String: ArchiveReading]?
    var bytes: Int64 = 0
    var copies = 0
    var destinations: [String] = []
    var approvals: [CardApproval] = []
    var rules: ClearanceRules?
    var log: [CardLogEntry] = []
    var notes = ""

    func matches(_ context: ShootContext, label: String) -> Bool {
        project == context.project && day == context.day
            && self.label.caseInsensitiveCompare(label) == .orderedSame
    }
    var missing: Bool { stage == .expected }
    var needsAttention: Bool { missing || stage == .attention || (hasCopy && !wholeCardVerified) }
    var isDelivered: Bool { stage == .handedOff || stage == .returned }
    var hasCopy: Bool { stage == .verified || isDelivered }
    var wholeCardVerified: Bool { hasCopy && scope == .wholeCard }
    var status: String {
        if hasCopy && !wholeCardVerified {
            let label = scope?.title ?? "Unknown scope"
            return isDelivered ? "\(stage.rawValue), \(label)" : label
        }
        return stage.rawValue
    }
    var copyFolders: [String] {
        destinations.map { ($0 as NSString).appendingPathComponent(label) }
    }
    /// Use the rules saved for this transfer, even after it leaves Job History.
    var pendingApprovals: [ApprovalKind] {
        guard wholeCardVerified, let rules, let runID else { return [] }
        return rules.approvals.filter { kind in
            !approvals.contains { $0.kind == kind && $0.runID == runID }
        }
    }
    var approvalSummary: String {
        approvals.map { "\($0.kind.title) by \($0.reviewer) at \($0.timestamp.ISO8601Format())" }
            .joined(separator: ", ")
    }
}

struct ProjectSettings: Codable, Hashable {
    static let frameRates = [23.976, 24, 25, 29.97, 30, 47.952, 48, 50, 59.94, 60, 120]
    var rules = ClearanceRules()
    var dayOverride: String?
    var expectedFPS: Double?
    var secondary: BackupLocation?
}

struct BackupLocation: Codable, Equatable, Hashable {
    var path: String
    var volumeUUID: String?
    var fileID: String

    @MainActor
    init?(path: String) {
        guard let fileID = AppModel.fileID(path),
              URL(fileURLWithPath: path).resolvingSymlinksInPath().path == path else { return nil }
        self.path = path
        self.fileID = fileID
        self.volumeUUID = AppModel.volumeUUID(path)
    }

    /// A similarly named drive is never a substitute. After a remount the
    /// device number can change. Require the same UUID and folder inode.
    @MainActor
    var connected: Bool {
        guard let now = AppModel.fileID(path),
              URL(fileURLWithPath: path).resolvingSymlinksInPath().path == path else { return false }
        if let volumeUUID {
            return AppModel.volumeUUID(path) == volumeUUID
                && now.split(separator: ":").last == fileID.split(separator: ":").last
        }
        return now == fileID
    }
}

struct BackupRequest: Identifiable, Codable, Hashable {
    enum State: String, Codable {
        case waiting = "Waiting", running = "Copying", failed = "Needs attention"
        case done = "Verified", cancelled = "Cancelled"
    }
    var id = UUID()
    var context: ShootContext
    var label: String
    var source: BackupLocation
    var sourceChoice: BackupSource.Choice?
    var concurrent: Bool?
    var destination: BackupLocation
    var scope: TransferScope?
    var jobID: UUID?
    var state: State = .waiting
    var message = ""
    var created = Date()
}

/// A roll's unit or a clip's flag can change independently of the notes.
/// Keep unfinished edits in memory while browsing, never in the saved log.
struct NoteDraft<Option: Equatable> {
    var notes: String
    var option: Option
    private var savedNotes: String
    private var savedOption: Option
    private var notesChangedElsewhere = false
    private var optionChangedElsewhere = false

    init(_ notes: String, _ option: Option) {
        self.notes = notes
        self.option = option
        savedNotes = notes
        savedOption = option
    }

    var changed: Bool { notes != savedNotes || option != savedOption }

    var conflict: Bool {
        (notesChangedElsewhere && notes != savedNotes) || (optionChangedElsewhere && option != savedOption)
    }

    mutating func update(_ text: String, _ value: Option) {
        // Adopt an external save only in a field the operator left alone.
        if text != savedNotes {
            if notes == savedNotes { notes = text }
            notesChangedElsewhere = notes != text
            savedNotes = text
        }
        if value != savedOption {
            if option == savedOption { option = value }
            optionChangedElsewhere = option != value
            savedOption = value
        }
    }
}

/// A durable roll call and operator log, independent of the bounded list
/// of recent transfer jobs. No entries here can grant clearance on their own.
@MainActor
final class ShootBook: ObservableObject {
    enum Section: String, CaseIterable, Identifiable {
        case rolls = "Roll call", clips = "Clips", verify = "Verify and repair"
        case backups = "Backup queue", rules = "Project settings"
        var id: Self { self }
        var icon: String {
            switch self {
            case .rolls: "list.clipboard"
            case .clips: "film.stack"
            case .verify: "checkmark.shield"
            case .backups: "externaldrive"
            case .rules: "slider.horizontal.3"
            }
        }
    }
    @Published var section: Section = .rolls
    @Published var selectedRoll: UUID?
    @Published var clipRun: UUID?
    @Published var verifyPath: String?
    let audit = DriveAudit()
    let library = ClipLibrary()
    var drafts: [UUID: NoteDraft<String>] = [:]
    let review = ReviewResume()
    struct Ledger: Codable {
        var version = 1
        var profiles: [String: ProjectSettings] = [:]
        var rolls: [DayRoll] = []
        var backups: [BackupRequest] = []
    }

    let url: URL
    @Published private(set) var data = Ledger()
    @Published private(set) var error: String?
    private var unreadable = false

    var storageWarning: String? {
        guard let error else { return nil }
        let advice = unreadable ? "Restore the Shoot Day file and reopen Dumptruck."
                                : "Retry the change in Shoot Day."
        return "\(error) \(advice) New offloads can copy, but can’t release a card."
    }

    init(url: URL) {
        self.url = url
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        do {
            let stored = try JSONDecoder().decode(Ledger.self, from: Data(contentsOf: url))
            guard stored.version == 1,
                  stored.profiles.values.allSatisfy({ [2, 3].contains($0.rules.copies) }),
                  Set(stored.backups.map(\.id)).count == stored.backups.count,
                  Set(stored.rolls.map(\.id)).count == stored.rolls.count else {
                throw CocoaError(.fileReadCorruptFile)
            }
            data = stored
        } catch {
            self.error = "Couldn’t load Shoot Day. Saved rules and records were left untouched. \(error.localizedDescription)"
            unreadable = true
        }
    }

    func settings(_ project: String) -> ProjectSettings { data.profiles[project] ?? ProjectSettings() }

    func context(project: String, at date: Date = Date()) -> ShootContext {
        let profile = settings(project)
        if error != nil {
            return ShootContext(project: project, day: profile.dayOverride ?? ShootContext.dateKey(date),
                                rules: ClearanceRules(copies: 3, requireQC: true, requireEditorial: true),
                                rulesUnavailable: true)
        }
        return ShootContext(project: project, day: profile.dayOverride ?? ShootContext.dateKey(date),
                            rules: profile.rules)
    }

    @discardableResult
    func save(_ edit: (inout Ledger) -> Void) -> Bool {
        guard !unreadable else { return false }
        var next = data
        edit(&next)
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            try JSONEncoder().encode(next).write(to: url, options: .atomic)
            data = next
            error = nil
            return true
        } catch {
            self.error = "Shoot Day changes could not be saved. \(error.localizedDescription)"
            return false
        }
    }

    func update(_ project: String, _ edit: (inout ProjectSettings) -> Void) {
        save { edit(&$0.profiles[project, default: ProjectSettings()]) }
    }

    static let noNewLabels = "Enter at least one roll label that isn’t already listed for this day."

    static func labelRefusal(_ names: String) -> String? {
        names.contains("/") || names.contains("\\")
            ? "Roll labels can’t contain / or \\. Separate rolls with commas or new lines." : nil
    }

    @discardableResult
    func expect(_ names: String, department: String, context: ShootContext) -> Int {
        var rows: [DayRoll] = []
        for name in names.components(separatedBy: CharacterSet(charactersIn: ",\n")) {
            let value = name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !value.isEmpty, value.utf8.count <= 255,
                  !value.contains("/"), !value.contains("\\"),
                  !data.rolls.contains(where: { $0.matches(context, label: value) }),
                  !rows.contains(where: { $0.matches(context, label: value) }) else { continue }
            rows.append(DayRoll(project: context.project, day: context.day, department: department,
                                label: value, log: [.init(text: "Added to the roll call")]))
        }
        guard !rows.isEmpty, save({ $0.rolls += rows }) else { return 0 }
        return rows.count
    }

    func isIssue(_ roll: DayRoll) -> Bool { roll.needsAttention || !unfinishedBackups(roll).isEmpty }

    enum RollFilter { case all, issues, approvals }

    func filtered(_ rows: [DayRoll], by filter: RollFilter) -> [DayRoll] {
        switch filter {
        case .all: return rows
        case .issues: return rows.filter(isIssue)
        case .approvals: return rows.filter { !$0.pendingApprovals.isEmpty }
        }
    }

    @discardableResult
    func editRoll(_ id: UUID, _ change: (inout DayRoll) -> Void) -> Bool {
        save { book in
            if let index = book.rolls.firstIndex(where: { $0.id == id }) { change(&book.rolls[index]) }
        }
    }

    /// Puts a roll back as it was before a sign-off that was withdrawn, or
    /// withdraws its release over damage found later. When that cannot be saved, the app still stops showing the release, and the
    /// next save writes it.
    func withdraw(to roll: DayRoll) {
        guard !editRoll(roll.id, { $0 = roll }),
              let index = data.rolls.firstIndex(where: { $0.id == roll.id }) else { return }
        data.rolls[index] = roll
    }

    /// False when the roll's record could not be saved.
    @discardableResult
    func record(_ job: Job) -> Bool {
        guard let context = job.launchPlanSnapshot?.shoot, context.parentRun == nil else { return true }
        let stage: DayRoll.Stage = job.isRunning ? .copying
            : job.phase == .done && job.fullyVerified && !job.verifiedNeedsAttention
                && !job.safeWithdrawnByCopyChange ? .verified : .attention
        let previous = data.rolls.first { $0.matches(context, label: job.label) }
        // A later drive audit can settle an older job after a newer retry.
        // Keep the active record bound to the newest transfer.
        if let previous, previous.runID != job.runID,
           previous.log.last.map({ $0.at > job.createdDate }) == true,
           previous.runID != nil, !job.isRunning { return true }
        let released = job.verdict == .safeToWipe && !job.safeWithdrawnByCopyChange && !job.hasCustodyFailure
        if let previous, previous.runID == job.runID, previous.approvals == job.approvals,
           previous.releaseRecorded == released,
           job.archiveSources == nil || previous.archiveSources == job.archiveSources,
           previous.stage == stage || (previous.isDelivered && stage == .verified) { return true }
        var row = previous ?? DayRoll(project: context.project, day: context.day,
                                      department: "Unassigned", label: job.label)
        let retainDelivery = row.isDelivered && stage == .verified && row.runID == job.runID
        row.jobID = job.id
        if row.runID != job.runID || job.archiveSources != nil {
            row.archiveSources = job.archiveSources
        }
        row.runID = job.runID
        row.sourcePath = job.sourcePath
        row.scope = job.transferScope
        if let plan = job.launchPlanSnapshot {
            var volumes: [String: String] = [:]
            for (destination, id) in zip(job.destinations, plan.rootVolumeUUIDs) {
                let root = URL(fileURLWithPath: destination).appendingPathComponent(job.label)
                volumes[root.standardizedFileURL.path] = id
            }
            row.volumeIDs = volumes.isEmpty ? nil : volumes
        }
        row.rules = context.rules
        row.approvals = job.approvals
        row.copies = job.physicalDevices
        row.releaseRecorded = released
        row.bytes = job.bytesTotal
        row.destinations = job.destinations
        if !retainDelivery { row.stage = stage }
        if previous?.runID == job.runID, previous?.approvals != job.approvals,
           let approval = job.approvals.last {
            row.log.append(.init(by: approval.recordedBy, text: "\(approval.kind.title) approved by \(approval.reviewer)"))
        } else {
            row.log.append(.init(text: "\(stage.rawValue) · \(job.runID.uuidString.prefix(8))"))
        }
        return save { book in
            if let i = book.rolls.firstIndex(where: { $0.id == row.id }) { book.rolls[i] = row }
            else { book.rolls.append(row) }
        }
    }

    /// The roll actions in Shoot Day. Each returns why it was refused.
    func markReceived(_ id: UUID, by: String = NSFullUserName()) -> String? {
        advance(id, from: [.expected], to: .received, "Received on set", by: by,
                refusal: "Only an expected roll can be marked received.")
    }

    func removeExpected(_ id: UUID) -> String? {
        guard data.rolls.contains(where: { $0.id == id && $0.stage == .expected }) else {
            return "Only an expected roll can be removed from the list."
        }
        return save { $0.rolls.removeAll { $0.id == id && $0.stage == .expected } } ? nil : storageWarning
    }

    func handOff(_ id: UUID, to recipient: String, by: String = NSFullUserName()) -> String? {
        guard let name = Self.personName(recipient) else { return "Enter the name of the recipient." }
        let scope = data.rolls.first { $0.id == id }?.scope?.title ?? "Copy"
        return advance(id, from: [.verified], to: .handedOff, "\(scope) handed off to \(name)", by: by,
                       refusal: "Only a verified roll can be handed off.")
    }

    /// `AppModel.cardReturnRefusal` decides whether the card may go back.
    func returnCard(_ id: UUID, to recipient: String, by: String = NSFullUserName()) -> String? {
        guard let name = Self.personName(recipient) else { return "Enter the name of the recipient." }
        return advance(id, from: [.verified, .handedOff], to: .returned, "Card returned to \(name)", by: by,
                       refusal: "Only a verified or handed off roll can be returned.")
    }

    /// What is nil keeps its saved value.
    func saveDetails(_ id: UUID, department: String?, notes: String?, by: String = NSFullUserName()) -> String? {
        guard department?.isEmpty != true else { return "Enter the unit." }
        guard let roll = data.rolls.first(where: { $0.id == id }),
              (department ?? roll.department, notes ?? roll.notes) != (roll.department, roll.notes) else {
            return "Nothing changed. Set a new unit or notes to save."
        }
        return editRoll(id) {
            if let department { $0.department = department }
            if let notes { $0.notes = notes }
            $0.log.append(.init(by: by, text: "Updated roll details"))
        } ? nil : storageWarning
    }

    private static func personName(_ text: String) -> String? {
        let name = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty || name.rangeOfCharacter(from: .controlCharacters) != nil ? nil : name
    }

    private func advance(_ id: UUID, from stages: [DayRoll.Stage], to stage: DayRoll.Stage,
                         _ text: String, by: String, refusal: String) -> String? {
        guard let roll = data.rolls.first(where: { $0.id == id }), stages.contains(roll.stage) else { return refusal }
        return editRoll(id) {
            $0.stage = stage
            $0.log.append(.init(by: by, text: text))
        } ? nil : storageWarning
    }

    func showRoll(_ job: Job) {
        selectedRoll = data.rolls.first(where: { $0.runID == job.runID })?.id
        section = .rolls
    }

    func showClips(_ roll: DayRoll) {
        library.query = ""
        library.filter = .all
        clipRun = roll.runID
        section = .clips
    }

    func csv(_ rows: [DayRoll]) -> String {
        let header = ["Project", "Shoot day", "Department", "Roll", "Status", "Scope", "Transfer ID",
                      "Independent drives", "Bytes", "Destinations", "Verified secondary backups",
                      "Unfinished archive copies",
                      "Release rules", "Approvals", "Notes", "Log", "Pending approvals"]
        let archives = Dictionary(grouping: data.backups.filter { $0.state == .done },
                                  by: { $0.context.parentRun })
        let body = rows.map { row -> [String] in
            let log = row.log.map { "\($0.at.ISO8601Format()) \($0.by) \($0.text)" }.joined(separator: "\n")
            let copies = archives[row.runID, default: []].map(\.roll).joined(separator: "\n")
            let unfinished = unfinishedBackups(row).map { item in
                "\(item.state.rawValue): \(item.roll)" + (item.state == .failed ? " (\(item.message))" : "")
            }.joined(separator: "\n")
            return [row.project, row.day, row.department, row.label, row.stage.rawValue, row.scope?.title ?? "",
                    row.runID?.uuidString ?? "", String(row.copies), String(row.bytes),
                    row.copyFolders.joined(separator: "\n"), copies, unfinished, row.rules?.summary ?? "",
                    row.approvalSummary, row.notes, log, row.pendingApprovals.map(\.title).joined(separator: ", ")]
        }
        return "\u{feff}" + ([header] + body).map { fields in
            fields.map { HistoryExport.escapeCSVField($0, maxLength: 32000) }.joined(separator: ",")
        }.joined(separator: "\r\n") + "\r\n"
    }
}
