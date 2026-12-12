import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Both manual entry points work with the main window closed. The model
/// joins an existing check and keeps any download or staged update intact.
struct CheckForUpdatesButton: View {
    let title: String
    let model: AppModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button(title) {
            openWindow(id: "updates")
            model.checkForUpdates(userAsked: true)
        }
    }
}

/// Closing this window leaves the work in AppModel. Only an explicit
/// Cancel or Discard abandons a download in this session.
struct UpdateView: View {
    @ObservedObject var model: AppModel
    @ObservedObject var verification: ExistingVerificationModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                if let icon = NSApp?.applicationIconImage {
                    Image(nsImage: icon)
                        .resizable().scaledToFit().frame(width: 52, height: 52)
                        .accessibilityHidden(true)
                }
                VStack(alignment: .leading, spacing: 3) {
                    Text("Dumptruck").font(.title2.weight(.semibold))
                    let edition = AppModel.isPrivateBuild ? "Private build" : "Public build"
                    Text(AppModel.runningVersion.map { "Version \($0) · \(edition)" } ?? edition)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if let update = model.availableUpdate, model.updatePhase != .checking {
                    Link("What's New", destination: update.pageURL)
                        .help("Read the release notes for \(update.name) on GitHub")
                }
            }
            Divider()
            status
        }
        .padding(20)
        .frame(width: 476)
        .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder
    private var status: some View {
        switch model.updatePhase {
        case .checking:
            progress("Checking for updates…")
        case .downloading:
            progress("Downloading the update…")
        case .verifying:
            progress("Verifying the update…")
        case .cancelling:
            HStack(spacing: 12) {
                ProgressView().controlSize(.small).accessibilityHidden(true)
                Text("Cancelling the update…").font(.headline)
            }
        case .ready:
            ready
        case .failed(let reason):
            Label(reason, systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(Semantics.warningText)
                .textSelection(.enabled)
            if let update = model.availableUpdate {
                offer(update, retry: true)
            } else {
                checkActions
            }
        case .idle:
            if let update = model.availableUpdate {
                offer(update, retry: false)
            } else {
                if let notice = model.updateNotice {
                    Label(notice, systemImage: "checkmark.circle").font(.headline)
                } else {
                    Text("Check GitHub for a newer version of Dumptruck.")
                }
                checkActions
            }
        }
    }

    private var checkActions: some View {
        HStack {
            Spacer()
            Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
            Button("Check Now") { model.checkForUpdates(userAsked: true) }
        }
    }

    private func progress(_ label: String) -> some View {
        HStack(spacing: 12) {
            ProgressView().controlSize(.small).accessibilityHidden(true)
            Text(label).font(.headline)
            Spacer()
            Button("Cancel") { model.cancelUpdate() }.keyboardShortcut(.cancelAction)
        }
    }

    @ViewBuilder
    private func offer(_ update: AvailableUpdate, retry: Bool) -> some View {
        Text("Dumptruck \(update.version) is available").font(.headline)
        if let issue = model.updateLocationIssue {
            Text(issue)
            checkActions
        } else if !AppModel.isPrivateBuild && (update.downloadURL == nil || update.digest == nil) {
            Text("A download with a checksum isn’t available yet. Check again later.")
            checkActions
        } else {
            VStack(alignment: .leading, spacing: 6) {
                Text("Download now and choose when to restart. Active and queued transfers stay uninterrupted.")
                if AppModel.isPrivateBuild {
                    Text("Private downloads require a signed-in GitHub CLI (gh) with access. You can also choose a private disk image.")
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
            HStack {
                if AppModel.isPrivateBuild {
                    Button("Choose Disk Image…") { chooseImage(for: update) }
                }
                Spacer()
                Button("Later") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(retry ? "Retry Download" : "Download Update") { model.downloadUpdate() }
                    .buttonStyle(.borderedProminent)
            }
        }
    }

    private var ready: some View {
        let blocker = model.updateLocationIssue ?? model.updateBlocker(verifying: verification.isRunning)
        return VStack(alignment: .leading, spacing: 14) {
            let version = model.availableUpdate.map { " \($0.version)" } ?? ""
            Label("Dumptruck\(version) is ready to install", systemImage: "checkmark.shield")
                .font(.headline)
            if let blocker {
                Label(blocker, systemImage: "pause.circle")
                    .foregroundStyle(Semantics.warningText)
            } else {
                Text("Dumptruck will quit, install the update and reopen.")
            }
            HStack {
                Button("Discard") { model.cancelUpdate() }
                    .help("Remove the staged update and keep the installed version")
                Spacer()
                Button("Later") { dismiss() }.keyboardShortcut(.cancelAction)
                // No default Return action. Installing must be a separate choice.
                Button("Install and Relaunch") { model.installUpdate() }
                    .buttonStyle(.borderedProminent)
                    .disabled(blocker != nil)
            }
        }
    }

    private func chooseImage(for update: AvailableUpdate) {
        guard let window = NSApp.keyWindow else { return }
        let panel = NSOpenPanel()
        panel.title = "Choose Private Dumptruck \(update.version) Disk Image"
        panel.prompt = "Verify"
        if let image = UTType(filenameExtension: "dmg") { panel.allowedContentTypes = [image] }
        panel.beginSheetModal(for: window) { response in
            guard response == .OK, let file = panel.url, model.availableUpdate == update else { return }
            model.downloadUpdate(from: file)
        }
    }
}
