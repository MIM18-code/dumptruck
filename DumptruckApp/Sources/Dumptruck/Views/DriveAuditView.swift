import AppKit
import SwiftUI

struct AuditRow: Identifiable {
    let path: String
    let summary: ExistingVerificationSummary
    let confirmation: String?
    var repairUnavailable: String?
    var id: String { path }

    /// A failed repair uses up its confirmation. The next one needs a new check.
    var repairNeedsNewCheck: Bool {
        summary.chainProblemsCount + summary.unverifiableCount + summary.newCount == 0
    }
    var nextStep: String {
        repairNeedsNewCheck ? "Check this roll again, then repair it from another copy."
            : "Fix any checksum list errors, unreadable paths or extra files, then run the check again."
    }

    static let repairAdvice = """
        Dumptruck checks each replacement against the original checksums and moves displaced files to a recovery folder. \
        If it can’t read the backup record or a replacement fails, it may check that whole backup roll and withdraw clearance. \
        If you stop early, check the whole roll before using it.
        """

    var details: [String] {
        let groups = [("Checksum mismatch", summary.failedCount, summary.failed),
                      ("Missing", summary.missingCount, summary.missing),
                      ("Unrecorded", summary.newCount, summary.new),
                      ("Unreadable", summary.unverifiableCount, summary.unverifiable),
                      ("Checksum list", summary.chainProblemsCount, summary.chainProblems)]
        let issues = groups.flatMap { label, count, paths in
            paths.map { "\(label): \($0)" } + (count > paths.count ? ["\(label): \(count - paths.count) more"] : [])
        }
        if let repairUnavailable { return [repairUnavailable] + issues }
        return issues
    }
}

@MainActor
final class DriveAudit: ObservableObject {
    let task = ProductionTask()
    @Published var folder: String?
    @Published var rows: [AuditRow] = []
    @Published var problems: [String] = []
    @Published var result: String?
    @Published var recovery: String?
    @Published var repairing = false
    /// Whether the last finished check or repair left nothing to look at.
    @Published private(set) var clean = false

    func select(_ path: String) {
        guard !task.running else { return }
        folder = path
        rows = []
        result = nil
        recovery = nil
        clean = false
        task.reset()
        problems = []
    }

    func run(_ model: AppModel, repair: AuditRow? = nil, donor: String? = nil) {
        guard let folder, !task.running else { return }
        let arguments: [String], media: [String]
        if let repair, let donor, let token = repair.confirmation {
            arguments = ["repair", repair.path, donor, "--confirmed", token]
            media = [repair.path, donor]
            repairing = true
        } else {
            arguments = ["audit", folder]
            media = [folder]
            select(folder)
            var isFolder: ObjCBool = false
            guard FileManager.default.fileExists(atPath: folder, isDirectory: &isFolder), isFolder.boolValue else {
                task.error = "Dumptruck can’t find this folder. Reconnect its drive and click Run Check, or choose the folder again."
                return
            }
        }
        result = nil
        recovery = nil
        clean = false
        var complete = false
        task.start(model, module: "maintenance", arguments: arguments, media: media, consume: { [self] data in
            let invalid = ProductionError("The drive check returned incomplete results. Run it again.")
            guard !complete, let item = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let event = item["event"] as? String else { throw invalid }
            let path = item["path"] as? String ?? ""
            switch event {
            case "progress":
                guard let index = item["index"] as? Int, let total = item["total"] as? Int else { throw invalid }
                task.detail = "\(index) of \(total) · \(path)"
                if let done = item["done"] as? Int, let bytes = item["bytes"] as? Int, bytes > 0 {
                    task.detail += " · \(Int(min(1, Double(done) / Double(bytes)) * 100))%"
                }
            case "roll":
                guard let summary = item["summary"] as? [String: Any],
                      path.hasPrefix("/"), media.contains(where: { path == $0 || path.hasPrefix($0 + "/") })
                else { throw invalid }
                let evidence = try ExistingVerificationProtocolParser.parseLine(
                    JSONSerialization.data(withJSONObject: summary))
                guard !evidence.isClean || evidence.hasVerifiedReads else {
                    throw ProductionError("Dumptruck could not confirm a direct read of \(path). "
                                          + "Keep the card and check the drive again.")
                }
                let reason = item["repair_unavailable"] as? String
                let row = AuditRow(path: path, summary: evidence,
                                   confirmation: reason == nil ? item["confirmation"] as? String : nil,
                                   repairUnavailable: reason)
                model.recordLaterVerification(folder: path, summary: evidence)
                if let i = rows.firstIndex(where: { $0.path == path }) { rows[i] = row }
                else { rows.append(row) }
            case "recovery":
                recovery = path
            case "complete":
                guard let failed = item["failed"] as? Int, let total = item["total"] as? Int else { throw invalid }
                if let repaired = item["repaired"] as? Int, let repair {
                    guard repaired > 0, rows.first(where: { $0.path == repair.path })?.summary.isClean == true
                    else { throw invalid }
                    let unit = repaired == 1 ? "file" : "files"
                    clean = true
                    result = "Restored \(repaired) \(unit) and verified the roll. Check the drive again before handoff."
                } else {
                    guard total == rows.count, failed == rows.filter({ !$0.summary.isClean }).count,
                          let issues = item["problems"] as? [String], let skipped = item["skipped"] as? Int
                    else { throw invalid }
                    problems = issues
                    if skipped > issues.count {
                        let remaining = skipped - issues.count
                        problems.append("\(remaining) more \(remaining == 1 ? "folder needs" : "folders need") review.")
                    }
                    clean = total > 0 && failed == 0 && skipped == 0
                    let unit = total == 1 ? "roll" : "rolls"
                    // With nothing found, the one skip is the folder itself.
                    result = total == 0
                        ? "No rolls with saved checksums found." + (skipped > 1 ? " Scan incomplete." : "")
                        : "\(total - failed) of \(total) \(unit) verified" + (skipped > 0 ? ". Scan incomplete." : "")
                }
                complete = true
            default: throw invalid
            }
        }, finished: { [self] succeeded in
            repairing = false
            if !succeeded { (result, clean) = (nil, false) }
            else if !complete { task.error = "The drive check ended without a result. Check the drive again." }
        })
    }
}

struct DriveAuditView: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject var book: ShootBook
    @ObservedObject private var audit: DriveAudit
    @ObservedObject private var task: ProductionTask
    @State private var selection: String?
    @State private var pending: AuditRow?
    @State private var donor: String?
    /// The copy asked for while another check was running.
    @State private var skipped: String?

    init(book: ShootBook) {
        self.book = book
        audit = book.audit
        task = book.audit.task
    }

    private var selected: AuditRow? { audit.rows.first { $0.path == selection } }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Check every verified roll on a drive or in a project folder against its saved checksums. A later check can put a card on hold. It never clears a card for reuse.")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("Choose Folder or Drive…") {
                    if let path = selectProductionFolder("Choose a roll, project or drive", prompt: "Choose") {
                        audit.select(path)
                    }
                }.disabled(task.running)
                Text(audit.folder ?? "No folder selected").lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                Spacer()
                if task.running {
                    ProgressView().controlSize(.small)
                    Button(task.stopping ? "Stopping…" : "Stop") { task.stop() }.disabled(task.stopping)
                } else {
                    Button("Run Check") { audit.run(model) }
                        .disabled(audit.folder == nil).buttonStyle(.borderedProminent)
                }
            }
            if task.running {
                Text(task.detail.isEmpty ? "Reading saved checksums…" : task.detail)
                    .lineLimit(1).truncationMode(.middle).monospacedDigit()
                if let skipped {
                    Text("Another check is running. When it finishes, open \(skipped) again to check it.")
                        .foregroundStyle(Semantics.warningText)
                }
            }
            if let status = audit.result { Text(status).typeFont(.headline) }
            if let error = task.error { Text(error).foregroundStyle(Semantics.dangerText).textSelection(.enabled) }
            if !audit.problems.isEmpty {
                ScrollView { Text(audit.problems.joined(separator: "\n")).textSelection(.enabled) }
                    .frame(maxHeight: 60).foregroundStyle(Semantics.dangerText)
            }
            HSplitView {
                List(audit.rows, selection: $selection) { row in
                    HStack {
                        Image(systemName: row.summary.isClean ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                            .foregroundStyle(row.summary.isClean ? Semantics.successText : Semantics.dangerText)
                        VStack(alignment: .leading, spacing: 4) {
                            Text((row.path as NSString).lastPathComponent).typeFont(.headline)
                            Text(row.path).lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
                            Text(row.summary.issueCount == 0
                                 ? "\(row.summary.passed) matched"
                                 : "\(row.summary.passed) matched, \(row.summary.issueCount) \(row.summary.issueCount == 1 ? "issue" : "issues")")
                                .typeFont(.caption)
                        }
                    }.tag(row.path).padding(.vertical, 4)
                }.frame(minWidth: 260)
                VStack(alignment: .leading, spacing: 10) {
                    if let row = selected {
                        Text(row.path).typeFont(.headline).textSelection(.enabled)
                        if row.summary.isClean {
                            Label("All recorded files match", systemImage: "checkmark.circle")
                        } else {
                            ScrollView {
                                Text(row.details.joined(separator: "\n"))
                                    .frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
                            }
                            if row.confirmation != nil {
                                Button("Repair from Another Copy…") {
                                    if let source = selectProductionFolder("Choose a good backup of this roll", prompt: "Use This Copy") {
                                        donor = source
                                        pending = row
                                    }
                                }.disabled(task.running)
                            } else if row.repairUnavailable == nil, !(row.repairNeedsNewCheck && task.running) {
                                Text(row.nextStep)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        if !row.summary.fNocache {
                            Text("Some reads may have come from macOS disk cache instead of the drive.")
                                .typeFont(.caption).foregroundStyle(Semantics.warningText)
                        }
                    } else {
                        if !audit.rows.isEmpty {
                            Text("Select a roll to see its checksum results.").foregroundStyle(.secondary)
                        } else if !task.running, audit.result == nil, task.error == nil {
                            Text("Choose a folder or drive, then click Run Check.").foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                }.padding(16).frame(minWidth: 280, maxWidth: .infinity, alignment: .leading)
            }.frame(maxHeight: .infinity).background(.background)
            if let path = audit.recovery {
                Button("Show Recovery Folder in Finder") {
                    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
                }.help(path)
            }
        }
        .padding(20)
        .onAppear { useSelectedPath() }
        .onChange(of: book.verifyPath) { _, _ in useSelectedPath() }
        .onChange(of: task.running) { _, running in if !running { skipped = nil } }
        .onChange(of: audit.rows.count) { _, _ in
            if selected == nil { selection = audit.rows.first?.path }
        }
        .alert(item: $pending) { row in
            let count = row.summary.failedCount + row.summary.missingCount
            return Alert(
                title: Text("Restore \(count) \(count == 1 ? "file" : "files")?"),
                message: Text("Target\n\(row.path)\n\nSource\n\(donor ?? "")\n\n\(AuditRow.repairAdvice)"),
                primaryButton: .default(Text("Verify and Repair")) { audit.run(model, repair: row, donor: donor) },
                secondaryButton: .cancel())
        }
    }

    private func useSelectedPath() {
        guard let path = book.verifyPath else { return }
        book.verifyPath = nil
        if !task.running { audit.select(path) }
        else if path != audit.folder { skipped = (path as NSString).lastPathComponent }
    }
}
