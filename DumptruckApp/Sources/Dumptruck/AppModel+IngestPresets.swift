import Foundation

/// Workflow convenience APIs for named ingest presets.  These methods are
/// intentionally separate from the transfer engine and verdict logic: a
/// preset can only rebuild the staging bench and UserDefaults settings; it
/// cannot create a job, grant eject authority, or manufacture a verdict.
@MainActor
extension AppModel {
    private var ingestPresetStore: IngestPresetStore { .shared }

    private var currentIngestPresetSettings: IngestPresetSettings {
        let defaults = UserDefaults.standard
        return IngestPresetSettings(
            folderTemplate: defaults.string(forKey: Pref.folderTemplate) ?? "",
            projectName: defaults.string(forKey: Pref.projectName) ?? "",
            verifyMode: defaults.string(forKey: Pref.verifyMode) ?? "full",
            sourceReread: defaults.bool(forKey: Pref.sourceReread),
            reverifyExisting: defaults.bool(forKey: Pref.reverifyExisting),
            extraHashes: defaults.string(forKey: Pref.extraHashes) ?? "",
            makeReports: defaults.object(forKey: Pref.makeReports) == nil
                || defaults.bool(forKey: Pref.makeReports),
            thumbnails: defaults.object(forKey: Pref.thumbnails) == nil
                || defaults.bool(forKey: Pref.thumbnails),
            slateFirst: defaults.bool(forKey: Pref.slateFirst),
            openReportWhenDone: defaults.bool(forKey: Pref.openReportWhenDone),
            queueMode: defaults.string(forKey: Pref.queueMode) ?? "off")
    }

    /// Save the current destination set and ingest settings.  Saving performs
    /// the same live endpoint checks as applying; a missing drive is an
    /// explicit refusal rather than a stale path silently entering a preset.
    /// A refusal is returned for the Save sheet to show beside its button. It
    /// is not copied into the main banner, which would outlive a Cancel.
    @discardableResult
    func saveCurrentIngestPreset(named name: String,
                                 confirmOverwrite: Bool = false) -> String? {
        refreshVolumes()
        let anchors = destinationAnchorsWithoutExtraFolders
        guard !anchors.isEmpty else {
            return "Add at least one destination before saving a preset."
        }
        if let error = validatePresetEndpoints(destinationAnchors: anchors,
                                               mirroredFolder: destinationFolderRelativePath) {
            return error
        }
        let settings = currentIngestPresetSettings
        let volumeName = sourcePath.map(LooseSourceStaging.templateVolumeName) ?? "CARD_VOLUME"
        let context = TemplateContext(
            project: settings.projectName,
            volumeName: volumeName,
            cardLabel: label.isEmpty ? "CARD_LABEL" : label,
            date: Date(),
            cameraFormat: presetValue(inspection?.formatName, "CAMERA_FORMAT").replacingOccurrences(of: "/", with: "-"),
            reel: presetValue(inspection?.reelName, "REEL"),
            jobID: "PRESET_JOB"
        )
        if let templateError = TemplateRenderer.validate(
            settings.folderTemplate,
            context: context) {
            return templateError
        }
        if let error = ingestPresetStore.upsert(
            name: name,
            destinationAnchors: anchors,
            mirroredDestinationFolder: destinationFolderRelativePath,
            extraFolders: exactDestinationRoots.filter { destinationPaths.contains($0) },
            extraFolderVolumeUUIDs: Dictionary(uniqueKeysWithValues:
                exactDestinationRoots.filter { destinationPaths.contains($0) }
                    .compactMap { extra in Self.volumeUUID(extra).map { (extra, $0) } }),
            settings: settings,
            confirmOverwrite: confirmOverwrite) {
            return error
        }
        rememberCurrentIngestDestinations()
        lastSetupError = nil
        return nil
    }

    /// A preset is saved and applied before a card is in, so a detail only a
    /// card can fill gets a stand-in, as the card name does.
    private func presetValue(_ value: String?, _ standIn: String) -> String {
        guard let value, !value.isEmpty, value != "?" else { return standIn }
        return value
    }

    /// Apply a complete preset after validating all live destination paths.
    /// No destination folder is created here and no transfer is started.
    @discardableResult
    func applyIngestPreset(_ preset: IngestPreset) -> String? {
        refreshVolumes()
        guard IngestPresetStore.validatePresets([preset]) == nil else {
            let message = "Preset \(preset.name) contains unsupported or unsafe values."
            lastSetupError = message
            return message
        }
        let settings = preset.settings
        let volumeName = sourcePath.map(LooseSourceStaging.templateVolumeName) ?? "CARD_VOLUME"
        let context = TemplateContext(
            project: settings.projectName,
            volumeName: volumeName,
            cardLabel: label.isEmpty ? "CARD_LABEL" : label,
            date: Date(),
            cameraFormat: presetValue(inspection?.formatName, "CAMERA_FORMAT").replacingOccurrences(of: "/", with: "-"),
            reel: presetValue(inspection?.reelName, "REEL"),
            jobID: "PRESET_JOB"
        )
        if let templateError = TemplateRenderer.validate(
            settings.folderTemplate,
            context: context) {
            lastSetupError = templateError
            return templateError
        }
        if let endpointError = validatePresetEndpoints(
            destinationAnchors: preset.destinationAnchors,
            mirroredFolder: preset.mirroredDestinationFolder) {
            lastSetupError = endpointError
            return endpointError
        }
        for anchor in preset.destinationAnchors
            where !preset.mirroredDestinationFolder.isEmpty {
            let projected = DestinationFolderProjection.project(
                root: anchor,
                mirroredFolder: preset.mirroredDestinationFolder,
                organizationFolder: "")
            if FileManager.default.fileExists(atPath: projected),
               (projected as NSString).resolvingSymlinksInPath != projected {
                let error = "Destination folder \(projected) is a symlink. Choose the real folder before applying this preset."
                lastSetupError = error
                return error
            }
        }

        // A preset supersedes an operator-staged historical retry. Clear the
        // retry context before installing the new settings so Start cannot
        // silently keep the old raw roots/organization path/verification
        // arguments while the UI displays this preset.
        clearMirroredDestinationFolder()

        // This is the only staging mutation. The helper deliberately stores
        // the anchor roots, not projected folders, so queued-job identity pins
        // and launch-time folder creation stay correct.
        installPresetDestinationSelection(
            anchors: preset.destinationAnchors,
            mirroredFolder: preset.mirroredDestinationFolder)
        for anchor in preset.destinationAnchors
            where !volumes.contains(where: { $0.path == anchor })
                && !folderEndpoints.contains(where: { $0.path == anchor }) {
            folderEndpoints.append(Endpoint(path: anchor, kind: .folder))
        }
        let defaults = UserDefaults.standard
        let oldProject = defaults.string(forKey: Pref.projectName) ?? ""
        let oldTemplate = defaults.string(forKey: Pref.folderTemplate) ?? ""
        let oldVerify = defaults.string(forKey: Pref.verifyMode) ?? "full"
        applyIngestPresetSettings(settings)
        let skipped = restorePresetExtraFolders(preset.extraFolders ?? [],
                                                anchors: preset.destinationAnchors,
                                                volumeUUIDs: preset.extraFolderVolumeUUIDs ?? [:])
        rememberCurrentIngestDestinations()
        // These are notes, not refusals: the preset applied. Saying what it
        // changed keeps a swapped project or Fast mode from being a surprise.
        let changeNote = Self.presetChangeNote(
            presetName: preset.name, settings: settings,
            oldProject: oldProject, oldTemplate: oldTemplate, oldVerify: oldVerify)
        let skippedNote = skipped.isEmpty ? nil
            : "Preset \(preset.name) applied without "
              + (skipped.count == 1 ? "an extra folder: " : "\(skipped.count) extra folders: ")
              + skipped.joined(separator: "; ")
        let notes = [changeNote, skippedNote].compactMap { $0 }
        lastSetupError = notes.isEmpty ? nil : notes.joined(separator: " ")
        objectWillChange.send()
        return nil
    }

    /// One line naming the project, folder template and verification changes a
    /// preset made, or nil when none of the three changed.
    static func presetChangeNote(presetName: String, settings: IngestPresetSettings,
                                 oldProject: String, oldTemplate: String,
                                 oldVerify: String) -> String? {
        var changes: [String] = []
        if settings.projectName != oldProject {
            changes.append("project is now \""
                + (settings.projectName.isEmpty ? "(none)" : settings.projectName) + "\"")
        }
        if settings.folderTemplate != oldTemplate {
            changes.append("folder template changed")
        }
        if settings.verifyMode != oldVerify {
            changes.append(settings.verifyMode == "fast"
                ? "verification is now Fast (size check only)"
                : "verification is now Full")
        }
        guard !changes.isEmpty else { return nil }
        return "Preset \(presetName) applied: " + changes.joined(separator: ", ") + "."
    }

    /// Re-adds each saved extra folder whose drive is mounted and whose
    /// folder still exists, through the same checks as the drive menu (no
    /// symlink, no nesting, inside its drive). Returns one line per folder
    /// left out, naming why.
    func restorePresetExtraFolders(_ extras: [String], anchors: [String],
                                   volumeUUIDs: [String: String] = [:]) -> [String] {
        var skipped: [String] = []
        let mounted = (FileManager.default.mountedVolumeURLs(
            includingResourceValuesForKeys: nil, options: []) ?? []).map(\.path)
        for extra in extras {
            let name = volumeRelativePath(extra)
            guard let anchor = anchors.first(where: {
                pathIsAtOrInsideLexically(extra, root: $0) && extra != $0 }) else {
                skipped.append("\(name) (its drive is not in this preset)")
                continue
            }
            if Self.destinationDriveIsGone(extra, mountedVolumePaths: mounted) {
                skipped.append("\(name) (drive not mounted)")
                continue
            }
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: extra, isDirectory: &isDir),
                  isDir.boolValue else {
                skipped.append("\(name) (folder not found)")
                continue
            }
            // No saved drive identity (some volumes report no UUID) means
            // a same-named replacement drive cannot be ruled out: skip it
            // with a note rather than restore it silently (Astra review of
            // d7ef3bc).
            guard let saved = volumeUUIDs[extra] else {
                skipped.append("\(name) (Dumptruck could not record which drive it was on; "
                               + "add it again from the drive's menu)")
                continue
            }
            if Self.volumeUUID(extra) != saved {
                skipped.append("\(name) (a different drive with the same name is mounted)")
                continue
            }
            let previousError = lastSetupError
            if !addExtraDestinationFolder(extra, onDrive: anchor) {
                skipped.append("\(name) (\(lastSetupError ?? "refused"))")
            }
            lastSetupError = previousError
        }
        return skipped
    }

    @discardableResult
    func applyIngestPreset(id: UUID) -> String? {
        guard let preset = ingestPresetStore.preset(id: id) else {
            let error = "That preset no longer exists."
            lastSetupError = error
            return error
        }
        return applyIngestPreset(preset)
    }

    /// Restore only the last destination set.  Current verification,
    /// organization, and queue settings remain untouched.
    @discardableResult
    func applyLastIngestDestinations() -> String? {
        refreshVolumes()
        guard let remembered = ingestPresetStore.lastDestinations else {
            let error = "No previous destinations are saved yet."
            lastSetupError = error
            return error
        }
        if let error = validatePresetEndpoints(
            destinationAnchors: remembered.destinationAnchors,
            mirroredFolder: remembered.mirroredDestinationFolder) {
            lastSetupError = error
            return error
        }
        // Restoring destinations is also a new staging choice. It must not
        // leave a historical retry armed behind the scenes.
        clearMirroredDestinationFolder()
        installPresetDestinationSelection(
            anchors: remembered.destinationAnchors,
            mirroredFolder: remembered.mirroredDestinationFolder)
        for anchor in remembered.destinationAnchors
            where !volumes.contains(where: { $0.path == anchor })
                && !folderEndpoints.contains(where: { $0.path == anchor }) {
            folderEndpoints.append(Endpoint(path: anchor, kind: .folder))
        }
        rememberCurrentIngestDestinations()
        lastSetupError = nil
        objectWillChange.send()
        return nil
    }

    /// Called by the destination rail whenever its selection changes.  The
    /// store retains the last non-empty set, including stale paths, so the
    /// next restore can explain which drive needs to be reinserted.
    func rememberCurrentIngestDestinations() {
        // Extra folders stay out of the remembered set: it restores drives
        // with the mirrored folder, which would misplace an exact folder.
        let anchors = destinationAnchorsWithoutExtraFolders
        guard !anchors.isEmpty else { return }
        _ = ingestPresetStore.rememberDestinations(
            anchors,
            mirroredFolder: destinationFolderRelativePath)
    }

    private func validatePresetEndpoints(destinationAnchors: [String],
                                         mirroredFolder: String) -> String? {
        let source = sourcePath
        let mountedRoots = volumes.map(\.path)
        if let error = IngestPresetEndpointValidator.validate(
            destinationAnchors: destinationAnchors,
            mirroredFolder: mirroredFolder,
            sourcePath: source,
            mountedRoots: mountedRoots) {
            return error
        }
        // A card waiting in the batch is a source too, same as when a
        // destination is picked by hand.
        for card in batchStagingModel.candidates.map(\.path) {
            if let anchor = destinationAnchors.first(where: {
                IngestPresetEndpointValidator.overlaps($0, card)
            }) {
                return "Preset destination \(endpointDisplayName(anchor)) overlaps the batch card \(endpointDisplayName(card)). Remove that card from the batch first."
            }
        }
        for job in jobs where job.isRunning {
            let occupied = [job.sourcePath] + job.destinations
            if destinationAnchors.contains(where: { candidate in
                occupied.contains { IngestPresetEndpointValidator.overlaps(candidate, $0) }
            }) {
                return "A preset destination overlaps the running transfer \(job.label). Wait for it to finish before changing destinations."
            }
        }
        return nil
    }

    private func applyIngestPresetSettings(_ settings: IngestPresetSettings) {
        let defaults = UserDefaults.standard
        defaults.set(settings.folderTemplate, forKey: Pref.folderTemplate)
        defaults.set(settings.projectName, forKey: Pref.projectName)
        defaults.set(settings.verifyMode, forKey: Pref.verifyMode)
        defaults.set(settings.sourceReread, forKey: Pref.sourceReread)
        defaults.set(settings.reverifyExisting, forKey: Pref.reverifyExisting)
        defaults.set(settings.extraHashes, forKey: Pref.extraHashes)
        defaults.set(settings.makeReports, forKey: Pref.makeReports)
        defaults.set(settings.thumbnails, forKey: Pref.thumbnails)
        defaults.set(settings.slateFirst, forKey: Pref.slateFirst)
        defaults.set(settings.openReportWhenDone, forKey: Pref.openReportWhenDone)
        defaults.set(settings.queueMode, forKey: Pref.queueMode)
        // AppModel already observes UserDefaults.didChangeNotification, but
        // send a local invalidation as well so Start's gate updates before a
        // sheet/menu animation completes.
        objectWillChange.send()
    }

}
