import SwiftUI

// Every setting here toggles REAL engine or app behavior — no decoration.
// Keys are read by AppModel.start() and the mount/completion handlers.
enum Pref {
    static let verifyMode = "verifyMode"                 // "full" | "fast"
    static let queueMode = "queueMode"                   // "off" | "single"
    static let sourceReread = "sourceReread"             // Bool, default false
    static let reverifyExisting = "reverifyExisting"     // Bool, default false
    static let extraHashes = "extraHashes"               // comma list: md5,sha1,sha256,c4
    static let makeReports = "makeReports"               // Bool, default true
    static let thumbnails = "thumbnails"                 // Bool, default true
    static let slateFirst = "slateFirst"                 // Bool, default false
    static let openReportWhenDone = "openReportWhenDone" // Bool, default false
    static let autoSourceOnMount = "autoSourceOnMount"   // Bool, default false
    static let autoEjectWhenSafe = "autoEjectWhenSafe"   // Bool, default false
    static let notifyOnCompletion = "notifyOnCompletion" // Bool, default true
    static let webhookEnabled = "webhookEnabled"         // Bool, default false
    static let webhookURL = "webhookURL"                 // String, default ""
    /// The server the bearer secret was saved for ("https://host:443").
    /// Not secret; the secret itself stays in Keychain.
    static let webhookSecretOrigin = "webhookSecretOrigin" // String, default ""
    static let soundEffects = "soundEffects"             // Bool, default true — truck SFX
    static let haptics = "haptics"                       // Bool, default true — trackpad taps
    static let menuBarHUD = "menuBarHUD"                 // Bool, default true
    static let checkForUpdates = "checkForUpdates"       // Bool, default true
    static let lastUpdateCheck = "lastUpdateCheck"       // seconds since 1970
    static let skippedUpdateVersion = "skippedUpdateVersion"   // "0.6.1"
    static let folderTemplate = "folderTemplate"         // e.g. {Project}/Raws
    static let projectName = "projectName"
    static let projectRecents = "projectRecents"         // pipe-separated
    static let textScale = "textScale"                   // "standard" | "large" | "extraLarge"
    /// Display only: hides speed graphs, sealing steps, warning-only
    /// message lists and other detail a quick offload doesn't need. Never
    /// changes what is copied, verified or allowed (tester request,
    /// 2026-11-03). Views read it directly, so it stays out of `all`.
    static let simpleView = "simpleView"                 // Bool, default true

    /// Every preference the model or its gates read. AppModel republishes
    /// only when one of these actually changes value (see
    /// preferencesDidChange), never on the notification alone.
    static let all: [String] = [
        verifyMode, queueMode, sourceReread, reverifyExisting, extraHashes,
        makeReports, thumbnails, slateFirst, openReportWhenDone,
        autoSourceOnMount, autoEjectWhenSafe, notifyOnCompletion,
        webhookEnabled, webhookURL, soundEffects, haptics, menuBarHUD,
        folderTemplate, projectName, projectRecents, textScale, "engineRoot",
    ]
}

/// Setting changes that do more than store a value, shared by the Settings
/// window and `dumptruck-ctl`.
enum SettingActions {
    /// Saves the project name as it may appear in a folder, and lists it in
    /// the recent projects. Returns the saved name.
    @discardableResult
    static func setProject(_ raw: String, defaults: UserDefaults = .standard) -> String {
        let name = CardLabelRules.cleanedProject(raw)
        if defaults.string(forKey: Pref.projectName) ?? "" != name { defaults.set(name, forKey: Pref.projectName) }
        guard !name.isEmpty else { return name }
        let recents = (defaults.string(forKey: Pref.projectRecents) ?? "").split(separator: "|").map(String.init)
        defaults.set(([name] + recents.filter { !$0.isEmpty && $0 != name }).prefix(8).joined(separator: "|"),
                     forKey: Pref.projectRecents)
        return name
    }

    /// Saves the webhook URL and keeps the bearer secret with the server it
    /// was entered for. `secret` is the one saved in Keychain, or empty.
    static func setWebhookURL(_ raw: String, secret: String, defaults: UserDefaults = .standard) {
        func bindUnbound() {
            guard !secret.isEmpty, (defaults.string(forKey: Pref.webhookSecretOrigin) ?? "").isEmpty else { return }
            let url = defaults.string(forKey: Pref.webhookURL) ?? ""
            defaults.set(WebhookEndpointValidator.origin(of: url) ?? "", forKey: Pref.webhookSecretOrigin)
        }
        // An unbound secret (saved by 0.6.6) belongs to the URL it was used
        // with, so bind it before that URL changes. Binding only after would
        // hand the old token to the new host on an upgraded install.
        bindUnbound()
        defaults.set(raw.trimmingCharacters(in: .whitespacesAndNewlines), forKey: Pref.webhookURL)
        // A secret saved before any URL binds to the first one entered.
        bindUnbound()
    }

    /// Posts a sample payload marked TEST under the same rules as a real
    /// delivery, secret binding included.
    static func testWebhook(secret saved: String, defaults: UserDefaults = .standard) async -> (delivered: Bool, text: String) {
        let endpoint = defaults.string(forKey: Pref.webhookURL) ?? ""
        guard !endpoint.isEmpty else { return (false, "Enter a webhook URL first.") }
        let withheld = !saved.isEmpty && !WebhookEndpointValidator.secretAllowed(
            savedOrigin: defaults.string(forKey: Pref.webhookSecretOrigin) ?? "", endpoint: endpoint)
        switch await WebhookNotificationService.shared.deliver(
            payload: .test, endpointURLString: endpoint, bearerSecret: saved.isEmpty || withheld ? nil : saved) {
        case .delivered(let code):
            return (true, "Delivered (HTTP \(code))" + (withheld ? ", without the bearer secret." : "."))
        case .failed(let warning):
            return (false, warning)
        }
    }
}

/// One grouped-form row: a control with its explanatory caption attached, so
/// the grouped style doesn't split the caption into its own separated row.
@ViewBuilder
private func settingRow<Content: View>(caption: String,
                                       @ViewBuilder content: () -> Content) -> some View {
    VStack(alignment: .leading, spacing: 4) {
        content()
        Text(caption)
            .typeFont(.caption).foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}

struct SettingsView: View {
    let model: AppModel

    var body: some View {
        TabView {
            TransferSettings()
                .tabItem { Label("Transfers", systemImage: "arrow.left.arrow.right") }
            OrganizeSettings()
                .tabItem { Label("Organize", systemImage: "folder.badge.gearshape") }
            IngestPresetSettingsView()
                .tabItem { Label("Presets", systemImage: "bookmark") }
            ReportSettings()
                .tabItem { Label("Reports", systemImage: "doc.text.image") }
            CardSettings(model: model)
                .tabItem { Label("General", systemImage: "gearshape") }
            DisplaySettings()
                .tabItem { Label("Display", systemImage: "textformat.size") }
            EngineSettings()
                .tabItem { Label("Engine", systemImage: "gearshape.2") }
        }
        // Grouped forms scroll internally, so the window needs an explicit
        // height — without one each tab's ideal height collapses.
        .frame(width: 620, height: 560)
        .textScaled()
    }
}

// MARK: - Presets

private struct IngestPresetSettingsView: View {
    @ObservedObject private var store = IngestPresetStore.shared
    @State private var pendingDelete: IngestPreset?
    @State private var deleteError: String?

    var body: some View {
        Form {
            Text("Named presets save destination drives, the project name, and the transfer settings that travel with them. Applying one checks that those drives are mounted first; it never creates folders, starts a transfer, or marks a card safe.")
                .typeFont(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if let notice = store.storageNotice {
                Label(notice, systemImage: "exclamationmark.triangle.fill")
                    .typeFont(Typo.safety)
                    .foregroundStyle(Semantics.warningText)
                    .fixedSize(horizontal: false, vertical: true)
            }

            // A failed delete keeps the preset (the store rolls back) and says
            // why, as the destinations rail's Presets menu does; it used to be
            // discarded, so the row simply stayed with no explanation.
            if let deleteError {
                Label(deleteError, systemImage: "exclamationmark.triangle.fill")
                    .typeFont(Typo.safety)
                    .foregroundStyle(Semantics.warningText)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if store.presets.isEmpty {
                Label("No presets yet. To make one, set up your destinations in the main window, then choose Presets > Save Current as Preset.",
                      systemImage: "bookmark")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                ForEach(store.presets) { preset in
                    VStack(alignment: .leading, spacing: 3) {
                        HStack {
                            Text(preset.name)
                                .typeFont(.body.weight(.medium))
                            Spacer()
                            Button(role: .destructive) {
                                pendingDelete = preset
                            } label: {
                                Image(systemName: "trash")
                            }
                            .buttonStyle(HoverHighlightButtonStyle())
                            .help("Delete preset \(preset.name)")
                            .accessibilityLabel("Delete preset \(preset.name)")
                        }
                        Text("\(preset.settings.projectName.isEmpty ? "" : "\(preset.settings.projectName), ")\(preset.destinationAnchors.count) destination\(preset.destinationAnchors.count == 1 ? "" : "s"), \(preset.settings.verifyMode == "fast" ? "Fast (size check only, not verified)" : "Full verification"), \(preset.settings.queueMode == "single" ? "one at a time" : "all at once")")
                            .typeFont(.caption)
                            .foregroundStyle(.secondary)
                        if !preset.mirroredDestinationFolder.isEmpty {
                            Text("into …/\(preset.mirroredDestinationFolder)")
                                .typeFont(.caption.monospaced())
                                .foregroundStyle(.tertiary)
                                .lineLimit(1)
                        }
                    }
                    .padding(.vertical, 2)
                }
            }
        }
        .formStyle(.grouped)
        // One click on a bare trash icon used to delete a saved setup
        // outright (Joshua, 2026-09-28).
        .confirmationDialog(
            "Delete preset \"\(pendingDelete?.name ?? "")\"?",
            isPresented: Binding(
                get: { pendingDelete != nil },
                set: { if !$0 { pendingDelete = nil } }),
            presenting: pendingDelete
        ) { preset in
            Button("Delete Preset", role: .destructive) {
                deleteError = store.delete(id: preset.id)
                pendingDelete = nil
            }
            Button("Cancel", role: .cancel) { pendingDelete = nil }
        } message: { _ in
            Text("Its saved destinations and settings are removed. Drives and folders are not touched.")
        }
    }
}

// MARK: - Transfers

/// The two curated verification bundles plus Custom. Pure data, so the check
/// suite can pin exactly what each level sets — a preset that quietly
/// weakened verification would be a safety bug wearing a convenience label.
enum VerificationLevel: String, CaseIterable {
    case standard, maximum, custom

    struct Values: Equatable {
        var verifyMode: String
        var sourceReread: Bool
        var reverifyExisting: Bool
        var extraHashes: String
    }

    /// The working DIT bar: one card read, every destination byte read back
    /// and compared. A second card read doubles card time on slow cards.
    static let standardValues = Values(
        verifyMode: "full", sourceReread: false,
        reverifyExisting: false, extraHashes: "")
    /// Every check on: prior offloads re-read instead of trusted, and every
    /// extra checksum recorded alongside xxHash64.
    static let maximumValues = Values(
        verifyMode: "full", sourceReread: true,
        reverifyExisting: true, extraHashes: "c4,md5,sha1,sha256")

    static func classify(_ current: Values) -> VerificationLevel {
        if current == standardValues { return .standard }
        if current == maximumValues { return .maximum }
        return .custom
    }

    /// nil for .custom — selecting Custom changes nothing.
    var values: Values? {
        switch self {
        case .standard: return Self.standardValues
        case .maximum: return Self.maximumValues
        case .custom: return nil
        }
    }
}

private struct TransferSettings: View {
    @AppStorage(Pref.verifyMode) private var verifyMode = "full"
    @AppStorage(Pref.queueMode) private var queueMode = "off"
    @AppStorage(Pref.sourceReread) private var sourceReread = false
    @AppStorage(Pref.reverifyExisting) private var reverifyExisting = false
    @AppStorage(Pref.extraHashes) private var extraHashes = ""
    @AppStorage(Pref.autoEjectWhenSafe) private var autoEjectWhenSafe = false
    // Custom picked while the controls still match Standard or Maximum.
    // Shown as Custom with a caption, so the click is never silent; the
    // stored settings do not change until a control below does.
    @State private var customPicked = false

    private let hashOptions = ["md5", "sha1", "sha256", "c4"]

    var body: some View {
        Form {
            Section {
                settingRow(caption: "An archive can start during a transfer only when it uses separate local drives.") {
                    Picker("Queueing", selection: $queueMode) {
                        Text("Off: cards can run together").tag("off")
                        Text("One transfer at a time: cards and backups wait their turn").tag("single")
                    }
                    .pickerStyle(.radioGroup)
                }
            }

            Section {
                settingRow(caption: levelCaption) {
                    Picker("Verification preset", selection: verificationLevel) {
                        Text("Standard").tag(VerificationLevel.standard)
                        Text("Maximum").tag(VerificationLevel.maximum)
                        Text("Custom").tag(VerificationLevel.custom)
                    }
                    .pickerStyle(.segmented)
                    .help("One-click bundles for the individual verification controls below")
                }

                Picker("Destination check", selection: $verifyMode) {
                    Text("Full: every destination byte re-read and compared").tag("full")
                    Text("Fast: size check only, not verified").tag("fast")
                }
                .pickerStyle(.radioGroup)
                if verifyMode == "fast" {
                    Text("Fast copies aren't verified or written to ASC MHL manifests. A later full offload verifies them.")
                        .typeFont(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Section {
                settingRow(caption: "Catches a failing card or reader. Doubles the card time on slow cards.") {
                    Toggle("Read the card a second time",
                           isOn: $sourceReread)
                }
                settingRow(caption: "Needed for a topped-up card to be called safe to clear. Slower on big continuation cards; also use when a destination drive is suspect.") {
                    Toggle("Re-verify previously offloaded files instead of trusting saved history",
                           isOn: $reverifyExisting)
                }
            }

            Section {
                settingRow(caption: "xxHash64 always runs and is what manifests record. Extras ride along at no extra disk reads and are written to the per-file table in each offload's receipt JSON (Reports folder).") {
                    LabeledContent("Extra checksums") {
                        HStack {
                            ForEach(hashOptions, id: \.self) { h in
                                Toggle(h.uppercased(), isOn: bindingFor(h))
                                    .toggleStyle(.checkbox)
                            }
                        }
                    }
                }
            }

            Section {
                settingRow(caption: "A card with an empty clip stays mounted for inspection.") {
                    Toggle("Eject the card automatically when it's safe to clear",
                           isOn: $autoEjectWhenSafe)
                }
            }
        }
        .formStyle(.grouped)
        // A control edit that lands back on Standard or Maximum ends the
        // pending Custom pick.
        .onChange(of: classifiedLevel) { _, _ in customPicked = false }
    }

    private var classifiedLevel: VerificationLevel {
        VerificationLevel.classify(.init(
            verifyMode: verifyMode, sourceReread: sourceReread,
            reverifyExisting: reverifyExisting, extraHashes: extraHashes))
    }

    private var verificationLevel: Binding<VerificationLevel> {
        Binding(
            get: { customPicked ? .custom : classifiedLevel },
            set: { level in
                guard let v = level.values else {  // Custom: keep the toggles
                    customPicked = true
                    return
                }
                customPicked = false
                verifyMode = v.verifyMode
                sourceReread = v.sourceReread
                reverifyExisting = v.reverifyExisting
                extraHashes = v.extraHashes
            })
    }

    private var levelCaption: String {
        switch verificationLevel.wrappedValue {
        case .standard:
            return "The card read once and every copied byte read back and "
                + "compared. The right setting for nearly every offload."
        case .maximum:
            return "Also reads the card a second time, re-reads files offloaded "
                + "earlier and adds MD5, SHA-1, "
                + "SHA-256 and C4 to the receipt. The re-verify part is what "
                + "lets a topped-up card be called safe to clear."
        case .custom:
            if classifiedLevel != .custom {
                return "Nothing changed yet. Change any control below to build a custom mix."
            }
            return "Your own mix. Set the individual controls below."
        }
    }

    private func bindingFor(_ h: String) -> Binding<Bool> {
        Binding(
            get: { extraHashes.split(separator: ",").map(String.init).contains(h) },
            set: { on in
                var set = Set(extraHashes.split(separator: ",").map(String.init))
                if on { set.insert(h) } else { set.remove(h) }
                extraHashes = set.sorted().joined(separator: ",")
            })
    }
}

// MARK: - Organize

private struct OrganizeSettings: View {
    @AppStorage(Pref.folderTemplate) private var folderTemplate = "{Project}/Raws"
    @AppStorage(Pref.projectName) private var projectName = ""
    @AppStorage(Pref.projectRecents) private var projectRecents = ""
    @FocusState private var projectFocused: Bool

    private let tokens = [
        "{Project}", "{VolumeName}", "{CardLabel}", "{CameraFormat}", "{Reel}",
        "{Date}", "{YYYY}", "{MM}", "{DD}", "{JobID}"
    ]
    private var recents: [String] {
        projectRecents.split(separator: "|").map(String.init).filter { !$0.isEmpty }
    }

    var body: some View {
        Form {
            LabeledContent("Project") {
                HStack {
                    TextField("", text: $projectName, prompt: Text("PROJECT_NAME"))
                        .textFieldStyle(.roundedBorder)
                        .monospaced()
                        .frame(width: 220)
                        .focused($projectFocused)
                        .onSubmit { rememberProject() }
                        // Tabbing or clicking away saves it too: a name typed
                        // without Return never reached the recents menu.
                        .onChange(of: projectFocused) { _, focused in
                            if !focused { rememberProject() }
                        }
                    if !recents.isEmpty {
                        Menu {
                            ForEach(recents, id: \.self) { r in
                                Button(r) { projectName = r }
                            }
                        } label: { Image(systemName: "clock.arrow.circlepath") }
                        .menuStyle(.borderlessButton).hoverHighlight()
                        .fixedSize()
                        .help("Recent projects")
                        .accessibilityLabel("Recent projects")
                    }
                }
            }

            LabeledContent("Folder template") {
                TextField("", text: $folderTemplate, prompt: Text("{Project}/Raws"))
                    .textFieldStyle(.roundedBorder)
                    .monospaced()
                    .frame(width: 320)
            }
            settingRow(caption: "The card-name folder is always added last so top-ups find earlier copies. Card folders need to stay at the same path for top-ups to work, so avoid date tokens in the folder template.") {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        ForEach(tokens.prefix(5), id: \.self) { t in
                            Button(t) { folderTemplate += folderTemplate.isEmpty ? t : "/" + t }
                                .controlSize(.small)
                                .monospaced()
                        }
                    }
                    HStack(spacing: 6) {
                        ForEach(tokens.suffix(5), id: \.self) { t in
                            Button(t) { folderTemplate += folderTemplate.isEmpty ? t : "/" + t }
                                .controlSize(.small)
                                .monospaced()
                        }
                    }
                }
            }

            Section {
                LabeledContent("Preview") {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(preview)
                            .typeFont(.caption.monospaced())
                            .foregroundStyle(previewError == nil ? Color.secondary : Semantics.warningText)
                            .fixedSize(horizontal: false, vertical: true)
                        if let note = previewNote {
                            // A note, not a fault: no project name is fine.
                            Text(note)
                                .typeFont(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
    }

    private var preview: String {
        // Same inputs, same validation as an actual Start — the preview must
        // never show a path a real run would refuse or render differently.
        // The project is the saved value, empty included, so a template that
        // names {Project} previews the same path Start writes: without a
        // project name that segment is left out, and the note below says so.
        if let err = previewError {
            return "⚠︎ " + err
        }
        let ctx = TemplateContext.organizePreview(project: projectName)
        let rendered = TemplateRenderer.render(folderTemplate, context: ctx)
        return "<destination>/" + (rendered.isEmpty ? "" : rendered + "/") + "<CardName>/"
    }

    private var previewError: String? {
        // The pointer to this tab is redundant here; Start's message keeps it.
        TemplateRenderer.validate(folderTemplate,
                                  context: TemplateContext.organizePreview(project: projectName))?
            .replacingOccurrences(of: " Fix it in Settings > Organize.", with: "")
    }

    /// A blank project name is allowed; the preview still has to say the
    /// {Project} folder is missing so nobody is surprised at the drive.
    private var previewNote: String? {
        guard previewError == nil,
              TemplateRenderer.omitsProject(folderTemplate, project: projectName) else { return nil }
        return TemplateRenderer.projectOmittedNote
    }

    private func rememberProject() {
        SettingActions.setProject(projectName)
    }
}

// MARK: - Reports

private struct ReportSettings: View {
    @AppStorage(Pref.makeReports) private var makeReports = true
    @AppStorage(Pref.thumbnails) private var thumbnails = true
    @AppStorage(Pref.slateFirst) private var slateFirst = false
    @AppStorage(Pref.openReportWhenDone) private var openReportWhenDone = false

    var body: some View {
        Form {
            settingRow(caption: "Dumptruck saves a receipt on this Mac and in Reports at each destination. PDF reports need Chrome or Chromium in Applications. Large reports may be HTML only.") {
                Toggle("Create an HTML report and a PDF when available", isOn: $makeReports)
            }

            settingRow(caption: "Most clips show three frames. Camera RAW clips may show just one. The RED and Blackmagic RAW helpers can still decode a frame for metadata when thumbnails are off.") {
                Toggle("Include clip thumbnails in reports", isOn: $thumbnails)
                    .disabled(!makeReports)
            }
            settingRow(caption: "For three-frame previews, start at frame 0 to include the slate.") {
                Toggle("Use the first frame for slate logging", isOn: $slateFirst)
                    .disabled(!makeReports || !thumbnails)
            }
            Toggle("Open the report when the offload finishes", isOn: $openReportWhenDone)
                .disabled(!makeReports)
        }
        .formStyle(.grouped)
    }
}

// MARK: - Cards

private struct CardSettings: View {
    let model: AppModel
    @AppStorage(Pref.checkForUpdates) private var checkForUpdates = true
    @AppStorage(Pref.autoSourceOnMount) private var autoSourceOnMount = false
    @AppStorage(Pref.notifyOnCompletion) private var notifyOnCompletion = true
    @AppStorage(Pref.webhookEnabled) private var webhookEnabled = false
    @AppStorage(Pref.webhookURL) private var webhookURL = ""
    @AppStorage(Pref.webhookSecretOrigin) private var webhookSecretOrigin = ""
    @AppStorage(Pref.soundEffects) private var soundEffects = true
    @AppStorage(Pref.haptics) private var haptics = true
    // The URL field edits a draft, saved on Return, on leaving the field or
    // on closing Settings, so a job finishing mid-typing never posts to a
    // half-typed host.
    @State private var webhookURLDraft = ""
    @FocusState private var urlFocused: Bool
    // The secret is saved once, when editing ends, not per keystroke:
    // trimming each keystroke ate inner spaces, and a half-typed token
    // was live if a job finished mid-edit.
    @State private var bearerSecret = ""
    @State private var savedBearerSecret = ""
    @State private var secretEdited = false
    @FocusState private var secretFocused: Bool
    @State private var webhookSecretError: String?
    @State private var webhookTestResult: String?
    @State private var webhookTesting = false

    var body: some View {
        Form {
            Section {
                settingRow(caption: "The first drive that mounts while no source is selected, card or not, becomes the source and is inspected automatically. Transfers still require pressing Start.") {
                    Toggle("Auto-select a newly mounted volume as the source", isOn: $autoSourceOnMount)
                }
            }

            Section {
                Toggle("Notify when a transfer finishes", isOn: $notifyOnCompletion)
                Toggle("Truck sound effects (start / done / failed) and game sounds", isOn: $soundEffects)
                settingRow(caption: "Force Touch trackpads only. A plain mouse or an external trackpad without haptics feels nothing either way.") {
                    Toggle("Trackpad haptics (drops, blocked actions, milestones, verdicts)", isOn: $haptics)
                }
            }

            Section {
                settingRow(caption: "Sends a JSON payload when a transfer finishes: job name (usually the card name), verdict, phase and counts. Local paths and file names are never included.") {
                    Toggle("Remote HTTPS webhook notification", isOn: $webhookEnabled)
                }

                if webhookEnabled {
                    LabeledContent("Webhook URL") {
                        TextField("https://example.com/webhook", text: $webhookURLDraft)
                            .textFieldStyle(.roundedBorder)
                            .monospaced()
                            .frame(minWidth: 320)
                            .focused($urlFocused)
                            .onSubmit { commitWebhookURL() }
                            .onChange(of: urlFocused) { _, focused in
                                if !focused { commitWebhookURL() }
                            }
                            .onDisappear { commitWebhookURL() }
                    }
                    if let err = webhookValidationError {
                        Text("⚠︎ \(err)")
                            .typeFont(.caption)
                            .foregroundStyle(Semantics.warningText)
                    }
                    settingRow(caption: "Saved in the macOS Keychain, never in preferences, job history, or reports.") {
                        LabeledContent("Bearer secret (optional)") {
                            SecureField("Secret token stored in Keychain", text: $bearerSecret)
                                .textFieldStyle(.roundedBorder)
                                .monospaced()
                                .frame(minWidth: 320)
                                .focused($secretFocused)
                                .onChange(of: bearerSecret) { _, newValue in
                                    // A secret held back for another host shows as
                                    // empty, so anything typed there, the same token
                                    // included, is a fresh entry for the new host.
                                    if secretSavedForOtherHost != nil {
                                        if !newValue.isEmpty { secretEdited = true }
                                    } else if newValue != savedBearerSecret {
                                        secretEdited = true
                                    }
                                }
                                .onSubmit { commitBearerSecret() }
                                .onChange(of: secretFocused) { _, focused in
                                    if !focused { commitBearerSecret() }
                                }
                                // Also covers the webhook toggle turning off,
                                // which removes this field.
                                .onDisappear { commitBearerSecret() }
                        }
                    }
                    if let webhookSecretError {
                        Text("⚠︎ \(webhookSecretError)")
                            .typeFont(.caption)
                            .foregroundStyle(Semantics.warningText)
                    }
                    if let host = secretSavedForOtherHost {
                        Text("⚠︎ This secret was saved for \(host), so it is not sent to the new URL. Enter it again to use it here.")
                            .typeFont(.caption)
                            .foregroundStyle(Semantics.warningText)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    LabeledContent("") {
                        HStack {
                            Button("Send Test") { sendWebhookTest() }
                                .disabled(webhookTesting)
                            if let result = webhookTestResult {
                                Text(result)
                                    .typeFont(.caption)
                                    .foregroundStyle(result.hasPrefix("Delivered") ? Semantics.successText : Semantics.warningText)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                }
            }

            Section {
                settingRow(caption: "The daily check sends GitHub your Dumptruck version. It omits job and drive details. You choose when to download and install.") {
                    HStack {
                        Toggle("Check for updates daily", isOn: $checkForUpdates)
                        Spacer()
                        CheckForUpdatesButton(title: "Check Now", model: model)
                            .buttonStyle(.bordered)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .onAppear {
            webhookURLDraft = webhookURL
            savedBearerSecret = KeychainWebhookSecretStore.shared.loadSecret() ?? ""
            showSavedSecret()
            webhookSecretError = nil
        }
        // Changed from the command line: the field must not write the old URL
        // back. Watched here because the field is gone while webhooks are off.
        .onChange(of: webhookURL) { old, new in
            if webhookURLDraft.trimmingCharacters(in: .whitespacesAndNewlines) == old { webhookURLDraft = new }
        }
    }

    /// Shows the answer next to the button.
    private func sendWebhookTest() {
        commitWebhookURL()
        commitBearerSecret()
        webhookTesting = true
        webhookTestResult = "Sending…"
        Task { @MainActor in
            webhookTestResult = await SettingActions.testWebhook(secret: savedBearerSecret).text
            webhookTesting = false
        }
    }

    /// What the secret field shows when nobody is typing in it: the saved
    /// secret, or nothing while that secret is held back for another host.
    /// An empty field is what makes "enter it again" possible: retyping the
    /// same token into a prefilled field would change nothing.
    private func showSavedSecret() {
        guard !secretEdited else { return }
        bearerSecret = secretSavedForOtherHost == nil ? savedBearerSecret : ""
    }

    private func commitBearerSecret() {
        guard secretEdited else { return }
        secretEdited = false
        let trimmed = bearerSecret.trimmingCharacters(in: .whitespacesAndNewlines)
        // Typing in the empty field and erasing it again is a change of
        // mind, not a request to delete the other host's saved secret.
        if trimmed.isEmpty, secretSavedForOtherHost != nil {
            showSavedSecret()
            return
        }
        do {
            try KeychainWebhookSecretStore.shared.saveSecret(trimmed)
            savedBearerSecret = trimmed
            bearerSecret = trimmed
            webhookSecretError = nil
            bindSecretToURL()
        } catch {
            // Do not leave an unsaved token in the field: delivery reads
            // Keychain, so showing the failed edit would imply it is active.
            showSavedSecret()
            let reason = (error as? WebhookKeychainError)?.description ?? "macOS Keychain error"
            webhookSecretError = "Could not save the bearer secret. \(reason). " + (savedBearerSecret.isEmpty ? "Nothing was changed." : "The previous secret is still active.")
        }
    }

    private func commitWebhookURL() {
        let previous = webhookURL
        SettingActions.setWebhookURL(webhookURLDraft, secret: savedBearerSecret)
        if webhookURL != previous { webhookTestResult = nil }  // the last test was for the old URL
        showSavedSecret()
    }

    /// Record which server the saved secret belongs to; delivery sends it
    /// only there. Cleared along with the secret.
    private func bindSecretToURL() {
        webhookSecretOrigin = savedBearerSecret.isEmpty
            ? "" : (WebhookEndpointValidator.origin(of: webhookURL) ?? "")
    }

    /// The host the saved secret belongs to, when the saved URL points
    /// somewhere else. Delivery withholds the secret in that case.
    private var secretSavedForOtherHost: String? {
        guard !savedBearerSecret.isEmpty, !webhookSecretOrigin.isEmpty,
              WebhookEndpointValidator.origin(of: webhookURL) != nil,
              !WebhookEndpointValidator.secretAllowed(savedOrigin: webhookSecretOrigin, endpoint: webhookURL)
        else { return nil }
        return URLComponents(string: webhookSecretOrigin)?.host ?? webhookSecretOrigin
    }

    private var webhookValidationError: String? {
        let trimmed = webhookURLDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        switch WebhookEndpointValidator.validate(urlString: trimmed) {
        case .success:
            return nil
        case .failure(.emptyURL):
            return "Enter an https:// URL, or turn the webhook off."
        case .failure(let err):
            return err.description
        }
    }
}

// MARK: - Display

private struct DisplaySettings: View {
    @AppStorage(Pref.textScale) private var textScaleRaw = TextScale.standard.rawValue
    @AppStorage(Pref.menuBarHUD) private var menuBarHUD = true
    @AppStorage(Pref.simpleView) private var simpleView = true

    var body: some View {
        Form {
            Section {
                settingRow(caption: "Shows progress and the result, and hides speed graphs, per-step detail and minor notes. Copying and verification work the same either way. Also in the View menu.") {
                    Toggle("Simple view", isOn: $simpleView)
                }
            }
            Section {
                settingRow(caption: "Enlarges the text in every window. Push buttons and column widths stay the same, so long names may be cut short.") {
                    Picker("Text size", selection: $textScaleRaw) {
                        ForEach(TextScale.allCases) { s in Text(s.title).tag(s.rawValue) }
                    }
                    .pickerStyle(.radioGroup)
                }
            }
            Section {
                settingRow(caption: "Shows active jobs, their total speed, and the most urgent verdict. Clicking it opens Dumptruck.") {
                    Toggle("Show transfer status in the menu bar", isOn: $menuBarHUD)
                }
            }
        }
        .formStyle(.grouped)
    }
}

// MARK: - Engine

struct EngineSettings: View {
    // Blank means automatic. The field used to be pre-filled with the
    // resolved path, so any keystroke pinned that path as an override that
    // outlived the next upgrade.
    @AppStorage("engineRoot") private var engineRoot = ""
    @State private var testResult: String?

    var body: some View {
        Form {
            LabeledContent("Engine folder") {
                HStack {
                    TextField("Engine folder", text: $engineRoot,
                              prompt: Text("Automatic (engine packaged with the app)"))
                        .labelsHidden()
                        .textFieldStyle(.roundedBorder)
                        .monospaced()
                        .frame(minWidth: 320)
                    Button("Choose…") {
                        let panel = NSOpenPanel()
                        panel.canChooseDirectories = true
                        panel.canChooseFiles = false
                        if panel.runModal() == .OK, let path = panel.url?.path {
                            engineRoot = path
                        }
                    }
                }
            }
            LabeledContent("") {
                VStack(alignment: .leading, spacing: 4) {
                    Text("In use: \(EngineRootResolver.resolve())")
                        .typeFont(.caption.monospaced()).foregroundStyle(.secondary)
                        .lineLimit(2).truncationMode(.middle)
                    if !engineRoot.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        HStack {
                            Text("Overriding the packaged engine. Clear the field or press Use Packaged Engine to go back.")
                                .typeFont(.caption).foregroundStyle(Semantics.warningText)
                                .fixedSize(horizontal: false, vertical: true)
                            Button("Use Packaged Engine") { engineRoot = "" }
                        }
                    }
                }
            }
            LabeledContent("") {
                HStack {
                    Button("Test Engine") { testEngine() }
                    if let r = testResult {
                        Text(r).typeFont(.caption).foregroundStyle(
                            r == "Testing…" ? Color.secondary
                                : r.hasPrefix("OK") ? Semantics.successText : Semantics.dangerText)
                    }
                }
            }
            // Set once at launch, before Settings can open, so a plain read is
            // enough. Warning, not danger: it is about automation, not footage.
            if let socketError = ControlChannel.startError {
                LabeledContent("Agent control") {
                    Text("Off. dumptruck-ctl cannot reach this window (\(socketError)).")
                        .typeFont(.caption)
                        .foregroundStyle(Semantics.warningText)
                        .textSelection(.enabled)
                }
            }
        }
        .formStyle(.grouped)
        .onChange(of: engineRoot) { _, _ in testResult = nil }
    }

    private func testEngine() {
        testResult = "Testing…"
        let tested = engineRoot
        Task { @MainActor in
            let result = await Self.probe()
            if tested == engineRoot { testResult = result }
        }
    }

    /// Asks the engine the app actually runs, the override or the packaged
    /// one when the field is blank. A good answer starts with "OK".
    static func probe() async -> String {
        let engineRoot = EngineRootResolver.resolve()
        let python = "\(engineRoot)/.venv/bin/python"
        guard FileManager.default.fileExists(atPath: python) else { return "No engine at \(python)" }
        // Off the main thread: a slow .venv import beachballed the whole app
        // for the child's duration (round-24 finding).
        return await withCheckedContinuation { done in
            DispatchQueue.global(qos: .userInitiated).async {
                done.resume(returning: engineVersionProbe(engineRoot: engineRoot, python: python))
            }
        }
    }

    nonisolated private static func engineVersionProbe(engineRoot: String,
                                                       python: String) -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: python)
        p.arguments = ["-m", "dumptruck.cli", "--version"]
        p.currentDirectoryURL = URL(fileURLWithPath: engineRoot)
        p.environment = EngineRootResolver.processEnvironment(root: engineRoot)
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        do {
            try p.run()
            // Close the PARENT'S copy of the write end, or EOF never arrives
            // and readDataToEndOfFile blocks the main thread forever (Kimi K3
            // PR review F1). Read BEFORE waiting so a chatty child can never
            // deadlock against a full pipe buffer either.
            try? pipe.fileHandleForWriting.close()
            let out = String(data: pipe.fileHandleForReading.readDataToEndOfFile(),
                             encoding: .utf8) ?? ""
            p.waitUntilExit()
            let summary = out.trimmingCharacters(in: .whitespacesAndNewlines)
            // Exact parse of "(protocol N)" — a substring test accepted
            // "protocol 30" as protocol 3 (round-15 PR review finding 6).
            let reported: Int? = summary.range(
                of: #"\(protocol (\d+)\)"#, options: .regularExpression
            ).flatMap { r in
                Int(summary[r].dropFirst("(protocol ".count).dropLast())
            }
            if p.terminationStatus != 0 {
                return "Engine error: \(out.suffix(120))"
            } else if reported != EngineContract.protocolVersion {
                return "Engine mismatch: app requires protocol "
                    + "\(EngineContract.protocolVersion), engine reports "
                    + "\(reported.map(String.init) ?? "none")"
            } else {
                return "OK: \(summary)"
            }
        } catch {
            return "Launch failed: \(error.localizedDescription)"
        }
    }
}
