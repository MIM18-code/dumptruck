import AppKit
import Foundation

/// A release on the public repository that is newer than this build.
struct AvailableUpdate: Equatable {
    /// Dotted numbers only: "0.6.1".
    let version: String
    /// The release's own title: "Dumptruck 0.6.1 beta".
    let name: String
    let pageURL: URL
    let downloadURL: URL?
    var digest: String? = nil
}

enum UpdatePhase: Equatable {
    case idle, checking, downloading, verifying, cancelling, ready, failed(String)

    var canHide: Bool {
        switch self {
        case .idle, .failed: return true
        default: return false
        }
    }
}

/// The daily check reads only public metadata. Downloads and installation
/// are separate, explicit decisions, including for private builds.
enum UpdateCheck {
    static let releasesURL = URL(string: "https://api.github.com/repos/MIM18-code/dumptruck/releases?per_page=10")!
    /// At most one automatic check a day.
    static let interval: TimeInterval = 24 * 60 * 60
    private static let releasePathPrefix = "/MIM18-code/dumptruck/"

    /// The update request. The User-Agent is set by hand: URLSession's
    /// default adds the CFNetwork and Darwin versions, which would tell
    /// GitHub the macOS build. GitHub requires some User-Agent; this one
    /// names only the app.
    static func request(version: String) -> URLRequest {
        var request = URLRequest(url: releasesURL, timeoutInterval: 15)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("Dumptruck/\(version)", forHTTPHeaderField: "User-Agent")
        return request
    }

    static let noVersionNotice = "This build has no version number to compare."
    static let unreachableNotice = "Couldn't reach GitHub to check for a newer version."
    /// "v0.6.1-beta" and "0.6.1 beta" are both [0, 6, 1]. Nil for anything
    /// that does not start with dotted numbers.
    static func numbers(_ version: String) -> [Int]? {
        var text = version.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("v") || text.hasPrefix("V") { text.removeFirst() }
        let core = text.prefix { $0.isASCII && ($0.isNumber || $0 == ".") }
        let parts = core.split(separator: ".", omittingEmptySubsequences: false).map { Int($0) }
        guard !parts.isEmpty, parts.count <= 4, !parts.contains(nil) else { return nil }
        return parts.compactMap { $0 }
    }

    static func isNewer(_ candidate: String, than current: String) -> Bool {
        guard let a = numbers(candidate), let b = numbers(current) else { return false }
        for i in 0..<max(a.count, b.count) {
            let x = i < a.count ? a[i] : 0
            let y = i < b.count ? b[i] : 0
            if x != y { return x > y }
        }
        return false
    }

    /// The highest-numbered published release newer than `current`, from
    /// the API's JSON. Drafts are skipped; betas count, since every release
    /// so far is one. Links are kept only when they point at this project's
    /// own pages on github.com.
    static func newest(in data: Data, newerThan current: String) -> AvailableUpdate? {
        guard let list = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return nil }
        var best: AvailableUpdate?
        for release in list {
            if release["draft"] as? Bool == true { continue }
            guard let tag = release["tag_name"] as? String,
                  let parts = numbers(tag),
                  isNewer(tag, than: best?.version ?? current),
                  let page = ownLink(release["html_url"]) else { continue }
            let assets = release["assets"] as? [[String: Any]] ?? []
            let asset = assets.first { asset in
                guard let name = asset["name"] as? String else { return false }
                return name == "Dumptruck-\(tag.dropFirst())-arm64.dmg"
            }
            let dmg = ownLink(asset?["browser_download_url"])
            let digest = (asset?["digest"] as? String).flatMap { value -> String? in
                guard value.hasPrefix("sha256:") else { return nil }
                let hex = String(value.dropFirst(7)).lowercased()
                return hex.count == 64 && hex.allSatisfy { $0.isASCII && $0.isHexDigit } ? hex : nil
            }
            let title = (release["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            best = AvailableUpdate(
                version: parts.map(String.init).joined(separator: "."),
                name: (title?.isEmpty == false ? title : nil) ?? "Dumptruck \(tag)",
                pageURL: page, downloadURL: dmg, digest: digest)
        }
        return best
    }

    private static func ownLink(_ value: Any?) -> URL? {
        guard let text = value as? String, let url = URL(string: text),
              url.scheme == "https", url.host == "github.com",
              url.port == nil, url.user == nil, url.password == nil,
              url.path.hasPrefix(releasePathPrefix),
              // A browser resolves dot segments, encoded or not, and
              // "/MIM18-code/dumptruck/../../other" lands elsewhere.
              !url.pathComponents.contains(".."), !url.pathComponents.contains(".") else { return nil }
        return url
    }
}

extension AppModel {
    /// The running app's version. Nil outside an app bundle (the check
    /// suite), where nothing is ever compared or fetched.
    static var runningVersion: String? {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
    }

    /// True only in an app built by the private recipes, which write
    /// DumptruckChannel = private into Info.plist. False outside a bundle.
    static var isPrivateBuild: Bool {
        (Bundle.main.object(forInfoDictionaryKey: "DumptruckChannel") as? String) == "private"
    }

    /// The automatic check: once a day at most, and only when the operator
    /// has left it on. Called when the main window appears and from the
    /// model's 30-second timer, so an app left open keeps checking daily.
    /// It needs a bundle version, so a model built by the checks, which has
    /// none, makes no request.
    func checkForUpdatesIfDue(now: Date = Date()) {
        let defaults = UserDefaults.standard
        guard defaults.bool(forKey: Pref.checkForUpdates) else { return }
        switch updatePhase {
        case .idle, .failed: break
        default: return
        }
        let last = defaults.double(forKey: Pref.lastUpdateCheck)
        guard now.timeIntervalSince1970 - last >= UpdateCheck.interval,
              Self.runningVersion != nil else { return }
        // The attempt is recorded before the request, not after its answer:
        // a failed or slow check must not be repeated at every launch, and
        // a window that appears twice must not start two (Sol review).
        defaults.set(now.timeIntervalSince1970, forKey: Pref.lastUpdateCheck)
        checkForUpdates(userAsked: false)
    }

    /// Ask GitHub for the release list. A check the operator asked for
    /// always answers, including "you have the newest" and "couldn't reach
    /// GitHub"; the automatic one stays silent unless there is news.
    func checkForUpdates(userAsked: Bool) {
        switch updatePhase {
        case .checking:
            if userAsked { manualUpdateCheck = true }
            return
        case .idle, .failed: break
        default: return
        }
        guard let current = Self.runningVersion else {
            if userAsked { updatePhase = .failed(UpdateCheck.noVersionNotice) }
            return
        }
        let request = UpdateCheck.request(version: current)
        manualUpdateCheck = userAsked
        updateNotice = nil
        updatePhase = .checking
        updateTask = Task { @MainActor [weak self] in
            let session = URLSession(configuration: .ephemeral)
            defer { session.finishTasksAndInvalidate() }
            let response = try? await session.data(for: request)
            guard let self, !Task.isCancelled else { return }
            self.updateTask = nil
            self.updatePhase = .idle
            guard let (data, http) = response, (http as? HTTPURLResponse)?.statusCode == 200,
                  let rows = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]],
                  rows.contains(where: { $0["draft"] as? Bool != true && $0["tag_name"] is String })
            else {
                if self.manualUpdateCheck {
                    self.availableUpdate = nil
                    self.updatePhase = .failed(UpdateCheck.unreachableNotice)
                }
                return
            }
            self.applyUpdateCheck(UpdateCheck.newest(in: data, newerThan: current),
                                  current: current, userAsked: self.manualUpdateCheck)
        }
    }

    /// What a finished check shows. A version the operator hid stays hidden
    /// from the automatic check until a newer one is out; asking by hand
    /// shows it again.
    func applyUpdateCheck(_ update: AvailableUpdate?, current: String, userAsked: Bool) {
        if let update {
            let hidden = UserDefaults.standard.string(forKey: Pref.skippedUpdateVersion)
            if userAsked || hidden != update.version { availableUpdate = update }
            updateNotice = nil
        } else {
            availableUpdate = nil
            updateNotice = userAsked ? "Dumptruck \(current) is the newest version." : nil
        }
    }

    /// Hide this version's notice. The next version shows again.
    func hideAvailableUpdate() {
        guard updatePhase.canHide else { return }
        if let update = availableUpdate {
            UserDefaults.standard.set(update.version, forKey: Pref.skippedUpdateVersion)
        }
        availableUpdate = nil
        updatePhase = .idle
    }

    var updateLocationIssue: String? {
        let app = Bundle.main.bundleURL
        let resources = app.appendingPathComponent("Contents/Resources")
        if FileManager.default.fileExists(atPath: resources.appendingPathComponent("engine_root.txt").path) {
            return "This copy uses an external engine. Update it through its original installation method."
        }
        if app.pathComponents.contains("AppTranslocation") {
            return "macOS opened a read-only copy. Quit Dumptruck, drag the app from its disk image to Applications in Finder, then open it there."
        }
        let personal = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Applications/Dumptruck.app")
        guard app.path == "/Applications/Dumptruck.app" || app.path == personal.path else {
            return "Move Dumptruck to Applications, open it there and check again."
        }
        return nil
    }

    /// Why this build cannot take the update that way. Only a private build
    /// accepts a disk image; a public one needs a download with a checksum.
    func downloadRefusal(_ update: AvailableUpdate, image: URL? = nil) -> String? {
        if Self.isPrivateBuild { return nil }
        if image != nil { return "Only a private build can update from a disk image. Leave out --image to download the update." }
        return update.downloadURL == nil || update.digest == nil
            ? "A download with a checksum isn’t available yet. Check again later." : nil
    }

    func downloadUpdate(from localFile: URL? = nil) {
        switch updatePhase {
        case .idle, .failed: break
        default: return
        }
        guard let update = availableUpdate, let current = Self.runningVersion,
              UpdateCheck.isNewer(update.version, than: current) else { return }
        if let issue = updateLocationIssue ?? downloadRefusal(update, image: localFile) {
            updatePhase = .failed(issue)
            return
        }
        let app = Bundle.main.bundleURL
        let channel = Self.isPrivateBuild ? "private" : "public"
        var repo: String?
        if Self.isPrivateBuild, localFile == nil {
            guard let name = Bundle.main.object(forInfoDictionaryKey: "DumptruckUpdateRepository") as? String,
                  !name.isEmpty else {
                updatePhase = .failed("Choose a private disk image to update this copy.")
                return
            }
            repo = name
        }
        updatePhase = localFile == nil ? .downloading : .verifying
        updateTask = Task { @MainActor [weak self] in
            defer { if Task.isCancelled { self?.finishCancellation() } }
            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("dumptruck-update-" + UUID().uuidString)
            do {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                        attributes: [.posixPermissions: 0o700])
                defer { try? FileManager.default.removeItem(at: directory) }
                let image: URL
                if let localFile {
                    image = try await Task.detached(priority: .utility) {
                        try UpdateDownload.copyLocal(localFile, into: directory)
                    }.value
                } else {
                    image = try await UpdateDownload.fetch(update, privateRepo: repo, into: directory)
                }
                try Task.checkCancellation()
                self?.updatePhase = .verifying
                let staged = try await Task.detached(priority: .utility) {
                    try UpdateInstaller.stage(image: image, destination: app,
                                              version: update.version, channel: channel)
                }.value
                guard let self, !Task.isCancelled else { staged.discard(); return }
                self.stagedUpdate = staged
                self.updateTask = nil
                self.updatePhase = .ready
            } catch {
                guard let self, !Task.isCancelled else { return }
                self.updateTask = nil
                self.updatePhase = .failed(error.localizedDescription)
            }
        }
    }

    func cancelUpdate() {
        updateTask?.cancel()
        if updateTask != nil && updatePhase != .checking {
            // Staging and signature verification operate off the main actor.
            // Keep ownership until their mounts and scratch files are gone.
            updatePhase = .cancelling
            return
        }
        stagedUpdate?.discard()
        finishCancellation()
    }

    private func finishCancellation() {
        stagedUpdate = nil
        updateTask = nil
        updatePhase = .idle
    }

    func installUpdate() {
        guard updatePhase == .ready, let staged = stagedUpdate,
              updateBlocker(verifying: AppDelegate.verification?.isRunning == true) == nil else { return }
        updatePhase = .verifying
        updateTask = Task { @MainActor [weak self] in
            defer { if Task.isCancelled { self?.finishCancellation() } }
            let result = await Task.detached(priority: .userInitiated) {
                Result { try staged.revalidate() }
            }.value
            guard let self, !Task.isCancelled else { staged.discard(); return }
            self.updateTask = nil
            if case .failure(let error) = result {
                staged.discard()
                self.stagedUpdate = nil
                self.updatePhase = .failed(error.localizedDescription)
                return
            }
            self.updatePhase = .ready
            guard self.updateBlocker(verifying: AppDelegate.verification?.isRunning == true) == nil,
                  AppDelegate.model === self else { return }
            self.updateRelaunchRequested = true
            NSApp.terminate(nil)
            // Still here: the quit was refused. A later ordinary Quit must
            // not install the update.
            self.updateRelaunchRequested = false
        }
    }

    /// Invoked synchronously from applicationShouldTerminate. Never offer a
    /// "quit anyway" path for an update, even if the rest of the UI was idle.
    func commitUpdateOnQuit(verifying: Bool) -> Bool {
        updateRelaunchRequested = false
        guard let staged = stagedUpdate, updatePhase == .ready,
              updateBlocker(verifying: verifying) == nil, updateLocationIssue == nil else { return false }
        let relaunch = Process()
        relaunch.executableURL = URL(fileURLWithPath: "/bin/sh")
        // Pass paths as arguments. Only restart after the old process has
        // closed its journal and control socket.
        relaunch.arguments = ["-c", """
            while /bin/kill -0 "$1" 2>/dev/null; do /bin/sleep 0.2; done
            exec /usr/bin/open "$2"
            """, "relaunch", String(ProcessInfo.processInfo.processIdentifier), Bundle.main.bundleURL.path]
        relaunch.environment = ["PATH": "/usr/bin:/bin"]
        relaunch.standardInput = FileHandle.nullDevice
        relaunch.standardOutput = FileHandle.nullDevice
        relaunch.standardError = FileHandle.nullDevice
        do {
            try staged.install()
            do { try relaunch.run() }
            catch {
                try staged.rollback()
                throw error
            }
            staged.discard()
            stagedUpdate = nil
            return true
        } catch {
            staged.discard()
            stagedUpdate = nil
            updatePhase = .failed(error.localizedDescription)
            return false
        }
    }
}
