import Foundation

/// `dumptruck-ctl` for the rest of the app: staging, the batch, presets,
/// settings, the queue, history, reports and updates.
@MainActor
extension AppControl {
    static let setupCommands: [String: Handler] = [
        "stage-files": { $0.stageFiles($1, $2) },
        "add-extra-folder": { $0.addExtraFolder($1, $2) },
        "use-last-destinations": { control, model, _ in
            if let reason = model.applyLastIngestDestinations() { return control.refused(reason) }
            return control.ok("Restored the last destinations.", ["bench": control.bench(model, landing: true)])
        },
        "continue-card": { control, model, _ in control.continueCard(model) },
        "batch": { $0.batch($1, $2) },
        "presets": { control, model, _ in control.presetReply("") },
        "apply-preset": { $0.applyPreset($1, $2) },
        "save-preset": { $0.savePreset($1, $2) },
        "delete-preset": { $0.deletePreset($1, $2) },
        "settings": { control, _, request in control.settings(request) },
        "test-webhook": { control, _, _ in
            guard UserDefaults.standard.bool(forKey: Pref.webhookEnabled) else {
                return control.refused("The webhook is off. Run 'dumptruck-ctl settings webhook on' first.")
            }
            let result = await SettingActions.testWebhook(secret: KeychainWebhookSecretStore.shared.loadSecret() ?? "")
            return result.delivered ? control.ok(result.text) : control.refused(result.text)
        },
        "test-engine": { control, _, _ in
            let result = await EngineSettings.probe()
            return result.hasPrefix("OK") ? control.ok(result) : control.refused(result)
        },
        "queue": { $0.queue($1, $2) },
        "eject-dumped": { control, model, _ in await control.ejectDumped(model) },
        "events": { _, model, request in model.jobEvents.read(model, after: request["after"]) },
        "history": { $0.history($1, $2) },
        "wrap-report": { await $0.wrapReport($1, $2) },
        "recovery-check": { control, model, _ in
            guard model.orphanRecoveryBlockedReason != nil else {
                return control.ok("No interrupted copy is holding the queue.")
            }
            model.retryOrphanRecovery()
            if let reason = model.orphanRecoveryBlockedReason { return control.refused(reason) }
            return control.ok("The interrupted copy has ended. Transfers can start.")
        },
        "new-history": { $0.newHistory($1, $2) },
        "update": { await $0.update($1, $2) },
    ]

    // MARK: - Staging

    /// The paths a request lists, resolved, or why one of them is refused.
    func paths(_ model: AppModel, _ request: [String: Any]) -> Result<[String], Refusal> {
        let raw = request["paths"] as? [String] ?? []
        guard !raw.isEmpty else { return .failure(Refusal(reason: "Name at least one path.")) }
        var out: [String] = []
        for item in raw {
            switch resolvePath(model, item) {
            case .failure(let refusal): return .failure(refusal)
            case .success(let path): out.append(path)
            }
        }
        return .success(out)
    }

    private func stageFiles(_ model: AppModel, _ request: [String: Any]) -> [String: Any] {
        let files: [String]
        switch paths(model, request) {
        case .failure(let refusal): return refused(refusal.reason)
        case .success(let found): files = found
        }
        for file in files {
            guard FileManager.default.fileExists(atPath: file), !Self.isFolder(file) else {
                return refused("\(file) is not a file. To stage a folder, use dumptruck-ctl stage.")
            }
        }
        // With add, files join what is staged, as in the rail's Choose Files.
        let add = flag(request, "add")
        guard model.stagePickedSourceFiles(files, replacingCurrentSource: !add) else {
            return refused(model.lastSetupError ?? "Dumptruck did not stage those files.", ["bench": bench(model)])
        }
        return ok("Staged \(files.count) \(files.count == 1 ? "file" : "files")\(add ? "" : " as the source").",
                  ["bench": bench(model, landing: true)])
    }

    private func addExtraFolder(_ model: AppModel, _ request: [String: Any]) -> [String: Any] {
        guard let raw = string(request, "path") else { return refused("Name the folder.") }
        let path: String
        switch resolvePath(model, raw) {
        case .failure(let refusal): return refused(refusal.reason)
        case .success(let found): path = found
        }
        guard Self.isFolder(path) else { return refused("There is no folder at \(path).") }
        guard let drive = model.destinationAnchorsWithoutExtraFolders.first(where: { path.hasPrefix($0 + "/") }) else {
            return refused("Add the folder’s drive as a destination first.", ["bench": bench(model)])
        }
        guard model.addExtraDestinationFolder(path, onDrive: drive) else {
            return refused(model.lastSetupError ?? "Dumptruck did not add \(path).", ["bench": bench(model)])
        }
        return ok("The card also copies to \(path). It counts as the same drive.", ["bench": bench(model, landing: true)])
    }

    private func continueCard(_ model: AppModel) -> [String: Any] {
        guard model.continuationProposal != nil else {
            return refused(model.inspecting ? AppModel.readingCardReason
                : "This card has no earlier folders to continue into, or destinations are already staged. "
                    + "Add its drives with dumptruck-ctl add-dest, or clear the destinations.",
                ["bench": bench(model)])
        }
        let before = Set(model.jobs.map(\.id))
        model.continueKnownCard()
        let started = model.jobs.filter { !before.contains($0.id) }
        guard !started.isEmpty else {
            return refused(model.continuationRefusal ?? model.lastSetupError ?? "The card did not start.",
                           ["bench": bench(model)])
        }
        return launched(model, started, into: " into its earlier folders")
    }

    // MARK: - Batch

    func batchCards(_ model: AppModel) -> [[String: Any]] {
        model.batchStagingModel.candidates.map { card in
            var out: [String: Any] = ["id": card.id.uuidString, "path": card.path, "name": card.displayName,
                                      "label": card.effectiveLabel, "ready": card.status == .ready,
                                      "status": card.statusText, "folders": card.projectedLanes]
            if let info = card.inspection {
                out["files"] = info.files
                out["bytes"] = info.bytes
            }
            let notes = [card.renameNote, card.replacedNote].compactMap { $0 }
            if !notes.isEmpty { out["note"] = notes.joined(separator: " ") }
            return out
        }
    }

    func batchReply(_ model: AppModel, _ message: String) -> [String: Any] {
        var extra: [String: Any] = ["batch": batchCards(model), "bench": bench(model)]
        let notes = [model.batchStagingModel.notice, model.batchStagingModel.generalError].compactMap { $0 }
        if !notes.isEmpty { extra["note"] = notes.joined(separator: " ") }
        return ok(message, extra)
    }

    private func batch(_ model: AppModel, _ request: [String: Any]) -> [String: Any] {
        let staging = model.batchStagingModel
        switch string(request, "action") ?? "list" {
        case "list":
            return batchReply(model, "")
        case "add":
            let cards: [String]
            switch paths(model, request) {
            case .failure(let refusal): return refused(refusal.reason)
            case .success(let found): cards = found
            }
            if let missing = cards.first(where: { !Self.isFolder($0) }) { return refused("There is no folder at \(missing).") }
            let before = Set(staging.candidates.map(\.id))
            model.stageBatchSources(paths: cards, openWindow: false)
            let added = staging.candidates.filter { !before.contains($0.id) }
            guard !added.isEmpty else {
                return refused(staging.generalError ?? staging.notice ?? "No card was added.",
                               ["batch": batchCards(model)])
            }
            return batchReply(model, "Added \(added.map(\.displayName).joined(separator: ", ")) to the batch.")
        case "clear":
            guard !staging.candidates.isEmpty else { return refused("The batch is empty.") }
            guard flag(request, "confirm") else {
                let count = staging.candidates.count
                return refused("Remove \(count == 1 ? "the staged card and its label" : "all \(count) staged cards and their labels") "
                    + "from the batch? Nothing on the cards or drives is touched. "
                    + "Pass confirm (dumptruck-ctl batch clear --confirm) to clear it.",
                    ["needs": "confirm", "batch": batchCards(model)])
            }
            staging.clearBatch(appModel: model)
            return batchReply(model, "Cleared the batch.")
        case "recheck":
            guard !staging.candidates.isEmpty else { return refused("The batch is empty.") }
            guard !staging.isInspecting else { return refused("The cards are being read now. Wait for that to finish.") }
            guard !model.destinationPaths.isEmpty else { return refused(AppModel.noDestinationReason) }
            guard staging.candidates.contains(where: { $0.status != .ready }) else {
                return refused("Every card in the batch is ready. Nothing needs another check.")
            }
            staging.startSerialInspection(appModel: model)
            return batchReply(model, "Checking the cards again.")
        case let action where action == "label" || action == "remove":
            guard let key = string(request, "card") else { return refused("Name the card.") }
            let path = URL(fileURLWithPath: key).standardizedFileURL.path
            let found = staging.candidates.filter {
                $0.id.uuidString == key || (key.hasPrefix("/") && $0.path == path)
                    || $0.displayName == key || $0.effectiveLabel == key
            }
            guard found.count == 1 else {
                return refused(found.isEmpty ? "No card in the batch matches \"\(key)\"."
                    : "\(found.count) cards in the batch match \"\(key)\": "
                        + found.map(\.path).joined(separator: ", ") + ". Give the path.")
            }
            let card = found[0], name = card.displayName
            if action == "remove" {
                staging.removeCandidate(id: card.id, appModel: model)
                model.releaseLooseSourceIfUnused(card.path)
                return batchReply(model, "Removed \(name) from the batch.")
            }
            guard let label = request["label"] as? String else { return refused("Give the card a name.") }
            staging.updateLabel(id: card.id, newLabel: label, appModel: model)
            return batchReply(model, "Card name for \(name): \(card.effectiveLabel).")
        case let action:
            return refused("Unknown batch action \"\(action)\". Use list, add, label, remove, clear or recheck.")
        }
    }

    // MARK: - Presets

    private func presetReply(_ message: String, note: String? = nil, bench: [String: Any]? = nil) -> [String: Any] {
        let store = IngestPresetStore.shared
        var extra: [String: Any] = ["presets": store.presets.map { preset -> [String: Any] in
            ["id": preset.id.uuidString, "name": preset.name, "destinations": preset.destinationAnchors,
             "mirrorFolder": preset.mirroredDestinationFolder, "extraFolders": preset.extraFolders ?? [],
             "project": preset.settings.projectName, "folderTemplate": preset.settings.folderTemplate,
             "verify": preset.settings.verifyMode, "queue": preset.settings.queueMode]
        }]
        if let note = note ?? store.storageNotice { extra["note"] = note }
        if let bench { extra["bench"] = bench }
        return ok(message, extra)
    }

    private func resolvePreset(_ request: [String: Any]) -> Result<IngestPreset, Refusal> {
        let key = string(request, "preset") ?? "", all = IngestPresetStore.shared.presets
        if let hit = all.first(where: { $0.id.uuidString == key })
            ?? all.first(where: { $0.name.caseInsensitiveCompare(key) == .orderedSame }) { return .success(hit) }
        return .failure(Refusal(reason: all.isEmpty ? "No presets are saved."
            : "No preset is named \"\(key)\". Saved: \(all.map(\.name).joined(separator: ", "))."))
    }

    private func applyPreset(_ model: AppModel, _ request: [String: Any]) -> [String: Any] {
        switch resolvePreset(request) {
        case .failure(let refusal): return refused(refusal.reason)
        case .success(let preset):
            if let reason = model.applyIngestPreset(preset) { return refused(reason, ["bench": bench(model)]) }
            return presetReply("Applied \(preset.name).", note: model.lastSetupError, bench: bench(model, landing: true))
        }
    }

    private func savePreset(_ model: AppModel, _ request: [String: Any]) -> [String: Any] {
        guard let name = string(request, "preset") else { return refused("Name the preset.") }
        if IngestPresetStore.shared.hasPreset(named: name), !flag(request, "replace") {
            return refused("A preset named \"\(name)\" already exists. Pass replace "
                + "(dumptruck-ctl preset save … --replace) to save over it.", ["needs": "replace"])
        }
        if let reason = model.saveCurrentIngestPreset(named: name, confirmOverwrite: flag(request, "replace")) {
            return refused(reason)
        }
        return presetReply("Saved \(name).")
    }

    private func deletePreset(_ model: AppModel, _ request: [String: Any]) -> [String: Any] {
        switch resolvePreset(request) {
        case .failure(let refusal): return refused(refusal.reason)
        case .success(let preset):
            guard flag(request, "confirm") else {
                return refused("Delete preset \"\(preset.name)\"? Its saved destinations and settings are removed. "
                    + "Drives and folders are not touched. Pass confirm (dumptruck-ctl preset delete … --confirm) "
                    + "to delete it.", ["needs": "confirm"])
            }
            if let reason = IngestPresetStore.shared.delete(id: preset.id) { return refused(reason) }
            return presetReply("Deleted \(preset.name).")
        }
    }

    // MARK: - Settings

    /// One row of the Settings window. `set` returns why a value is refused.
    private struct Setting {
        let name: String, about: String, values: String
        let get: () -> String
        let set: (String) -> String?
    }

    private static func toggle(_ name: String, _ key: String, _ fallback: Bool, _ about: String,
                               needs: [(key: String, name: String)] = []) -> Setting {
        let defaults = UserDefaults.standard
        return Setting(name: name, about: about, values: "on, off",
                       get: { (defaults.object(forKey: key) as? Bool ?? fallback) ? "on" : "off" },
                       set: { value in
            guard value == "on" || value == "off" else { return "\(name) is on or off." }
            // The window greys a report option out while reports are off.
            if let off = needs.first(where: { !(defaults.object(forKey: $0.key) as? Bool ?? true) }) {
                return "Turn on \(off.name) first."
            }
            defaults.set(value == "on", forKey: key)
            return nil
        })
    }

    private static func choice(_ name: String, _ key: String, _ options: [String], _ about: String) -> Setting {
        let defaults = UserDefaults.standard
        return Setting(name: name, about: about, values: options.joined(separator: ", "),
                       get: { defaults.string(forKey: key) ?? options[0] },
                       set: { value in
            guard options.contains(value) else { return "\(name) is \(options.joined(separator: " or "))." }
            defaults.set(value, forKey: key)
            return nil
        })
    }

    private static let extraHashes = ["c4", "md5", "sha1", "sha256"]

    private static var allSettings: [Setting] {
        let defaults = UserDefaults.standard
        let reports = (key: Pref.makeReports, name: "reports"), thumbnails = (key: Pref.thumbnails, name: "thumbnails")
        return [
            choice("queue", Pref.queueMode, ["off", "single"], "Run transfers together, or one at a time"),
            Setting(name: "level", about: "Verification preset. Sets verify, second-read, reverify and extra-checksums",
                    values: "standard, maximum", get: {
                VerificationLevel.classify(.init(
                    verifyMode: defaults.string(forKey: Pref.verifyMode) ?? "full",
                    sourceReread: defaults.bool(forKey: Pref.sourceReread),
                    reverifyExisting: defaults.bool(forKey: Pref.reverifyExisting),
                    extraHashes: defaults.string(forKey: Pref.extraHashes) ?? "")).rawValue
            }, set: { value in
                guard let level = VerificationLevel(rawValue: value)?.values else {
                    return "level is standard or maximum. For a custom mix, change the settings one by one."
                }
                defaults.set(level.verifyMode, forKey: Pref.verifyMode)
                defaults.set(level.sourceReread, forKey: Pref.sourceReread)
                defaults.set(level.reverifyExisting, forKey: Pref.reverifyExisting)
                defaults.set(level.extraHashes, forKey: Pref.extraHashes)
                return nil
            }),
            choice("verify", Pref.verifyMode, ["full", "fast"], "Destination check. Fast mode checks size only"),
            toggle("second-read", Pref.sourceReread, false, "Read the card a second time"),
            toggle("reverify", Pref.reverifyExisting, false, "Read files from earlier offloads again"),
            Setting(name: "extra-checksums", about: "Extra checksums for the receipt",
                    values: "none, or a list of " + extraHashes.joined(separator: ","), get: {
                let value = defaults.string(forKey: Pref.extraHashes) ?? ""
                return value.isEmpty ? "none" : value
            }, set: { value in
                let names = value == "none" ? [] : Set(value.lowercased().split(separator: ",").map {
                    $0.trimmingCharacters(in: .whitespaces) })
                guard names.isSubset(of: extraHashes) else {
                    return "extra-checksums is none, or a list of \(extraHashes.joined(separator: ","))."
                }
                defaults.set(names.sorted().joined(separator: ","), forKey: Pref.extraHashes)
                return nil
            }),
            toggle("auto-eject", Pref.autoEjectWhenSafe, false, "Eject the card when it is SAFE TO CLEAR and has no empty clips"),
            Setting(name: "project", about: "Project name", values: "text, or none", get: {
                defaults.string(forKey: Pref.projectName) ?? ""
            }, set: { value in
                SettingActions.setProject(value == "none" ? "" : value)
                return nil
            }),
            Setting(name: "folder-template", about: "Folders above the card folder", values: "text, or none", get: {
                defaults.string(forKey: Pref.folderTemplate) ?? ""
            }, set: { value in
                let template = value == "none" ? "" : value
                if let reason = TemplateRenderer.validate(template, context: .organizePreview(
                    project: defaults.string(forKey: Pref.projectName) ?? "")) {
                    return reason.replacingOccurrences(of: " Fix it in Settings > Organize.", with: "")
                }
                defaults.set(template, forKey: Pref.folderTemplate)
                return nil
            }),
            toggle("reports", Pref.makeReports, true, "Create a report for each offload"),
            toggle("thumbnails", Pref.thumbnails, true, "Put clip thumbnails in reports", needs: [reports]),
            toggle("slate-first", Pref.slateFirst, false, "Start thumbnails at the first frame", needs: [reports, thumbnails]),
            toggle("open-report", Pref.openReportWhenDone, false, "Open the report when an offload finishes", needs: [reports]),
            toggle("auto-source", Pref.autoSourceOnMount, false, "Stage the next drive that mounts"),
            toggle("notify", Pref.notifyOnCompletion, true, "Notify when a transfer finishes"),
            toggle("sounds", Pref.soundEffects, true, "Sound effects"),
            toggle("haptics", Pref.haptics, true, "Trackpad haptics"),
            toggle("webhook", Pref.webhookEnabled, false, "Send a webhook when a transfer finishes"),
            Setting(name: "webhook-url", about: "Webhook URL. Enter its secret in Settings", values: "https URL, or none", get: {
                defaults.string(forKey: Pref.webhookURL) ?? ""
            }, set: { value in
                let url = value == "none" ? "" : value.trimmingCharacters(in: .whitespacesAndNewlines)
                if !url.isEmpty, case .failure(let error) = WebhookEndpointValidator.validate(urlString: url) {
                    return error.description
                }
                SettingActions.setWebhookURL(url, secret: KeychainWebhookSecretStore.shared.loadSecret() ?? "")
                return nil
            }),
            toggle("simple-view", Pref.simpleView, true, "Hide speed graphs and step detail"),
            choice("text-size", Pref.textScale, TextScale.allCases.map(\.rawValue), "Text size"),
            toggle("menu-bar", Pref.menuBarHUD, true, "Show transfers in the menu bar"),
            toggle("update-checks", Pref.checkForUpdates, true, "Check for updates daily"),
            Setting(name: "engine", about: "Engine folder", values: "folder, or packaged", get: {
                let path = (defaults.string(forKey: "engineRoot") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                return path.isEmpty ? "packaged" : path
            }, set: { value in
                guard value != "packaged" else {
                    defaults.set("", forKey: "engineRoot")
                    return nil
                }
                let path = (value as NSString).expandingTildeInPath
                guard path.hasPrefix("/"), isFolder(path) else { return "There is no folder at \(path)." }
                defaults.set(path, forKey: "engineRoot")
                return nil
            }),
        ]
    }

    private func settings(_ request: [String: Any]) -> [String: Any] {
        func describe(_ item: Setting) -> [String: Any] {
            ["name": item.name, "value": item.get(), "about": item.about, "values": item.values]
        }
        guard let name = string(request, "name") else { return ok("", ["settings": Self.allSettings.map(describe)]) }
        guard let item = Self.allSettings.first(where: { $0.name == name }) else {
            return refused("There is no setting named \"\(name)\". Settings: "
                + Self.allSettings.map(\.name).joined(separator: ", ") + ".")
        }
        guard let value = request["value"] as? String else { return ok("", ["settings": [describe(item)]]) }
        if let reason = item.set(value) { return refused(reason, ["settings": [describe(item)]]) }
        return ok("Set \(name) to \(item.get().isEmpty ? "none" : item.get()).", ["settings": [describe(item)]])
    }

    // MARK: - Queue and eject

    private func queue(_ model: AppModel, _ request: [String: Any]) -> [String: Any] {
        func reply(_ message: String) -> [String: Any] {
            ok(message, ["held": model.isDispatchPaused, "jobs": model.queuedJobs.map { job(model, $0) }])
        }
        /// A change to the queue, once job history has saved it.
        func changed(_ message: String) -> [String: Any] {
            guard let error = model.journalError else { return reply(message) }
            return refused("\(message) The change was not saved. \(error)",
                           ["jobs": model.queuedJobs.map { job(model, $0) }])
        }
        switch string(request, "action") ?? "list" {
        case "list": return reply(model.isDispatchPaused ? "The queue is on hold." : "The queue is running.")
        case "hold":
            model.pauseDispatch()
            return reply("The queue is on hold. Transfers already running continue.")
        case "release":
            model.resumeDispatch()
            return reply("The queue is running.")
        case let action where action == "earlier" || action == "later" || action == "remove":
            let job: Job
            switch resolveJob(model, request) {
            case .failure(let refusal): return refused(refusal.reason)
            case .success(let found): job = found
            }
            guard job.phase == .queued else { return refused("\(job.label) is not waiting in the queue.") }
            if action == "remove" {
                model.removeQueued(job: job)
                return changed("Removed \(job.label) from the queue.")
            }
            guard action == "earlier" ? model.moveQueuedEarlier(job: job) : model.moveQueuedLater(job: job) else {
                return refused("\(job.label) is already \(action == "earlier" ? "first" : "last") in the queue.")
            }
            return changed("Moved \(job.label) \(action).")
        case let action:
            return refused("Unknown queue action \"\(action)\". Use list, hold, release, earlier, later or remove.")
        }
    }

    private func ejectDumped(_ model: AppModel) async -> [String: Any] {
        let cards = model.dumpedCardVolumes
        guard !cards.isEmpty else { return refused("No offloaded card is ready to eject.") }
        model.ejectDumpedCards()
        let paths = Set(cards.map(\.path)), deadline = Date().addingTimeInterval(60)
        while !model.ejectingVolumePaths.isDisjoint(with: paths), Date() < deadline {
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
        let left = cards.filter { card in model.volumes.contains { $0.path == card.path } }
        guard left.isEmpty else {
            return refused("Still mounted: " + left.map { card in
                card.name + (model.ejectRefusal(for: card).map { " (\($0))" } ?? "")
            }.joined(separator: ", ") + ". Leave these connected.")
        }
        return ok("Ejected \(cards.map(\.name).joined(separator: ", ")).")
    }

    // MARK: - History and reports

    private func history(_ model: AppModel, _ request: [String: Any]) -> [String: Any] {
        let statuses: [String: JobHistoryStatusFilter] = [
            "all": .all, "safe": .safeToWipe, "verified": .verifiedOnly, "attention": .failedOrUnverified, "live": .live]
        let spans: [String: JobHistoryDateFilter] = [
            "all": .allTime, "today": .today, "24h": .last24Hours, "7d": .last7Days, "30d": .last30Days]
        let orders: [String: JobHistorySortOrder] = [
            "newest": .newestFirst, "oldest": .oldestFirst, "name": .labelAZ, "name-reversed": .labelZA, "size": .bytesLargest]
        guard let status = statuses[string(request, "status") ?? "all"] else {
            return refused("status is all, safe, verified, attention or live.")
        }
        guard var span = spans[string(request, "when") ?? "all"] else {
            return refused("when is all, today, 24h, 7d or 30d.")
        }
        guard let order = orders[string(request, "sort") ?? "newest"] else {
            return refused("sort is newest, oldest, name, name-reversed or size.")
        }
        var range: ClosedRange<Date>?
        if request["from"] != nil || request["to"] != nil {
            guard let from = Self.date(string(request, "from") ?? "1970-01-01"),
                  let to = Self.date(string(request, "to") ?? ShootContext.dateKey()) else {
                return refused("Use YYYY-MM-DD for dates.")
            }
            span = .custom
            range = JobHistoryDateFilter.customRange(from: from, to: to)
        }
        let jobs = JobHistoryFilterEngine.filterAndSort(
            jobs: model.jobs, query: request["search"] as? String ?? "", statusFilter: status,
            dateFilter: span, customDateRange: range, sortOrder: order)
        let count = "\(jobs.count) \(jobs.count == 1 ? "job" : "jobs")"
        guard let path = string(request, "csv") else { return ok("\(count).", ["jobs": jobs.map { job(model, $0) }]) }
        do {
            try HistoryExport.export(jobs: jobs, to: URL(fileURLWithPath: path), overwrite: flag(request, "overwrite"))
        } catch CSVExportError.fileAlreadyExists {
            return refused("\(path) already exists. Pass overwrite (--overwrite) to replace it.")
        } catch { return refused(error.localizedDescription) }
        return ok("Saved \(count) to \(path).", ["path": path])
    }

    private func wrapReport(_ model: AppModel, _ request: [String: Any]) async -> [String: Any] {
        guard let folder = string(request, "folder"), Self.isFolder(folder) else {
            return refused("Choose an existing folder for the report.")
        }
        var jobs: [Job] = []
        for key in request["jobs"] as? [String] ?? [] {
            switch resolveJob(model, ["job": key]) {
            case .failure(let refusal): return refused(refusal.reason)
            case .success(let found): if !jobs.contains(where: { $0 === found }) { jobs.append(found) }
            }
        }
        guard !jobs.isEmpty else { return refused("Name the cards for the report.") }
        let plan: WrapReportPlan
        switch WrapReportPlan.make(jobs) {
        case .failure(let error): return refused(error.message)
        case .success(let made): plan = made
        }
        let result = await withCheckedContinuation { done in
            WrapReportRunner.generate(receiptPaths: plan.receiptPaths, outputDirectory: URL(fileURLWithPath: folder),
                                      title: plan.title, enginePython: model.enginePython,
                                      engineRoot: model.engineRoot) { done.resume(returning: $0) }
        }
        switch result {
        case .failure(let error): return refused(error.localizedDescription)
        case .success(let report):
            var extra: [String: Any] = ["html": report.htmlPath, "cards": report.cards]
            if report.pdfGenerated, let pdf = report.pdfPath { extra["pdf"] = pdf }
            return ok(report.summary(skippedNote: plan.skippedNote) + ".", extra)
        }
    }

    private func newHistory(_ model: AppModel, _ request: [String: Any]) -> [String: Any] {
        guard let problem = model.journalError else { return refused("Job history is fine. There is nothing to replace.") }
        guard model.canQuarantineJournal else { return refused(problem) }
        guard flag(request, "confirm") else {
            return refused("\(problem) Start a new, empty job history? The old file is kept beside it. Old jobs can't be "
                + "used to eject or clear a card. Pass confirm (dumptruck-ctl new-history --confirm) to start it.",
                ["needs": "confirm"])
        }
        model.quarantineInvalidJournal()
        if let error = model.journalError { return refused(error) }
        return ok(model.journalQuarantineNotice ?? "A new job history is ready.")
    }

    // MARK: - Updates

    private func updateState(_ model: AppModel) -> [String: Any] {
        var out: [String: Any] = ["current": AppModel.runningVersion ?? ""]
        if let update = model.availableUpdate {
            out["available"] = update.version
            out["page"] = update.pageURL.absoluteString
        }
        switch model.updatePhase {
        case .idle: out["phase"] = "idle"
        case .checking: out["phase"] = "checking"
        case .downloading: out["phase"] = "downloading"
        case .verifying: out["phase"] = "verifying"
        case .cancelling: out["phase"] = "cancelling"
        case .ready: out["phase"] = "ready"
        case .failed(let reason):
            out["phase"] = "failed"
            out["error"] = reason
        }
        if let blocker = updateBlocker(model) { out["blocker"] = blocker }
        return out
    }

    private func updateBlocker(_ model: AppModel) -> String? {
        model.updateLocationIssue ?? model.updateBlocker(verifying: verification()?.isRunning == true)
    }

    private func update(_ model: AppModel, _ request: [String: Any]) async -> [String: Any] {
        func reply(_ message: String) -> [String: Any] {
            if case .failed(let reason) = model.updatePhase { return refused(reason, ["update": updateState(model)]) }
            return ok(message, ["update": updateState(model)])
        }
        func no(_ reason: String, _ extra: [String: Any] = [:]) -> [String: Any] {
            refused(reason, extra.merging(["update": updateState(model)]) { $1 })
        }
        let busy = "An update is being checked or downloaded, or is ready to install."
        switch string(request, "action") ?? "status" {
        case "status": return reply("")
        case "check":
            switch model.updatePhase {
            case .idle, .failed, .checking: break
            default: return no(busy)
            }
            model.checkForUpdates(userAsked: true)
            let deadline = Date().addingTimeInterval(30)
            while model.updatePhase == .checking, Date() < deadline {
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
            return reply(model.availableUpdate.map { "\($0.name) is available." }
                         ?? model.updateNotice ?? "The check is still running.")
        case "download":
            switch model.updatePhase {
            case .idle, .failed: break
            default: return no(busy)
            }
            guard let update = model.availableUpdate else {
                return no("No newer version is known. Run dumptruck-ctl update check first.")
            }
            let image = string(request, "image").map { URL(fileURLWithPath: $0) }
            if let reason = model.downloadRefusal(update, image: image) { return no(reason) }
            if let image, !FileManager.default.isReadableFile(atPath: image.path) {
                return no("Cannot read a disk image at \(image.path).")
            }
            model.downloadUpdate(from: image)
            return reply("Downloading and checking the update.")
        case "cancel":
            guard model.updateTask != nil || model.updatePhase == .ready else { return no("No update is in progress.") }
            model.cancelUpdate()
            return reply("Cancelled the update.")
        case "hide":
            guard let update = model.availableUpdate, model.updatePhase.canHide else { return no("There is no update notice to hide, or an update is in progress.") }
            model.hideAvailableUpdate()
            return reply("Hidden until a version newer than \(update.version) is out.")
        case "install":
            guard model.updatePhase == .ready else { return no("Download the update first.") }
            if let blocker = updateBlocker(model) { return no(blocker) }
            guard flag(request, "confirm") else {
                return no("Install the update? Dumptruck quits, installs it and opens again. "
                    + "Pass confirm (dumptruck-ctl update install --confirm) to install it.", ["needs": "confirm"])
            }
            model.installUpdate()
            return reply("Installing. Dumptruck quits and opens again.")
        case let action:
            return refused("Unknown update action \"\(action)\". Use status, check, download, cancel, hide or install.")
        }
    }
}
