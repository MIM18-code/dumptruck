import AppKit
import SwiftUI
import UserNotifications



/// ⌥⌘J: collapse both rails to 56pt icon spines — the explicit,
/// operator-controlled answer to "the rails cost width on a laptop".
/// Never automatic; the interlock icons stay visible even collapsed.
struct FocusJobsCommand: View {
    @AppStorage("focusJobs") private var focusJobs = false

    var body: some View {
        Toggle("Focus on Jobs", isOn: $focusJobs)
            .keyboardShortcut("j", modifiers: [.option, .command])
    }
}

/// ⌥⌘S: the quick-offload view (tester request, 2026-11-03).
struct SimpleViewCommand: View {
    @AppStorage(Pref.simpleView) private var simpleView = true

    var body: some View {
        Toggle("Simple View", isOn: $simpleView)
            .keyboardShortcut("s", modifiers: [.option, .command])
    }
}

/// ⇧⌘V: Commands cannot read the environment directly, so the window
/// action lives in a small view, like HelpMenuCommand.
struct VerifyCustodyCommand: View {
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button("Verify Old Copies…") { openWindow(id: "verify") }
            .keyboardShortcut("v", modifiers: [.command, .shift])
    }
}

/// The arcade is a sheet on the workbench. Bring that window back first
/// when the operator invokes the command from another window.
struct DumpYardCommand: View {
    @ObservedObject var model: AppModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button("The Dump Yard") {
            openWindow(id: "main")
            DispatchQueue.main.async {
                guard !model.cameraTermsShown, !model.historyShown,
                      NSApp.mainWindow?.attachedSheet == nil else { return }
                model.arcadeShown = true
            }
        }
        .keyboardShortcut("y", modifiers: [.option, .command])
        .disabled(model.arcadeShown || model.cameraTermsShown || model.historyShown)
    }
}

/// A sheet of the main window, asked for from the menu bar. With that
/// window closed the flag alone showed nothing, so bring it back first.
struct MainWindowSheetCommand: View {
    let title: String
    // Not observed, like MainWindowMenuButton.
    let model: AppModel
    let sheet: ReferenceWritableKeyPath<AppModel, Bool>
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button(title) {
            openWindow(id: "main")
            NSApp.activate(ignoringOtherApps: true)
            DispatchQueue.main.async {
                // One sheet at a time: a second flag would stay set and
                // open its sheet later, out of nowhere.
                // The eject warning and preset sheets have no flag here.
                let main = NSApp.windows.first { $0.identifier?.rawValue.hasPrefix("main") ?? false }
                guard main?.attachedSheet == nil, !model.historyShown, !model.cameraTermsShown, !model.arcadeShown else { return }
                model[keyPath: sheet] = true
            }
        }
    }
}

struct ShootDayCommand: View {
    @Environment(\.openWindow) private var openWindow
    var body: some View {
        Button("Shoot Day…") { openWindow(id: "shoot") }
            .keyboardShortcut("d", modifiers: [.command, .shift])
    }
}

/// Refusals from these menu items land in the main window's error strip.
/// With that window closed or behind Settings, Batch or Verify, a refused
/// shortcut looked ignored, so a refusal brings the main window forward.
/// Only a refusal does: fronting it otherwise stole focus.
struct MainWindowMenuButton: View {
    let title: String
    // Not observed: the item shows no model state, and observing would
    // rebuild the menu on every progress tick.
    let model: AppModel
    let action: (AppModel) -> Void
    @Environment(\.openWindow) private var openWindow

    init(_ title: String, model: AppModel, action: @escaping (AppModel) -> Void) {
        self.title = title
        self.model = model
        self.action = action
    }

    var body: some View {
        Button(title) {
            let before = model.lastSetupError
            action(model)
            guard let now = model.lastSetupError else { return }
            let mainVisible = NSApp.windows.contains {
                $0.isVisible && ($0.identifier?.rawValue.hasPrefix("main") ?? false)
            }
            if now != before || !mainVisible {
                openWindow(id: "main")
                NSApp.activate(ignoringOtherApps: true)
            }
        }
    }
}

/// The batch window normally opens from ContentView's observer of
/// batchStagingOpenRequests, which does not exist with the main window
/// closed; the menu item opens it itself.
struct BatchSourcesMenuButton: View {
    let model: AppModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button("Batch Sources…") {
            let before = model.batchStagingOpenRequests
            model.chooseBatchSources()
            if model.batchStagingOpenRequests != before { openWindow(id: "batch") }
        }
    }
}

struct DumptruckCoreApplication: App {
    @StateObject private var model = AppModel()
    /// Owned by the app, not a view: the verify window can close and reopen
    /// on the same run, and the result reaches the workbench either way.
    @StateObject private var existingVerificationModel = ExistingVerificationModel()
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @AppStorage(Pref.menuBarHUD) private var menuBarHUD = true

    var body: some Scene {
        // A single-instance safety tool: one window, one state, never two
        // Start buttons over one job list.
        Window("Dumptruck", id: "main") {
            ContentView()
                .environmentObject(model)
                .frame(minWidth: 940, minHeight: 600)
                .onAppear {
                    AppDelegate.model = model
                    AppDelegate.verification = existingVerificationModel
                    // A check can start from the command line with the window closed.
                    existingVerificationModel.onSettled = { [weak model = model] folder, summary in
                        model?.recordLaterVerification(folder: folder, summary: summary)
                    }
                    ControlChannel.start(model: model)
                    model.checkForUpdatesIfDue()
                    if CameraComponentTerms.shouldAskAtLaunch(
                        CameraComponentTerms.status(engineRoot: model.engineRoot)) {
                        model.cameraTermsShown = true
                    }
                }
        }
        .defaultSize(width: 1280, height: 820)
        .windowResizability(.contentMinSize)
        .commands {
            CommandGroup(replacing: .appInfo) {
                Button("About Dumptruck") {
                    CameraComponents.showAboutPanel(engineRoot: model.engineRoot)
                }
                CheckForUpdatesButton(title: "Check for Updates…", model: model)
                if CameraComponentTerms.status(engineRoot: model.engineRoot) != .notApplicable {
                    MainWindowSheetCommand(title: "Camera Component Terms…", model: model, sheet: \.cameraTermsShown)
                }
            }
            // The setup actions had no menu items or shortcuts; the only way
            // in was the mouse (Joshua, 2026-09-28). ⌘R starts from
            // anywhere, including the card-name field, where plain Return
            // only ends the edit. Start explains itself when blocked.
            CommandGroup(replacing: .newItem) {
                MainWindowMenuButton("Choose Source Folder…", model: model) {
                    $0.chooseFolder(as: "source")
                }
                .keyboardShortcut("o", modifiers: [.command])
                MainWindowMenuButton("Choose Source Files…", model: model) {
                    $0.chooseSourceFiles()
                }
                .keyboardShortcut("o", modifiers: [.command, .option])
                MainWindowMenuButton("Choose Destination Folder…", model: model) {
                    $0.chooseDestinationFolder()
                }
                .keyboardShortcut("o", modifiers: [.command, .shift])
                BatchSourcesMenuButton(model: model)
                .keyboardShortcut("b", modifiers: [.command, .shift])
                Divider()
                VerifyCustodyCommand()
                Divider()
                // ⌘R, not ⌘Return: the Batch Sources window's Start owns
                // ⌘Return, and one chord must never mean two launches.
                MainWindowMenuButton("Start Offload", model: model) {
                    $0.startOrExplain()
                }
                .keyboardShortcut("r", modifiers: [.command])
                // One switch for every running transfer: with anything
                // paused it resumes, otherwise it pauses what can be paused.
                Button(model.pausedJobs.isEmpty ? "Pause Transfers" : "Resume Transfers") {
                    model.toggleAllPauses()
                }
                .keyboardShortcut("p", modifiers: [.command, .option])
                .disabled(model.pausedJobs.isEmpty && model.pausableJobs.isEmpty)
            }
            CommandGroup(after: .sidebar) {
                SimpleViewCommand()
                FocusJobsCommand()
            }
            CommandGroup(after: .windowArrangement) {
                DumpYardCommand(model: model)
            }
            CommandGroup(replacing: .importExport) {
                ShootDayCommand()
                MainWindowSheetCommand(title: "Job History & CSV Export…", model: model, sheet: \.historyShown)
                .keyboardShortcut("y", modifiers: [.command])
            }
            CommandGroup(replacing: .help) {
                HelpMenuCommand()
            }
        }

        // A window, not a sheet on the main window: a re-verify can run for
        // hours, and the sheet held the workbench modal the whole time
        // (Joshua, 2026-09-28). Closing it while a run is in flight asks
        // first (ExistingVerificationView).
        Window("Verify Old Copies", id: "verify") {
            ExistingVerificationView(model: existingVerificationModel)
                .environmentObject(model)
                .onAppear { AppDelegate.verification = existingVerificationModel }
                .textScaled()
        }
        .defaultSize(width: 760, height: 620)
        .windowResizability(.contentMinSize)

        Window("Shoot Day", id: "shoot") {
            ShootDayView(book: model.shootBook)
                .environmentObject(model)
                .textScaled()
                .frame(minWidth: 980, minHeight: 610)
        }
        .defaultSize(width: 1180, height: 745)
        .windowResizability(.contentMinSize)

        Window("Dumptruck Help", id: "help") {
            HelpGuideView()
                .textScaled()
        }
        .defaultSize(width: 680, height: 760)
        .windowResizability(.contentSize)

        // A window, not a sheet: the main window stays live underneath, so
        // the sources rail keeps taking drops while the list is up and each
        // card joins it. One instance, like the help window.
        Window("Batch Sources", id: "batch") {
            BatchSourceStagingView(stagingModel: model.batchStagingModel)
                .environmentObject(model)
                .textScaled()
        }
        .defaultSize(width: 760, height: 560)
        .windowResizability(.contentMinSize)

        Window("Software Update", id: "updates") {
            UpdateView(model: model, verification: existingVerificationModel)
                .textScaled()
        }
        .windowResizability(.contentSize)

        Settings {
            SettingsView(model: model)
        }

        MenuBarExtra(isInserted: $menuBarHUD) {
            MenuBarHUDView()
                .environmentObject(model)
                .textScaled()
                .environmentObject(model.hudTicker)
        } label: {
            MenuBarHUDLabel()
                .environmentObject(model)
                .environmentObject(model.hudTicker)
        }
        .menuBarExtraStyle(.window)
    }
}

package enum DumptruckApplication {
    @MainActor
    package static func main() {
        DumptruckCoreApplication.main()
    }
}
