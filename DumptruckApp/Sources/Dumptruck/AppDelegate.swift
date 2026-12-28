import AppKit
import SwiftUI
import UserNotifications

/// The About panel names the camera components the engine bundles, with the
/// versions the vendors want shown. ARRI's Partner Program asks for the
/// exact line "ARRI Image SDK Version X / ARRI MXF Library Version Y"; the
/// helper prints it from the headers it was built against, so the panel can
/// never drift from the runtime.
enum CameraComponents {
    /// Packaged apps record the version at build time. About must still
    /// show the credits when the operator declines the camera terms.
    static func arriLine(engineRoot: String, bundleResources: URL? = Bundle.main.resourceURL,
                         defaults: UserDefaults = .standard) -> String? {
        let helper = "\(engineRoot)/tools/arri-probe"
        guard FileManager.default.isExecutableFile(atPath: helper) else { return nil }
        if let file = bundleResources?.appendingPathComponent("legal/cameras/ARRI_VERSION.txt"),
           let text = try? String(contentsOf: file, encoding: .utf8),
           text.hasPrefix("ARRI Image SDK Version ") {
            return text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        // A development checkout can have a locally compiled helper.
        guard CameraComponentTerms.status(engineRoot: engineRoot, defaults: defaults,
                                          bundleResources: bundleResources) == .accepted else { return nil }
        return probeArriLine(helper: helper)
    }

    /// Uncached probe. The About panel runs on the main thread, so a hung
    /// helper is killed after `timeout` rather than freezing a running offload.
    static func probeArriLine(helper: String, timeout: TimeInterval = 2) -> String? {
        guard FileManager.default.isExecutableFile(atPath: helper) else { return nil }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: helper)
        p.arguments = ["--version"]
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = Pipe()
        let done = DispatchSemaphore(value: 0)
        p.terminationHandler = { _ in done.signal() }
        guard (try? p.run()) != nil else { return nil }
        try? pipe.fileHandleForWriting.close()
        if done.wait(timeout: .now() + timeout) == .timedOut {
            p.terminate()
            _ = Darwin.kill(p.processIdentifier, SIGKILL)
            return nil
        }
        // One short line, well under the pipe buffer, so the helper never
        // blocks on its write before exiting.
        let out = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        let line = out.trimmingCharacters(in: .whitespacesAndNewlines)
        guard p.terminationStatus == 0, line.hasPrefix("ARRI Image SDK Version") else { return nil }
        return line
    }

    static func creditsText(engineRoot: String) -> NSAttributedString {
        var lines: [String] = [
            "Camera media copy and verification for production.",
            "",
            "Camera components:",
        ]
        if let arri = arriLine(engineRoot: engineRoot) {
            lines.append(arri)
            lines.append("ARRI and ALEXA are trademarks of Arnold & Richter Cine Technik GmbH & Co. Betriebs KG. Uses JPEG XS licensed by Fraunhofer IIS.")
        } else {
            lines.append("ARRIRAW via a separately installed ARRI Reference Tool")
        }
        // Name only what this engine actually bundles. RED's SDK agreement
        // (section 2) forbids implying certification or a performance
        // guarantee, so the panel says so outright.
        let bundled = CameraComponentTerms.formatsPresent(engineRoot: engineRoot)
            .filter { $0 != "ARRI" }
        if !bundled.isEmpty {
            lines.append("\(ListFormatter.localizedString(byJoining: bundled)) runtimes, under the Dumptruck camera component terms.")
        }
        lines.append("No camera maker certifies Dumptruck or guarantees its performance.")
        lines.append("")
        lines.append("Third-party notices: Help > Licenses and Notices.")
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        return NSAttributedString(string: lines.joined(separator: "\n"), attributes: [
            .font: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize),
            .paragraphStyle: paragraph,
        ])
    }

    @MainActor
    static func showAboutPanel(engineRoot: String) {
        NSApp.orderFrontStandardAboutPanel(options: [
            .credits: creditsText(engineRoot: engineRoot),
        ])
        NSApp.activate(ignoringOtherApps: true)
    }
}

/// Quitting mid-transfer must be a decision, not an accident: an abandoned
/// engine child keeps writing with no owner, no eject interlock, and no
/// sleep assertion — and the job never seals manifests.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate,
                         @preconcurrency UNUserNotificationCenterDelegate {
    static weak var model: AppModel?
    /// Verify Old Copies runs outside AppModel's jobs, so Quit needs its own look.
    static weak var verification: ExistingVerificationModel?

    func applicationDidFinishLaunching(_ notification: Notification) {
        UNUserNotificationCenter.current().delegate = self
        // The agent's control socket (ControlInterface.swift). The window's
        // onAppear starts it too, whichever comes first with a model.
        if let model = Self.model { ControlChannel.start(model: model) }
        // macOS refuses Quit while a sheet is open, without a word: ⌘Q did
        // nothing with Job History up. Our sheets hold nothing that quitting
        // would lose, and applicationShouldTerminate still asks about
        // transfers. Open and Save panels keep the system's rule.
        NotificationCenter.default.addObserver(
            forName: NSWindow.willBeginSheetNotification, object: nil, queue: .main) { note in
            let parent = note.object as? NSWindow
            // The sheet is attached after this notification.
            DispatchQueue.main.async {
                for sheet in parent?.sheets ?? [] where !(sheet is NSSavePanel) {
                    sheet.preventsApplicationTerminationWhenModal = false
                }
            }
        }
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let action = response.actionIdentifier
        let userInfo = response.notification.request.content.userInfo
        let jobID = userInfo[CompletionNotification.jobIDKey] as? String
        let reportPath = userInfo[CompletionNotification.reportPathKey] as? String
        Task { @MainActor in
            let before = (Self.model?.lastEjectError, Self.model?.lastSetupError)
            Self.model?.handleNotificationAction(
                action, jobID: jobID, reportPath: reportPath)
            // A refusal shows only in the main window's strip. With that
            // window closed, ask the system to reopen the app, which brings
            // the main window back; never in a dev run with no .app bundle.
            if let model = Self.model,
               (model.lastEjectError != nil && model.lastEjectError != before.0)
                   || (model.lastSetupError != nil && model.lastSetupError != before.1),
               !NSApp.windows.contains(where: {
                   $0.isVisible && ($0.identifier?.rawValue.hasPrefix("main") ?? false)
               }),
               Bundle.main.bundleURL.pathExtension == "app" {
                NSWorkspace.shared.open(Bundle.main.bundleURL)
            }
            completionHandler()
        }
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        // Same one-sound rule as AppModel.notify: the truck clip already
        // played when effects are on, so the banner stays silent; with them
        // off, the system sound is the completion's only audible cue
        // (Joshua, 2026-09-28).
        var options: UNNotificationPresentationOptions = [.banner]
        if !UserDefaults.standard.bool(forKey: Pref.soundEffects) {
            options.insert(.sound)
        }
        completionHandler(options)
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if let model = Self.model, !model.mediaTasks.isEmpty {
            let alert = NSAlert()
            alert.messageText = "Shoot Day is still checking media"
            alert.informativeText = "Finish the check or stop it in Shoot Day before quitting."
            alert.addButton(withTitle: "Keep Running")
            alert.runModal()
            return .terminateCancel
        }
        if let model = Self.model, model.updateRelaunchRequested {
            return model.commitUpdateOnQuit(verifying: Self.verification?.isRunning == true)
                ? .terminateNow : .terminateCancel
        }
        if let model = Self.model, let worker = model.updateTask, model.updatePhase != .checking {
            model.cancelUpdate()
            Task { @MainActor in
                await worker.value
                sender.reply(toApplicationShouldTerminate: self.normalQuitDecision() == .terminateNow)
            }
            return .terminateLater
        }
        return normalQuitDecision()
    }

    private func normalQuitDecision() -> NSApplication.TerminateReply {
        // Same question the verify window asks before it closes: an
        // hours-long re-read must not end on a stray Command-Q.
        if let verification = Self.verification, verification.isRunning {
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "A check of old copies is still running"
            alert.informativeText = "The checksum re-read is still running. Quitting stops it "
                + "and leaves this folder unverified; you can run it again later."
            alert.addButton(withTitle: "Keep Verifying")
            alert.addButton(withTitle: "Quit Anyway")
            if alert.runModal() == .alertFirstButtonReturn { return .terminateCancel }
        }
        guard let model = Self.model,
              model.jobs.contains(where: { $0.isRunning }) else { return .terminateNow }
        // Queued cards have no engine and nothing copied: quitting costs a
        // re-queue, not a copy. The critical "mid-copy" alert over a queue
        // that never started cried wolf (Joshua, 2026-09-28).
        if !model.jobs.contains(where: { $0.isRunning && $0.phase != .queued }) {
            let queued = model.jobs.filter { $0.phase == .queued }.count
            let alert = NSAlert()
            alert.alertStyle = .informational
            alert.messageText = queued == 1
                ? "1 card is queued and hasn't started. Quit anyway?"
                : "\(queued) cards are queued and haven't started. Quit anyway?"
            alert.informativeText = "Nothing has been copied from them yet. When Dumptruck "
                + "reopens they are listed as never started; queue them again to offload."
            alert.addButton(withTitle: "Cancel")
            alert.addButton(withTitle: "Quit Anyway")
            if alert.runModal() == .alertFirstButtonReturn { return .terminateCancel }
            model.terminateAllEngines()
            return .terminateNow
        }
        // Relaunch restores a cut-off transfer as FAILED (restoreJob), so the
        // alert names that verdict, not a gentler one the card never shows.
        let copying = model.jobs.filter { $0.isRunning && $0.phase != .queued }.count
        let alert = NSAlert()
        alert.alertStyle = .critical
        alert.messageText = copying == 1
            ? "A transfer is still running"
            : "\(copying) transfers are still running"
        alert.informativeText = "Quitting stops the copy. Everything already verified stays "
            + "on the drives. The rest of "
            + (copying == 1 ? "the card needs another run, and until then it shows"
                            : "each card needs another run, and until then they show")
            + " as \(Job.Verdict.failed.displayLine)."
        alert.addButton(withTitle: "Keep Transferring")
        alert.addButton(withTitle: "Quit Anyway")
        if alert.runModal() == .alertFirstButtonReturn { return .terminateCancel }
        model.terminateAllEngines()
        return .terminateNow
    }

    func applicationWillTerminate(_ notification: Notification) {
        // Also covers a harmless in-flight inspection when no transfer was
        // running (applicationShouldTerminate returns immediately in that case).
        Self.model?.cancelUpdate()
        Self.verification?.cancelVerification()
        Self.model?.terminateAllEngines()
        ControlChannel.stop()
    }
}
