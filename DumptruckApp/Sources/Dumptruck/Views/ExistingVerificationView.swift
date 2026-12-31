import AppKit
import QuickLook
import SwiftUI

/// Read-only custody verification window. It deliberately uses VERIFIED/FAILED
/// evidence language and never renders SAFE TO WIPE, eject controls, or a Job
/// verdict: re-verifying a destination cannot prove that a source card is safe
/// to remove.
struct ExistingVerificationView: View {
    @ObservedObject var model: ExistingVerificationModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openWindow) private var openWindow
    @EnvironmentObject private var app: AppModel
    @State private var quickLookURL: URL?
    @State private var confirmStop = false
    @State private var closeOnceStopped = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            header
            folderSelection
            statusPanel
            if let summary = model.summary {
                evidencePanel(summary)
            }
            Spacer(minLength: 0)
            actionBar
        }
        .padding(24)
        .frame(minWidth: 720, minHeight: 520)
        .quickLookPreview($quickLookURL)
        // While a run is live the title-bar close button is off (⌘W then
        // beeps; the action bar says why), so the only way out is Close,
        // which asks first. Closing
        // used to cancel an hours-long re-read without a word (Joshua,
        // 2026-09-28).
        .background(CloseButtonLock(locked: model.isRunning))
        .confirmationDialog("Stop verification?", isPresented: $confirmStop,
                            titleVisibility: .visible) {
            Button("Stop and Close", role: .destructive) {
                // Close once the verifier has actually stopped: the window
                // stays up saying "Cancelling…" until then, and the close
                // button is unlocked again by the time it closes.
                closeOnceStopped = true
                model.cancelVerification()
            }
            Button("Keep Verifying", role: .cancel) {}
        } message: {
            Text("The checksum re-read is still running. Stopping it leaves this folder unverified; you can run it again later.")
        }
        .onChange(of: model.isRunning) { _, running in
            guard !running, closeOnceStopped else { return }
            closeOnceStopped = false
            // After this update pass, so the lock has lifted first.
            Task { @MainActor in dismiss() }
        }
        .onDisappear {
            // Closing the window is a live cancellation, never an abandoned
            // child process that keeps reading a removable drive.
            if model.isRunning { model.cancelVerification() }
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 5) {
            Label("Verify Old Copies", systemImage: "checkmark.shield")
                .typeFont(.title2.weight(.semibold))
            Text("Re-reads every file in a folder Dumptruck copied and compares it with the saved checksums.")
                .typeFont(.subheadline)
                .foregroundStyle(.secondary)
            Text("This verifies the selected card folder only. It never marks a source card safe to clear.")
                .typeFont(.subheadline)
                .foregroundStyle(.secondary)
        }
    }

    private var folderSelection: some View {
        GroupBox("Card folder on a destination") {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: "folder.fill")
                        .foregroundStyle(Semantics.destinationText)
                        .accessibilityHidden(true)
                    if let path = model.selectedFolderPath {
                        Text(path)
                            .typeFont(Typo.evidence.monospaced())
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityLabel("Selected folder path \(path)")
                    } else {
                        Text("No folder selected")
                            .foregroundStyle(.secondary)
                            .accessibilityLabel("No card folder selected")
                    }
                    Spacer(minLength: 0)
                }
                HStack {
                    Button("Choose Folder…") { model.chooseFolder() }
                        .accessibilityLabel("Choose a card folder on a destination")
                        .disabled(model.isRunning)
                        .help(model.isRunning ? "Available when the verification finishes or is cancelled" : "")
                    if model.selectedFolderPath != nil {
                        Button("Clear") { model.clearSelection() }
                            .buttonStyle(HoverHighlightButtonStyle())
                            .accessibilityLabel("Clear selected card folder")
                            .disabled(model.isRunning)
                            .help(model.isRunning ? "Available when the verification finishes or is cancelled" : "")
                    }
                }
                if model.isRunning {
                    Text("The folder is locked while verification runs.")
                        .typeFont(Typo.evidenceQuiet)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.top, 2)
        }
    }

    @ViewBuilder
    private var statusPanel: some View {
        GroupBox("Verification") {
            VStack(alignment: .leading, spacing: 9) {
                switch model.status {
                case .idle:
                    Label(model.selectedFolderPath == nil ? "Choose a card folder to verify" : "Ready to verify",
                          systemImage: "circle.dashed")
                        .foregroundStyle(.secondary)
                case .running, .cancelling:
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text(model.status == .cancelling
                             ? "Cancelling verification…"
                             : "Re-reading files…")
                            .typeFont(Typo.safety)
                    }
                    // No per-file progress exists, so a ticking clock is the
                    // only sign the re-read has not hung.
                    if let start = model.runStartedAt {
                        TimelineView(.periodic(from: start, by: 1)) { context in
                            Text("\(elapsedString(context.date.timeIntervalSince(start))) elapsed")
                                .typeFont(Typo.evidence.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    }
                    Text("Progress isn't shown file by file. The result appears when every file has been re-read. A full re-read takes about as long as the original copy; a 2 TB folder can take close to an hour.")
                        .typeFont(Typo.evidenceQuiet)
                        .foregroundStyle(.secondary)
                case .verified:
                    Label("VERIFIED", systemImage: "checkmark.seal.fill")
                        .typeFont(.headline.weight(.semibold))
                        .foregroundStyle(Semantics.successText)
                    if let summary = model.summary {
                        Text("\(summary.passed) file\(summary.passed == 1 ? "" : "s") matched on a checksum re-read in \(formatSeconds(summary.seconds)).")
                            .typeFont(Typo.evidence)
                        Text("Dumptruck bypassed the Mac's file cache.")
                            .typeFont(Typo.evidenceQuiet)
                            .foregroundStyle(Semantics.successText)
                    }
                case .failed:
                    // A cancelled check, or one that never started, found
                    // nothing wrong with the copy.
                    let checked = model.summary != nil
                    Label(checked ? "FAILED" : "NOT CHECKED",
                          systemImage: checked ? "exclamationmark.octagon.fill" : "exclamationmark.triangle.fill")
                        .typeFont(.headline.weight(.semibold))
                        .foregroundStyle(checked ? Semantics.dangerText : Semantics.warningText)
                    if let reason = model.failureReason {
                        Text(reason)
                            .typeFont(Typo.safetyBody)
                            .foregroundStyle(checked ? Semantics.dangerText : Semantics.warningText)
                            .textSelection(.enabled)
                    }
                    if !model.stderrText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        DisclosureGroup("Engine diagnostics") {
                            Text(model.stderrText)
                                .typeFont(Typo.evidence.monospaced())
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, 2)
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Verification status \(model.status == .failed && model.summary == nil ? "NOT CHECKED" : model.status.label)")
        }
    }

    private func evidencePanel(_ summary: ExistingVerificationSummary) -> some View {
        GroupBox("Results") {
            ScrollView {
                VStack(alignment: .leading, spacing: 11) {
                    HStack(spacing: 14) {
                        evidenceMetric("Passed", value: summary.passed,
                                       color: summary.failedCount == 0
                                       ? Semantics.successText : Semantics.warningText)
                        evidenceMetric("Failed", value: summary.failedCount,
                                       color: summary.failedCount == 0
                                       ? .secondary : Semantics.dangerText)
                        evidenceMetric("Missing", value: summary.missingCount,
                                       color: summary.missingCount == 0
                                       ? .secondary : Semantics.dangerText)
                        evidenceMetric("New", value: summary.newCount,
                                       color: summary.newCount == 0
                                       ? .secondary : Semantics.warningText)
                        evidenceMetric("Unverifiable", value: summary.unverifiableCount,
                                       color: summary.unverifiableCount == 0
                                       ? .secondary : Semantics.dangerText)
                    }

                    evidenceList(title: "Checksum failures", values: summary.failed,
                                 total: summary.failedCount)
                    evidenceList(title: "Missing files", values: summary.missing,
                                 total: summary.missingCount)
                    evidenceList(title: "Files not in the checksum list", values: summary.new,
                                 total: summary.newCount)
                    evidenceList(title: "Unverifiable files", values: summary.unverifiable,
                                 total: summary.unverifiableCount)
                    evidenceList(title: "Checksum list problems", values: summary.chainProblems,
                                 total: summary.chainProblemsCount)
                    emittedPaths(title: "Reports",
                                 values: summary.reportPaths)
                    emittedPaths(title: "Checksum lists",
                                 values: summary.custodyPaths)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 250)
        }
    }

    private func evidenceMetric(_ title: String, value: Int, color: Color) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("\(value)")
                .typeFont(.title3.weight(.semibold).monospacedDigit())
                .foregroundStyle(color)
            Text(title)
                .typeFont(Typo.evidenceQuiet)
                .foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(title): \(value)")
    }

    @ViewBuilder
    private func evidenceList(title: String, values: [String], total: Int) -> some View {
        if !values.isEmpty {
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .typeFont(Typo.safety)
                ForEach(Array(values.prefix(100)), id: \.self) { value in
                    Text(value)
                        .typeFont(Typo.evidence.monospaced())
                        .textSelection(.enabled)
                }
                // The engine sends only the first part of a very long list;
                // `total` is the true number.
                if total > min(values.count, 100) {
                    Text("… and \(total - min(values.count, 100)) more")
                        .typeFont(Typo.evidenceQuiet)
                        .foregroundStyle(.secondary)
                }
            }
            .foregroundStyle(Semantics.dangerText)
        }
    }

    @ViewBuilder
    private func emittedPaths(title: String, values: [String]) -> some View {
        if !values.isEmpty {
            VStack(alignment: .leading, spacing: 5) {
                Text(title)
                    .typeFont(Typo.safety)
                ForEach(values, id: \.self) { path in
                    HStack(spacing: 8) {
                        Text(path)
                            .typeFont(Typo.evidence.monospaced())
                            .textSelection(.enabled)
                            .lineLimit(2)
                        Spacer(minLength: 0)
                        Button("Open") { model.openEmittedPath(path) }
                            .buttonStyle(HoverHighlightButtonStyle())
                            .accessibilityLabel("Open \(path)")
                            .disabled(!FinderEvidenceActions.isSafeExistingPath(path))
                        Button("Quick Look") { quickLookURL = URL(fileURLWithPath: path) }
                            .buttonStyle(HoverHighlightButtonStyle())
                            .accessibilityLabel("Quick Look \(path)")
                            .disabled(!FinderEvidenceActions.isSafeExistingPath(path))
                        Button("Reveal") { model.revealEmittedPath(path) }
                            .buttonStyle(HoverHighlightButtonStyle())
                            .accessibilityLabel("Reveal \(path) in Finder")
                            .disabled(!FinderEvidenceActions.isSafeExistingPath(path))
                    }
                }
            }
            .foregroundStyle(.secondary)
        }
    }

    private var actionBar: some View {
        HStack {
            Button("Check a Drive…") {
                app.shootBook.section = .verify
                openWindow(id: "shoot")
            }.disabled(model.isRunning)
            Button("Close") {
                if model.status == .running { confirmStop = true } else { dismiss() }
            }
                .keyboardShortcut(.cancelAction)
                .help(model.status == .running ? "Asks before stopping the re-read" : "Close this window")
                .accessibilityLabel("Close Verify Old Copies")
            // The title-bar close button and ⌘W are off while a run is live;
            // say why here so they do not just beep. While cancelling, Close
            // closes at once, so it no longer asks.
            if model.isRunning {
                Text(model.status == .running
                     ? "This window can't be closed while verifying. Close asks before stopping the re-read."
                     : "Stopping the re-read. Click Close to close this window now.")
                    .typeFont(Typo.evidenceQuiet)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            if model.isRunning {
                Button("Cancel Verification") { model.cancelVerification() }
                    .buttonStyle(.bordered)
                    .accessibilityLabel("Cancel the running check")
            } else {
                Button("Verify Folder") { model.startVerification() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(model.selectedFolderPath == nil)
                    .accessibilityLabel("Re-check the selected folder against its saved checksums")
            }
        }
    }

    private func formatSeconds(_ seconds: Double) -> String {
        if seconds < 1 { return "less than 1 second" }
        return String(format: "%.1f seconds", seconds)
    }
}

/// Turns the hosting window's title-bar close button off while `locked`.
/// A disabled close button also refuses ⌘W (performClose beeps), and it
/// leaves SwiftUI's own window delegate alone, which replacing it would not.
private struct CloseButtonLock: NSViewRepresentable {
    let locked: Bool

    func makeNSView(context: Context) -> NSView { NSView() }

    func updateNSView(_ nsView: NSView, context: Context) {
        apply(to: nsView)
        // On the first pass the view may not be in its window yet.
        Task { @MainActor in apply(to: nsView) }
    }

    private func apply(to view: NSView) {
        view.window?.standardWindowButton(.closeButton)?.isEnabled = !locked
    }
}
