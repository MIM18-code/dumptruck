import Foundation

/// `dumptruck-ctl` for Shoot Day: sign-off, the roll call, project settings,
/// archive copies, clips and the checks that read media. Each command calls
/// what its button calls.
@MainActor
extension AppControl {
    static let shootDayCommands: [String: Handler] = [
        "approve": { await $0.approve($1, $2) },
        "review": { $0.review($1, $2) },
        "rolls": { $0.rolls($1, $2) },
        "roll": { $0.roll($1, $2) },
        "expect-rolls": { $0.expectRolls($1, $2) },
        "remove-expected": { $0.changeRoll($1, $2) { model, roll, _ in
            (model.shootBook.removeExpected(roll.id), "Removed \(roll.label) from the expected list.") } },
        "mark-received": { $0.changeRoll($1, $2) { model, roll, _ in
            (model.shootBook.markReceived(roll.id, by: commandLineOperator()), "Marked \(roll.label) received.") } },
        "hand-off": { $0.changeRoll($1, $2) { model, roll, request in
            let name = request["to"] as? String ?? ""
            return (model.shootBook.handOff(roll.id, to: name, by: commandLineOperator()),
                    "Logged the handoff of \(roll.label) to \(name).") } },
        "return-card": { $0.changeRoll($1, $2) { model, roll, request in
            let name = request["to"] as? String ?? ""
            return (model.cardReturnRefusal(roll)
                        ?? model.shootBook.returnCard(roll.id, to: name, by: commandLineOperator()),
                    "Logged the return of \(roll.label) to \(name).") } },
        "roll-details": { $0.changeRoll($1, $2) { model, roll, request in
            (model.shootBook.saveDetails(roll.id, department: request["unit"] as? String,
                                         notes: request["notes"] as? String,
                                         by: commandLineOperator()), "Saved the details of \(roll.label).") } },
        "project": { $0.project($1, $2) },
        "backups": { control, model, _ in control.ok("", ["backups": control.backups(model)]) },
        "backup-sources": { $0.backupSources($1, $2) },
        "add-backup": { $0.addBackup($1, $2) },
        "retry-backup": { $0.changeBackup($1, $2, cancel: false) },
        "cancel-backup": { $0.changeBackup($1, $2, cancel: true) },
        "check-backup-connections": { control, model, _ in control.checkBackupConnections(model) },
        "clips": { await $0.clips($1, $2) },
        "clip": { await $0.clip($1, $2) },
        "clip-note": { await $0.clipNote($1, $2) },
        "check-clips": { await $0.checkClips($1, $2) },
        "check-drive": { $0.checkDrive($1, $2) },
        "repair-roll": { $0.repairRoll($1, $2) },
        "verify-copy": { $0.verifyCopy($1, $2) },
        "task": { $0.task($1, $2) },
        "stop-task": { $0.stopTask($1, $2) },
    ]

    // MARK: - Sign-off

    private func approve(_ model: AppModel, _ request: [String: Any]) async -> [String: Any] {
        let job: Job
        switch resolveJob(model, request) {
        case .failure(let refusal): return refused(refusal.reason)
        case .success(let found): job = found
        }
        guard let kind = string(request, "kind").flatMap(ApprovalKind.init) else {
            return refused("Name the sign-off: qc or editorial.")
        }
        guard let reviewer = string(request, "reviewer") else {
            return refused("Enter the name of the person who approved this card.")
        }
        // The window offers the button only while a sign-off can be recorded.
        guard job.pendingApprovals.contains(kind) else {
            return refused("This approval isn’t pending.", ["job": self.job(model, job)])
        }
        if let reason = model.approvalRefusal(job) {
            let resume = !job.destinationCheckPending && model.reviewRefusal(job) == nil
                ? " Run dumptruck-ctl review to check the card and copies." : ""
            return refused(reason + resume, ["job": self.job(model, job)])
        }
        guard flag(request, "confirm") else {
            return refused("Record \(kind.title) for \(job.label), approved by \(reviewer)? Confirm that \(reviewer) "
                + "approved this card. The last sign-off can release this card and trigger auto-eject. "
                + "Pass confirm (dumptruck-ctl approve … --confirm) to record it.",
                ["needs": "confirm", "job": self.job(model, job)])
        }
        if let reason = await model.approve(kind, for: job, reviewer: reviewer, by: commandLineOperator()) {
            return refused(reason, ["job": self.job(model, job)])
        }
        let left = job.pendingApprovals.map(\.title)
        return ok("Recorded \(kind.title) for \(job.label), approved by \(reviewer)."
            + (left.isEmpty ? "" : " Still pending: \(left.joined(separator: ", "))."),
            ["job": self.job(model, job)])
    }

    private func review(_ model: AppModel, _ request: [String: Any]) -> [String: Any] {
        let job: Job
        switch resolveJob(model, request) {
        case .failure(let refusal): return refused(refusal.reason)
        case .success(let found): job = found
        }
        let review = model.shootBook.review
        guard !review.task.running else { return refused("Another card is being checked. Wait for it to finish.") }
        guard !job.destinationCheckPending else { return refused("Wait for the copy check to finish.") }
        if job.onlyApprovalsPending, model.approvalRefusal(job) == nil {
            return refused("\(job.label) is ready for sign-off. It needs no check.", ["job": self.job(model, job)])
        }
        review.start(job, model: model)
        if let reason = review.refusals[job.runID] { return refused(reason, ["job": self.job(model, job)]) }
        return started(model, "review", "Checking \(job.label) and every copy.")
    }

    // MARK: - Roll call

    private var currentProject: String { UserDefaults.standard.string(forKey: Pref.projectName) ?? "" }

    /// The project and shoot day a request is about: the ones it names, else
    /// the active ones.
    private func context(_ model: AppModel, _ request: [String: Any]) -> Result<ShootContext, Refusal> {
        var context = model.shootBook.context(project: request["project"] as? String ?? currentProject)
        if let raw = string(request, "day") {
            guard let day = Self.day(raw) else {
                return .failure(Refusal(reason: "\"\(raw)\" is not a date. Use YYYY-MM-DD or today."))
            }
            context.day = day
        }
        return .success(context)
    }

    static func day(_ raw: String) -> String? {
        if raw == "today" { return ShootContext.dateKey() }
        return date(raw).map { ShootContext.dateKey($0) }
    }

    static func date(_ raw: String) -> Date? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.date(from: raw).flatMap { formatter.string(from: $0) == raw ? $0 : nil }
    }

    /// A roll by id, id prefix (8+ characters) or label. A label is looked up
    /// in the shoot day first, then in the whole project.
    private func resolveRoll(_ model: AppModel, _ request: [String: Any]) -> Result<DayRoll, Refusal> {
        guard let key = string(request, "roll")?.trimmingCharacters(in: .whitespacesAndNewlines) else {
            return .failure(Refusal(reason: "Name the roll: its label, or its id from `rolls`."))
        }
        let context: ShootContext
        switch self.context(model, request) {
        case .failure(let refusal): return .failure(refusal)
        case .success(let made): context = made
        }
        let all = model.shootBook.data.rolls
        if key.count >= 8 {
            let byID = all.filter { $0.id.uuidString.lowercased().hasPrefix(key.lowercased()) }
            if byID.count == 1 {
                let roll = byID[0]
                guard (request["project"] == nil || roll.project == context.project),
                      (request["day"] == nil || roll.day == context.day) else {
                    return .failure(Refusal(reason: "This roll is outside the requested project or day."))
                }
                return .success(roll)
            }
        }
        if let roll = all.first(where: { $0.matches(context, label: key) }) { return .success(roll) }
        let other = string(request, "day") != nil ? [] : all.filter {
            $0.project == context.project && $0.label.caseInsensitiveCompare(key) == .orderedSame
        }
        if other.count == 1 { return .success(other[0]) }
        guard !other.isEmpty else {
            return .failure(Refusal(reason: "No roll is named \"\(key)\" in \(displayProject(context.project)) on \(context.day)."))
        }
        return .failure(Refusal(reason: "\(other.count) rolls are named \"\(key)\". Name one by id: "
            + other.map { "\($0.id.uuidString) (\($0.day))" }.joined(separator: "; ")))
    }

    private func rollReply(_ model: AppModel, _ roll: DayRoll, full: Bool = false) -> [String: Any] {
        let book = model.shootBook
        var out: [String: Any] = [
            "id": roll.id.uuidString, "label": roll.label, "project": roll.project, "day": roll.day,
            "unit": roll.department, "stage": roll.stage.rawValue, "status": roll.status,
            "issue": book.isIssue(roll), "copies": roll.copies, "bytes": roll.bytes, "folders": roll.copyFolders,
            "approvals": roll.approvals.map(Self.approval), "notes": roll.notes, "releaseRecorded": roll.releaseRecorded,
        ]
        if let run = roll.runID { out["run"] = run.uuidString }
        if let id = roll.jobID, let job = model.jobs.first(where: { $0.id == id && $0.runID == roll.runID }) {
            out["job"] = id.uuidString
            if !job.pendingApprovals.isEmpty { out["pendingApprovals"] = job.pendingApprovals.map(\.rawValue) }
        } else if !roll.pendingApprovals.isEmpty {
            out["pendingApprovals"] = roll.pendingApprovals.map(\.rawValue)
        }
        let unfinished = book.unfinishedBackups(roll)
        if !unfinished.isEmpty { out["unfinishedBackups"] = unfinished.map { backup($0, model) } }
        if full {
            out["log"] = roll.log.map { ["at": Self.iso($0.at), "by": $0.by, "text": $0.text] }
            if let reason = model.cardReturnRefusal(roll) { out["cardReturnRefusal"] = reason }
        }
        return out
    }

    static func approval(_ item: CardApproval) -> [String: Any] {
        ["kind": item.kind.rawValue, "reviewer": item.reviewer, "recordedBy": item.recordedBy, "at": iso(item.timestamp)]
    }

    private func rolls(_ model: AppModel, _ request: [String: Any]) -> [String: Any] {
        let everyDay = string(request, "day") == "all"
        var asked = request
        if everyDay { asked["day"] = nil }
        let context: ShootContext
        switch self.context(model, asked) {
        case .failure(let refusal): return refused(refusal.reason)
        case .success(let made): context = made
        }
        let issues = flag(request, "issues"), pending = flag(request, "pendingApprovals")
        guard !issues || !pending else { return refused("Choose either issues or pending approvals.") }
        let matching = model.shootBook.data.rolls.filter {
            $0.project == context.project && (everyDay || $0.day == context.day)
        }
        let rows = model.shootBook.filtered(matching, by: pending ? .approvals : issues ? .issues : .all)
        var extra: [String: Any] = ["project": context.project, "day": everyDay ? "all" : context.day,
                                    "rolls": rows.map { rollReply(model, $0) }]
        if let warning = model.shootBook.storageWarning { extra["note"] = warning }
        guard let path = string(request, "csv") else {
            return ok("\(rows.count) \(rows.count == 1 ? "roll" : "rolls").", extra)
        }
        guard !rows.isEmpty else { return refused("There are no rolls to export.") }
        do {
            try Data(model.shootBook.csv(rows).utf8).write(
                to: URL(fileURLWithPath: path), options: flag(request, "overwrite") ? .atomic : .withoutOverwriting)
        } catch CocoaError.fileWriteFileExists {
            return refused("\(path) already exists. Pass overwrite (--overwrite) to replace it.")
        } catch { return refused(error.localizedDescription) }
        extra["path"] = path
        return ok("Saved \(rows.count) \(rows.count == 1 ? "roll" : "rolls") to \(path).", extra)
    }

    private func roll(_ model: AppModel, _ request: [String: Any]) -> [String: Any] {
        switch resolveRoll(model, request) {
        case .failure(let refusal): return refused(refusal.reason)
        case .success(let roll): return ok("", ["roll": rollReply(model, roll, full: true)])
        }
    }

    private func expectRolls(_ model: AppModel, _ request: [String: Any]) -> [String: Any] {
        let context: ShootContext
        switch self.context(model, request) {
        case .failure(let refusal): return refused(refusal.reason)
        case .success(let made): context = made
        }
        let names = request["names"] as? [String] ?? []
        if let refusal = ShootBook.labelRefusal(names.joined(separator: "\n")) { return refused(refusal) }
        let unit = string(request, "unit")?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "Camera A"
        let added = model.shootBook.expect(names.joined(separator: "\n"), department: unit, context: context)
        guard added > 0 else {
            return refused(model.shootBook.storageWarning ?? ShootBook.noNewLabels)
        }
        var extra: [String: Any] = [:]
        let asked = names.flatMap { $0.components(separatedBy: CharacterSet(charactersIn: ",\n")) }.count
        if added < asked { extra["note"] = "\(asked - added) already listed or not a valid label." }
        return ok("Added \(added) \(added == 1 ? "roll" : "rolls") to \(context.day), \(unit).", extra)
    }

    private func changeRoll(_ model: AppModel, _ request: [String: Any],
                            _ change: (AppModel, DayRoll, [String: Any]) -> (refusal: String?, done: String))
        -> [String: Any] {
        switch resolveRoll(model, request) {
        case .failure(let refusal): return refused(refusal.reason)
        case .success(let roll):
            let (refusal, done) = change(model, roll, request)
            let now = model.shootBook.data.rolls.first { $0.id == roll.id }
            let extra = now.map { ["roll": rollReply(model, $0, full: true)] } ?? [:]
            return refusal.map { refused($0, extra) } ?? ok(done, extra)
        }
    }

    // MARK: - Project settings

    /// Reads, or changes, the active project's Shoot Day rules. Every value
    /// is checked before any is saved.
    private func project(_ model: AppModel, _ request: [String: Any]) -> [String: Any] {
        let book = model.shootBook
        var edits: [(inout ProjectSettings) -> Void] = []
        if let raw = string(request, "day") {
            guard let day = Self.day(raw) else { return refused("\"\(raw)\" is not a date. Use YYYY-MM-DD or today.") }
            edits.append { $0.dayOverride = raw == "today" ? nil : day }
        }
        if let raw = request["copies"] {
            guard let copies = raw as? Int, [2, 3].contains(copies) else { return refused("copies is 2 or 3.") }
            edits.append { $0.rules.copies = copies }
        }
        if let qc = request["qc"] as? Bool { edits.append { $0.rules.requireQC = qc } }
        if let editorial = request["editorial"] as? Bool { edits.append { $0.rules.requireEditorial = editorial } }
        if let raw = string(request, "fps") {
            let rate = Double(raw)
            guard raw == "clip" || rate.map(ProjectSettings.frameRates.contains) == true else {
                return refused("fps is clip or one of "
                    + ProjectSettings.frameRates.map { String(format: "%g", $0) }.joined(separator: ", ") + ".")
            }
            edits.append { $0.expectedFPS = rate }
        }
        if let raw = string(request, "archive") {
            if raw == "off" {
                edits.append { $0.secondary = nil }
            } else {
                let path: String
                switch resolvePath(model, raw) {
                case .failure(let refusal): return refused(refusal.reason)
                case .success(let found): path = URL(fileURLWithPath: found).resolvingSymlinksInPath().path
                }
                guard Self.isFolder(path), let target = BackupLocation(path: path) else {
                    return refused("Choose an available archive folder.")
                }
                edits.append { $0.secondary = target }
            }
        }
        if !edits.isEmpty || request["name"] != nil, let warning = book.storageWarning { return refused(warning) }
        var name = currentProject
        if let raw = request["name"] as? String { name = CardLabelRules.cleanedProject(raw) }
        if !edits.isEmpty {
            book.update(name) { settings in edits.forEach { $0(&settings) } }
            if let warning = book.storageWarning { return refused(warning) }
        }
        // Last, so a change that was not saved leaves the active project alone.
        if request["name"] is String { _ = SettingActions.setProject(name) }
        let settings = book.settings(name), context = book.context(project: name)
        var out: [String: Any] = [
            "name": name, "day": context.day, "usesToday": settings.dayOverride == nil,
            "copies": settings.rules.copies, "qc": settings.rules.requireQC,
            "editorial": settings.rules.requireEditorial,
        ]
        if let fps = settings.expectedFPS { out["fps"] = fps }
        if let archive = settings.secondary { out["archive"] = ["path": archive.path, "connected": archive.connected] }
        let changed = !edits.isEmpty || request["name"] != nil
        return ok(changed ? "Saved. New jobs use these rules." : "", ["project": out])
    }

    // MARK: - Archive copies

    private func backup(_ item: BackupRequest, _ model: AppModel) -> [String: Any] {
        var out: [String: Any] = ["id": item.id.uuidString, "label": item.label, "project": item.context.project,
                                  "day": item.context.day, "state": item.state.rawValue, "folder": item.roll,
                                  "source": item.source.path, "message": item.message, "created": Self.iso(item.created)]
        out["parentRun"] = item.context.parentRun?.uuidString
        out["concurrent"] = item.concurrent
        if let choice = item.sourceChoice {
            out["sourceChoice"] = choice.method
            out["sourceReason"] = choice.description
            out["sourceMedium"] = choice.reading?.medium
            out["sourceReadBps"] = choice.reading?.readBps
        }
        if item.state == .waiting { out["waitReason"] = model.backupWaitReason(item) }
        if let id = item.jobID, let job = model.jobs.first(where: { $0.id == id }) {
            out["job"] = id.uuidString
            out["progress"] = job.fraction
        }
        return out
    }

    private func backups(_ model: AppModel) -> [[String: Any]] {
        model.shootBook.data.backups.map { backup($0, model) }
    }

    private func backupSources(_ model: AppModel, _ request: [String: Any]) -> [String: Any] {
        switch resolveRoll(model, request) {
        case .failure(let refusal): return refused(refusal.reason)
        case .success(let roll):
            guard let target = model.shootBook.settings(roll.project).secondary else {
                return refused("Choose an archive folder first (dumptruck-ctl project --archive FOLDER).")
            }
            guard let run = roll.runID, roll.hasCopy else { return refused("Choose a verified roll.") }
            if let problem = model.backupParentProblem(run) { return refused(problem) }
            let sources = model.backupSources(roll, to: target)
            let choice = BackupSource.choose(sources, to: target)
            let rows = sources.map { source -> [String: Any] in
                var row: [String: Any] = ["path": source.location.path, "recommended": source == choice?.source]
                row["medium"] = source.reading?.medium
                row["readBps"] = source.reading?.readBps
                row["detail"] = source.reading?.description
                if source == choice?.source { row["reason"] = choice?.choice.description }
                return row
            }
            return ok(rows.isEmpty ? model.unavailableBackupSource(roll, to: target) : "",
                      ["backupSources": rows, "parentRun": run.uuidString, "destination": target.path])
        }
    }

    private func addBackup(_ model: AppModel, _ request: [String: Any]) -> [String: Any] {
        switch resolveRoll(model, request) {
        case .failure(let refusal): return refused(refusal.reason)
        case .success(let roll):
            guard let target = model.shootBook.settings(roll.project).secondary else {
                return refused("Choose an archive folder first (dumptruck-ctl project --archive FOLDER).")
            }
            let source = string(request, "from")
            if request["from"] != nil && source == nil { return refused("Choose a verified source folder.") }
            if let reason = model.queueBackup(roll, to: target, from: source) { return refused(reason) }
            return ok("Queued an archive copy of \(roll.label) to \(target.path).", ["backups": backups(model)])
        }
    }

    private func changeBackup(_ model: AppModel, _ request: [String: Any], cancel: Bool) -> [String: Any] {
        guard let key = string(request, "backup") else { return refused("Name the archive copy: its id from `backup list`, or its roll.") }
        let states: [BackupRequest.State] = cancel ? [.waiting, .running, .failed] : [.failed, .cancelled]
        let all = model.shootBook.data.backups
        var found = key.count >= 8 ? all.filter { $0.id.uuidString.lowercased().hasPrefix(key.lowercased()) } : []
        if found.isEmpty {
            found = all.filter { $0.label.caseInsensitiveCompare(key) == .orderedSame && states.contains($0.state) }
        }
        guard found.count == 1 else {
            return refused(found.isEmpty
                ? "No archive copy \(cancel ? "to cancel" : "to retry") matches \"\(key)\"."
                : "\(found.count) archive copies match \"\(key)\". Name one by id: "
                    + found.map { "\($0.id.uuidString) (\($0.context.day), \($0.state.rawValue))" }.joined(separator: "; "))
        }
        let item = found[0]
        guard states.contains(item.state) else {
            return refused("The archive copy of \(item.label) is \(item.state.rawValue.lowercased()). There is nothing to "
                + (cancel ? "cancel." : "retry."))
        }
        if cancel {
            guard flag(request, "confirm") else {
                return refused("Cancel the archive copy of \(item.label)? Files already copied stay on the archive drive. "
                    + "Pass confirm (dumptruck-ctl backup cancel … --confirm) to cancel it.", ["needs": "confirm"])
            }
            model.cancelBackup(item)
        } else {
            model.retryBackup(item)
        }
        if let warning = model.shootBook.storageWarning { return refused(warning) }
        return ok(cancel ? "Cancelling the archive copy of \(item.label)." : "Queued the archive copy of \(item.label) again.",
                  ["backups": backups(model)])
    }

    private func checkBackupConnections(_ model: AppModel) -> [String: Any] {
        model.refreshVolumes()
        model.dispatchNextBackup()
        return ok("Checked the connected drives.", ["backups": backups(model)])
    }

    // MARK: - Clips

    /// One read or note in its own process, so the window's clip list stays
    /// where the operator left it.
    private func catalog<T: Decodable>(_ model: AppModel, _ arguments: [String],
                                       as type: T.Type) async -> Result<T, Refusal> {
        let task = ProductionTask()
        var found: T?
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            task.start(model, module: "catalog", arguments: arguments, consume: { line in
                found = try JSONDecoder().decode(T.self, from: line)
            }, finished: { _ in done.resume() })
        }
        if let found, task.error == nil { return .success(found) }
        return .failure(Refusal(reason: task.error ?? "The clip list gave no answer. Try again."))
    }

    private static func json<T: Encodable>(_ value: T) -> Any {
        (try? JSONEncoder().encode(value)).flatMap { try? JSONSerialization.jsonObject(with: $0) } ?? [String: Any]()
    }

    /// Search the whole catalog by default. An explicit filter also applies to
    /// a clip ID, even when the request doesn't name a roll.
    private func clipScope(_ model: AppModel, _ request: [String: Any]) -> Result<[String], Refusal> {
        var args: [String] = []
        if request["roll"] != nil {
            switch resolveRoll(model, request) {
            case .failure(let refusal): return .failure(refusal)
            case .success(let roll):
                guard let id = roll.runID else {
                    return .failure(Refusal(reason: "\(roll.label) has not been offloaded yet."))
                }
                args.append("--run=\(id.uuidString)")
            }
        }
        if request["project"] != nil {
            guard let project = request["project"] as? String else {
                return .failure(Refusal(reason: "Give the project name."))
            }
            args.append("--project=\(project)")
        }
        if request["day"] != nil {
            guard let raw = string(request, "day"), let day = Self.day(raw) else {
                return .failure(Refusal(reason: "Give the shoot day as YYYY-MM-DD or today."))
            }
            args.append("--day=\(day)")
        }
        return .success(args)
    }

    private func clips(_ model: AppModel, _ request: [String: Any]) async -> [String: Any] {
        let scope: [String]
        switch clipScope(model, request) {
        case .failure(let refusal): return refused(refusal.reason)
        case .success(let args): scope = args
        }
        let page = max(1, request["page"] as? Int ?? 1)
        guard page <= 100_000 else { return refused("There is no page \(page).") }
        let filter: ClipFilter = flag(request, "flagged") ? .flagged : flag(request, "issues") ? .issues : .all
        switch await catalog(model, ClipLibrary.searchArguments(query: request["query"] as? String ?? "", filter: filter,
                                                                run: nil, offset: (page - 1) * 60) + scope, as: ClipPage.self) {
        case .failure(let refusal): return refused(refusal.reason)
        case .success(let found): return ok("", ["page": page, "clips": Self.json(found)])
        }
    }

    /// A clip by id, or by file name when exactly one clip has it.
    private func resolveClip(_ model: AppModel, _ request: [String: Any]) async -> Result<ClipDetails, Refusal> {
        guard let key = string(request, "clip") else {
            return .failure(Refusal(reason: "Name the clip: its id from `clips`, or its file name."))
        }
        let scope: [String]
        switch clipScope(model, request) {
        case .failure(let refusal): return .failure(refusal)
        case .success(let args): scope = args
        }
        if let id = UUID(uuidString: key) {
            return await catalog(model, ["show", id.uuidString.lowercased()] + scope, as: ClipDetails.self)
        }
        switch await catalog(model, ClipLibrary.searchArguments(query: key, filter: .all, run: nil, offset: 0) + scope,
                             as: ClipPage.self) {
        case .failure(let refusal): return .failure(refusal)
        case .success(let page):
            let named = page.rows.filter { $0.name.caseInsensitiveCompare(key) == .orderedSame || $0.relative == key }
            guard page.total <= page.rows.count || named.isEmpty else {
                return .failure(Refusal(reason: "\(page.total) clips match \"\(key)\". Name the clip by id."))
            }
            guard named.count == 1 else {
                return .failure(Refusal(reason: named.isEmpty ? "No clip is named \"\(key)\"."
                    : "\(named.count) clips are named \"\(key)\". Name one by id: "
                        + named.prefix(8).map { "\($0.id) (\($0.heading))" }.joined(separator: "; ")))
            }
            return await catalog(model, ["show", named[0].id] + scope, as: ClipDetails.self)
        }
    }

    private func clip(_ model: AppModel, _ request: [String: Any]) async -> [String: Any] {
        switch await resolveClip(model, request) {
        case .failure(let refusal): return refused(refusal.reason)
        case .success(let details): return ok("", ["clip": Self.json(details)])
        }
    }

    private func clipNote(_ model: AppModel, _ request: [String: Any]) async -> [String: Any] {
        let details: ClipDetails
        switch await resolveClip(model, request) {
        case .failure(let refusal): return refused(refusal.reason)
        case .success(let found): details = found
        }
        let flag = request["flag"] as? Bool, notes = request["notes"] as? String
        guard flag != nil || notes != nil else { return refused("Give notes, a flag or both.") }
        let clip = details.clip
        let arguments = ClipLibrary.noteArguments(clip.id, flag: flag, notes: notes)
            + ["--run=\(clip.run)", "--project=\(clip.project)", "--day=\(clip.day)"]
        switch await catalog(model, arguments, as: ClipDetails.self) {
        case .failure(let refusal): return refused(refusal.reason)
        case .success(let saved):
            model.shootBook.library.refresh(model)
            return ok("Saved \(saved.clip.name).", ["clip": Self.json(saved)])
        }
    }

    /// Check Clip, Check Roll, Quick Check Roll and the two card rereads.
    private func checkClips(_ model: AppModel, _ request: [String: Any]) async -> [String: Any] {
        let library = model.shootBook.library, wholeRoll = string(request, "clip") == nil
        guard !library.qcTask.running else { return refused("Another clip check is running. Wait for it to finish.") }
        var details: ClipDetails
        if wholeRoll {
            let roll: DayRoll
            switch resolveRoll(model, request) {
            case .failure(let refusal): return refused(refusal.reason)
            case .success(let found): roll = found
            }
            guard let run = roll.runID else { return refused("\(roll.label) has not been offloaded yet.") }
            switch await catalog(model, ClipLibrary.searchArguments(query: "", filter: .all, run: run, offset: 0),
                                 as: ClipPage.self) {
            case .failure(let refusal): return refused(refusal.reason)
            case .success(let page):
                guard let first = page.rows.first else { return refused("\(roll.label) has no clips on record.") }
                switch await catalog(model, ["show", first.id], as: ClipDetails.self) {
                case .failure(let refusal): return refused(refusal.reason)
                case .success(let found): details = found
                }
            }
        } else {
            switch await resolveClip(model, request) {
            case .failure(let refusal): return refused(refusal.reason)
            case .success(let found): details = found
            }
        }
        let clip = details.clip, what = wholeRoll ? clip.label : clip.name
        // Looked up again: another check may have started during the search.
        guard !library.qcTask.running else { return refused("Another clip check is running. Wait for it to finish.") }
        if flag(request, "card") {
            guard details.suspects > 0, wholeRoll || details.suspect else {
                return refused("\(what) has no damaged frames on record. Check it first.")
            }
            library.reread(model, clip: clip, wholeRoll: wholeRoll)
            if let reason = library.rereadRefusal?.reason { return refused(reason) }
            return started(model, "clips", "Reading \(wholeRoll ? "the damaged clips on " : "")\(what) from the card again.")
        }
        // Another roll's matching file can stand in for one clip, not for a roll.
        let own = wholeRoll ? details.copies.filter { $0.run == clip.run } : details.copies
        // A roll's copy is named by its folder, a clip's by the clip or its roll folder.
        // A roll with its first clip missing can still be checked: that is a finding.
        func mounted(_ copy: ClipLocation) -> Bool { wholeRoll ? Self.isFolder(copy.root) : copy.online }
        func real(_ path: String) -> String { URL(fileURLWithPath: path).resolvingSymlinksInPath().path }
        let wanted = string(request, "copy").map(real)
        guard let copy = own.first(where: { mounted($0) && [real($0.path), real($0.root)].contains(wanted) })
                ?? (request["copy"] == nil ? own.first(where: mounted) : nil) else {
            return refused(request["copy"] == nil ? "Offline. Connect a drive that holds \(what)."
                : "That copy is not mounted, or does not belong to \(what).")
        }
        library.scan(model, clip: clip, location: copy, wholeRoll: wholeRoll, quick: wholeRoll && flag(request, "quick"))
        if !library.qcTask.running { return refused(library.qcTask.error ?? "The check did not start.") }
        return started(model, "clips", "Checking \(what) on \(copy.root).")
    }

    // MARK: - Drive and copy checks

    private func folder(_ model: AppModel, _ request: [String: Any], _ key: String) -> Result<String, Refusal> {
        guard let raw = string(request, key) else { return .failure(Refusal(reason: "Name the folder.")) }
        return resolvePath(model, raw).flatMap { path in
            Self.isFolder(path) ? .success(path) : .failure(Refusal(reason: "There is no folder at \(path)."))
        }
    }

    static func isFolder(_ path: String) -> Bool {
        var directory: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &directory) && directory.boolValue
    }

    private func checkDrive(_ model: AppModel, _ request: [String: Any]) -> [String: Any] {
        let audit = model.shootBook.audit
        guard !audit.task.running else { return refused("Another drive check is running. Wait for it to finish.") }
        switch folder(model, request, "path") {
        case .failure(let refusal): return refused(refusal.reason)
        case .success(let path):
            audit.select(URL(fileURLWithPath: path).resolvingSymlinksInPath().path)
            audit.run(model)
            guard audit.task.running else { return refused(audit.task.error ?? "The check did not start.") }
            return started(model, "drive", "Checking every verified roll in \(path).")
        }
    }

    private func repairRoll(_ model: AppModel, _ request: [String: Any]) -> [String: Any] {
        let audit = model.shootBook.audit
        guard !audit.task.running else { return refused("Another drive check is running. Wait for it to finish.") }
        guard let key = string(request, "path") else { return refused("Name the roll folder.") }
        // Tab completion ends a folder with a slash, and check-drive resolves links.
        let wanted = key.hasPrefix("/") ? URL(fileURLWithPath: key).resolvingSymlinksInPath().path : key
        let matches = audit.rows.filter { $0.path == wanted || $0.path == key || ($0.path as NSString).lastPathComponent == key }
        guard matches.count == 1 else {
            return refused(matches.isEmpty
                ? "\(key) is not in the last drive check. Check its drive first (dumptruck-ctl check-drive)."
                : "\(matches.count) rolls in the last drive check are named \(key). Give the full path.")
        }
        let row = matches[0]
        guard !row.summary.isClean else { return refused("All recorded files on \(key) match. There is nothing to repair.") }
        if let problem = row.repairUnavailable { return refused(problem) }
        guard row.confirmation != nil else {
            return refused(row.nextStep)
        }
        let donor: String
        switch folder(model, request, "from") {
        case .failure(let refusal): return refused(refusal.reason)
        case .success(let path): donor = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        }
        guard flag(request, "confirm") else {
            let count = row.summary.failedCount + row.summary.missingCount
            return refused("Restore \(count) \(count == 1 ? "file" : "files") in \(row.path) from \(donor)? "
                + AuditRow.repairAdvice + " Pass confirm (dumptruck-ctl repair … --confirm) to repair it.",
                ["needs": "confirm"])
        }
        audit.run(model, repair: row, donor: donor)
        guard audit.task.running else { return refused(audit.task.error ?? "The repair did not start.") }
        return started(model, "drive", "Repairing \(row.path) from \(donor).")
    }

    private func verifyCopy(_ model: AppModel, _ request: [String: Any]) -> [String: Any] {
        guard let verification = verification() else { return refused("The Dumptruck window is not open yet. Wait a moment and try again.") }
        guard !verification.isRunning else { return refused("Another folder is being verified. Wait for it to finish.") }
        switch folder(model, request, "path") {
        case .failure(let refusal): return refused(refusal.reason)
        case .success(let path):
            verification.select(path)
            if verification.status != .failed { verification.startVerification() }
            guard verification.isRunning else {
                return refused(verification.failureReason ?? "The check did not start.")
            }
            return started(model, "verify", "Reading \(path) against its saved checksums.")
        }
    }

    // MARK: - Checks in progress

    static let taskNames = ["clips", "drive", "review", "verify"]

    private func started(_ model: AppModel, _ name: String, _ message: String) -> [String: Any] {
        ok(message, ["task": taskState(model, name)])
    }

    /// One check. `id` names the run, so a caller polling its own check is
    /// never given the result of a later one.
    private func taskState(_ model: AppModel, _ name: String) -> [String: Any] {
        let book = model.shootBook
        var out: [String: Any] = ["name": name]
        func describe(_ task: ProductionTask, error: String?, result: String?, clean: Bool) {
            out["id"] = task.id?.uuidString ?? ""
            out["running"] = task.running
            out["stopping"] = task.stopping
            if task.running { out["detail"] = task.detail }
            else {
                out["clean"] = clean && error == nil
                if let error { out["error"] = error }
                if let result, !result.isEmpty { out["result"] = result }
            }
        }
        switch name {
        case "clips":
            let library = book.library
            describe(library.qcTask, error: library.qcTask.error ?? library.rereadRefusal?.reason,
                     result: library.outcome, clean: library.clean)
        case "drive":
            let audit = book.audit
            describe(audit.task, error: audit.task.error, result: audit.result, clean: audit.clean)
            if !audit.task.running {
                out["rolls"] = audit.rows.map { row -> [String: Any] in
                    var info: [String: Any] = ["path": row.path, "clean": row.summary.isClean,
                                              "matched": row.summary.passed, "canRepair": row.confirmation != nil]
                    describeIssues(row, in: &info)
                    return info
                }
                out["problems"] = audit.problems
            }
            if let path = audit.folder { out["folder"] = path }
            if let path = audit.recovery { out["recoveryFolder"] = path }
        case "review":
            let review = book.review, refusal = review.lastRun.flatMap { review.refusals[$0] }
            describe(review.task, error: refusal,
                     result: refusal == nil && review.lastRun != nil
                        ? "Nothing changed. The card is ready for sign-off." : nil,
                     clean: review.lastRun != nil)
            out["progress"] = review.fraction
            if let job = model.jobs.first(where: { $0.runID == review.lastRun }) { out["job"] = job.id.uuidString }
        default:
            guard let check = verification() else { break }
            out["id"] = check.runStartedAt.map { String($0.timeIntervalSince1970) } ?? ""
            out["running"] = check.isRunning
            out["stopping"] = check.status == .cancelling
            if let path = check.selectedFolderPath { out["folder"] = path }
            if !check.isRunning {
                out["clean"] = check.status == .verified
                if let reason = check.failureReason { out["error"] = reason }
                if let summary = check.summary {
                    out["result"] = "\(check.status.label). \(summary.passed) matched, \(summary.issueCount) "
                        + (summary.issueCount == 1 ? "issue." : "issues.")
                    let row = AuditRow(path: "", summary: summary, confirmation: nil)
                    describeIssues(row, in: &out)
                    out["reports"] = check.reportPaths + check.custodyPaths
                }
            }
        }
        return out
    }

    private func describeIssues(_ row: AuditRow, in reply: inout [String: Any]) {
        let details = row.details
        reply["issues"] = Array(details.prefix(50))
        reply["issueCount"] = row.summary.issueCount
        reply["issuesTruncated"] = details.count > 50 || row.summary.issueCount > details.count
    }

    private func matchesCheck(_ request: [String: Any], _ state: [String: Any]) -> Bool {
        if request["id"] == nil { return true }
        guard let expected = string(request, "id") else { return false }
        return state["id"] as? String == expected
    }

    private func task(_ model: AppModel, _ request: [String: Any]) -> [String: Any] {
        guard let name = string(request, "name") else {
            if request["id"] != nil { return refused("Give the check name with its ID.") }
            return ok("", ["tasks": Self.taskNames.map { taskState(model, $0) }])
        }
        guard Self.taskNames.contains(name) else {
            return refused("Unknown check \"\(name)\". Use \(Self.taskNames.joined(separator: ", ")).")
        }
        let state = taskState(model, name)
        if !matchesCheck(request, state) {
            return refused("That check’s result is gone. Run it again.")
        }
        return ok("", ["task": state])
    }

    private func stopTask(_ model: AppModel, _ request: [String: Any]) -> [String: Any] {
        guard let name = string(request, "name"), Self.taskNames.contains(name) else {
            return refused("Name the check to stop: \(Self.taskNames.joined(separator: ", ")).")
        }
        let state = taskState(model, name)
        guard matchesCheck(request, state) else {
            return refused("That check’s result is gone. Nothing was stopped.")
        }
        guard state["running"] as? Bool == true else { return refused("That check is not running.") }
        switch name {
        case "clips": model.shootBook.library.qcTask.stop()
        case "drive": model.shootBook.audit.task.stop()
        case "review": model.shootBook.review.task.stop()
        default: verification()?.cancelVerification()
        }
        return started(model, name, "Stopping.")
    }
}
