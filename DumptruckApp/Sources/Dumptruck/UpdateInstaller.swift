import Darwin
import Foundation
import Security

private struct InstallError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

/// A path alone must never be enough to authorize replacement or cleanup.
/// Keep the identity through a rename, which can change ctime.
private struct InstallIdentity: Equatable {
    let device: dev_t
    let inode: ino_t
    let created: timespec

    init(_ url: URL, directory: Bool = true, privateDirectory: Bool = false) throws {
        var s = stat()
        guard url.isFileURL, lstat(url.path, &s) == 0,
              (s.st_mode & S_IFMT) == (directory ? S_IFDIR : S_IFREG),
              !privateDirectory || (s.st_uid == geteuid() && s.st_mode & 0o077 == 0) else {
            throw InstallError("Dumptruck couldn't verify \(url.lastPathComponent). Check its location and permissions.")
        }
        device = s.st_dev
        inode = s.st_ino
        created = s.st_birthtimespec
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.device == rhs.device && lhs.inode == rhs.inode
            && lhs.created.tv_sec == rhs.created.tv_sec && lhs.created.tv_nsec == rhs.created.tv_nsec
    }
}

/// Hold the parent directories open across the last busy check. The swap
/// uses these descriptors, never a newly resolved path through a symlink.
final class InstallDirectory {
    let url: URL
    fileprivate let identity: InstallIdentity
    let fd: Int32
    let isPrivate: Bool

    init(_ url: URL, isPrivate: Bool = false) throws {
        self.url = url
        self.isPrivate = isPrivate
        identity = try InstallIdentity(url, privateDirectory: isPrivate)
        let handle = open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        var s = stat()
        guard handle >= 0, fstat(handle, &s) == 0,
              s.st_dev == identity.device, s.st_ino == identity.inode else {
            if handle >= 0 { close(handle) }
            throw InstallError("Use a real Applications folder, without links in the path.")
        }
        fd = handle
    }

    var isCurrent: Bool { (try? InstallIdentity(url, privateDirectory: isPrivate)) == identity }

    deinit { close(fd) }
}

/// Pin the bundle and the files that choose what runs. A change while the
/// main actor waits for a safe moment to restart cancels the installation.
private struct InstallBundle: Equatable {
    let directory: InstallIdentity
    let files: [FileStamp]

    struct FileStamp: Equatable {
        let identity: InstallIdentity
        let size: off_t
        let seconds: Int
        let nanos: Int

        init(_ url: URL) throws {
            identity = try InstallIdentity(url, directory: false)
            let fd = open(url.path, O_RDONLY | O_NOFOLLOW_ANY | O_CLOEXEC)
            guard fd >= 0 else { throw InstallError("A file in Dumptruck is unreadable or linked.") }
            defer { close(fd) }
            var s = stat()
            guard fstat(fd, &s) == 0, s.st_dev == identity.device, s.st_ino == identity.inode else {
                throw InstallError("A file in Dumptruck changed during the update.")
            }
            size = s.st_size
            seconds = s.st_ctimespec.tv_sec
            nanos = s.st_ctimespec.tv_nsec
        }
    }

    init(_ app: URL) throws {
        directory = try InstallIdentity(app)
        let contents = app.appendingPathComponent("Contents")
        var s = stat()
        guard lstat(contents.appendingPathComponent("Resources/engine_root.txt").path, &s) == -1,
              errno == ENOENT else {
            throw InstallError("This copy of Dumptruck uses an external engine. Update it with its original installer.")
        }
        files = try ["Info.plist", "MacOS/Dumptruck", "_CodeSignature/CodeResources",
                     "Resources/engine/.venv/bin/python", "Resources/engine/dumptruck/cli.py"]
            .map { try FileStamp(contents.appendingPathComponent($0)) }
    }
}

enum UpdateInstaller {
    private static let bundleID = "tv.mindinmotion.dumptruck"
    private static let developerID = """
    anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] and \
    certificate leaf[field.1.2.840.113635.100.6.1.13] and \
    certificate leaf[subject.OU] = "85WTP4UYP2" and notarized
    """

    /// macOS commonly gives us /var/folders via NSTemporaryDirectory.
    /// Foundation's resolvingSymlinksInPath can turn /private/var back
    /// into /var. Keep the physical spelling for O_NOFOLLOW_ANY, and
    /// require it to name the same private directory we created.
    static func imageDirectory(_ folder: URL) throws -> InstallDirectory {
        let expected = try InstallIdentity(folder, privateDirectory: true)
        guard let physical = realpath(folder.path, nil) else {
            throw InstallError("Couldn't locate the temporary update folder.")
        }
        defer { free(physical) }
        let canonical = URL(fileURLWithFileSystemRepresentation: physical, isDirectory: true, relativeTo: nil)
        let pinned = try InstallDirectory(canonical, isPrivate: true)
        guard pinned.identity == expected else {
            throw InstallError("The temporary update folder changed. Download the update again.")
        }
        return pinned
    }

    /// Both the downloaded image and any user-selected image must be in a
    /// fresh private folder. The caller owns that folder and the image.
    static func stage(image: URL, destination: URL, version: String, channel: String) throws -> StagedUpdate {
        guard ["public", "private"].contains(channel), destination.lastPathComponent == "Dumptruck.app",
              let expected = parts(version) else {
            throw InstallError("Check the update version and the location of Dumptruck.app.")
        }
        let parent = try InstallDirectory(destination.deletingLastPathComponent())
        let original = try InstallBundle(destination)
        let current = try verifyApp(destination, channel: channel)
        guard current.parts.lexicographicallyPrecedes(expected) else {
            throw InstallError("This update must be newer than the installed copy of Dumptruck.")
        }

        let directory = try imageDirectory(image.deletingLastPathComponent())
        let file = directory.url.appendingPathComponent(image.lastPathComponent)
        let imageStamp = try InstallBundle.FileStamp(file)
        try verifyImage(file, version: version, channel: channel)
        guard directory.isCurrent, try InstallBundle.FileStamp(file) == imageStamp, parent.isCurrent else {
            throw InstallError("The disk image or Applications folder changed during verification.")
        }

        let name = ".Dumptruck-update-" + UUID().uuidString
        guard mkdirat(parent.fd, name, 0o700) == 0 else {
            throw InstallError("Dumptruck can't write to this Applications folder. Install the update manually.")
        }
        let work = try InstallDirectory(parent.url.appendingPathComponent(name), isPrivate: true)
        let staged = work.url.appendingPathComponent("Dumptruck.app")
        var ready = false
        defer {
            if !ready && parent.isCurrent && work.isCurrent {
                try? FileManager.default.removeItem(at: work.url)
            }
        }
        try copyFromImage(file, to: staged)
        let replacement = try InstallBundle(staged)
        let incoming = try verifyApp(staged, channel: channel)
        guard incoming.parts == expected, incoming.build > current.build else {
            throw InstallError("The app in this disk image doesn't match the expected newer version.")
        }
        guard parent.isCurrent, work.isCurrent, try InstallBundle(destination) == original,
              try InstallBundle(staged) == replacement else {
            throw InstallError("Dumptruck changed while the update was being checked. Try again.")
        }
        ready = true
        return StagedUpdate(parent: parent, work: work, original: original,
                            replacement: replacement, channel: channel, expected: incoming)
    }

    private static func parts(_ text: String) -> [Int]? {
        let fields = text.split(separator: ".", omittingEmptySubsequences: false)
        let values = fields.compactMap { Int($0) }
        guard values.count == 3, values.allSatisfy({ $0 >= 0 }),
              values.map(String.init).joined(separator: ".") == text else { return nil }
        return values
    }

    private static func verifyImage(_ url: URL, version: String, channel: String) throws {
        let failure = "This isn't a signed and notarized Dumptruck \(version) disk image for the \(channel) build."
        try run("/usr/bin/codesign", ["--verify", "--strict", "-R=" + developerID, url.path], failure)
        // The file can be renamed by the release site or the operator.
        // Its signed identifier still names the product and build recipe.
        var code: SecStaticCode?
        var details: CFDictionary?
        let recipe = channel == "public" ? "candidate" : "private"
        let prefix = "Dumptruck-\(version)-arm64-\(recipe)-"
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code,
              SecCodeCopySigningInformation(code, [], &details) == errSecSuccess,
              let identifier = (details as? [String: Any])?[kSecCodeInfoIdentifier as String] as? String,
              identifier.hasPrefix(prefix),
              identifier.dropFirst(prefix.count).range(of: "^[0-9]{8}-[0-9]{6}$", options: .regularExpression) != nil
        else { throw InstallError(failure) }
        try run("/usr/sbin/spctl", ["--assess", "--type", "open", "--context",
                                   "context:primary-signature", url.path], failure)
    }

    fileprivate static func verifyApp(_ url: URL, channel: String) throws -> (parts: [Int], build: Int) {
        let failure = "macOS couldn't verify the signature and notarization of Dumptruck.app."
        let requirement = "identifier \"\(bundleID)\" and " + developerID
        try run("/usr/bin/codesign", ["--verify", "--deep", "--strict", "-R=" + requirement, url.path], failure)
        try run("/usr/sbin/spctl", ["--assess", "--type", "execute", url.path], failure)
        // Read the sealed plist directly. Bundle caches by URL across swaps.
        let data = try Data(contentsOf: url.appendingPathComponent("Contents/Info.plist"))
        guard let info = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              info["CFBundleIdentifier"] as? String == bundleID,
              info["CFBundleExecutable"] as? String == "Dumptruck",
              info["CFBundlePackageType"] as? String == "APPL",
              info["DumptruckChannel"] as? String == channel,
              let version = info["CFBundleShortVersionString"] as? String, let parts = parts(version),
              let rawBuild = info["CFBundleVersion"] as? String, let build = Int(rawBuild), build > 0
        else { throw InstallError("Choose a Dumptruck disk image for the \(channel) build.") }
        return (parts, build)
    }

    private static func copyFromImage(_ file: URL, to staged: URL) throws {
        let mount = file.deletingLastPathComponent().appendingPathComponent("mount-" + UUID().uuidString)
        let failure = "Couldn't open the update disk image. Download it again."
        guard mkdir(mount.path, 0o700) == 0 else { throw InstallError(failure) }
        defer { rmdir(mount.path) }
        let empty = try InstallIdentity(mount)
        var detached = false
        defer {
            if !detached, let mounted = try? InstallIdentity(mount), mounted.device != empty.device {
                try? run("/usr/bin/hdiutil", ["detach", "-force", mount.path], failure)
            }
        }
        try run("/usr/bin/hdiutil", ["attach", "-readonly", "-nobrowse", "-noautoopen",
                                    "-mountpoint", mount.path, file.path], failure)
        var fs = statfs()
        guard try InstallIdentity(mount).device != empty.device, statfs(mount.path, &fs) == 0,
              fs.f_flags & UInt32(MNT_RDONLY) != 0 else { throw InstallError(failure) }
        let source = mount.appendingPathComponent("Dumptruck.app")
        _ = try InstallBundle(source)
        try run("/usr/bin/ditto", [source.path, staged.path],
                "Couldn't copy the update. Check free space and permissions in Applications.")
        try run("/usr/bin/hdiutil", ["detach", mount.path], "Couldn't eject the update disk image.")
        detached = true
    }

    private static func run(_ tool: String, _ arguments: [String], _ failure: String) throws {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: tool)
        task.arguments = arguments
        task.standardInput = FileHandle.nullDevice
        task.standardOutput = FileHandle.nullDevice
        task.standardError = FileHandle.nullDevice
        do { try task.run() } catch { throw InstallError(failure) }
        task.waitUntilExit()
        guard task.terminationReason == .exit, task.terminationStatus == 0 else { throw InstallError(failure) }
    }
}

/// Stage off the main actor. Install only after the caller's final idle
/// check. If arming relaunch fails, roll back before discarding the update.
final class StagedUpdate: @unchecked Sendable {
    private let parent: InstallDirectory
    private let work: InstallDirectory
    private let original: InstallBundle
    private let replacement: InstallBundle
    private let channel: String
    private let expected: (parts: [Int], build: Int)
    private enum State { case ready, installed, rolledBack, preserved, discarded }
    private var state = State.ready
    private let lock = NSLock()

    var previousURL: URL { work.url.appendingPathComponent("Dumptruck.app") }
    private var destination: URL { parent.url.appendingPathComponent("Dumptruck.app") }

    fileprivate init(parent: InstallDirectory, work: InstallDirectory,
                     original: InstallBundle, replacement: InstallBundle,
                     channel: String, expected: (parts: [Int], build: Int)) {
        self.parent = parent
        self.work = work
        self.original = original
        self.replacement = replacement
        self.channel = channel
        self.expected = expected
    }

    /// Run in the background just before the final idle check. Re-verify
    /// every signed resource, including nested code, after a wait in Ready.
    func revalidate() throws {
        let changed = InstallError("The update changed while waiting. Download a fresh copy.")
        guard lock.withLock({ state == .ready }), parent.isCurrent, work.isCurrent,
              try InstallBundle(previousURL) == replacement,
              try UpdateInstaller.verifyApp(previousURL, channel: channel) == expected,
              try InstallBundle(previousURL) == replacement, try InstallBundle(destination) == original,
              lock.withLock({ state == .ready }) else { throw changed }
    }

    func install() throws {
        try lock.withLock {
            guard state == .ready else { throw InstallError("This update is no longer ready.") }
            try swap(current: original, staged: replacement)
            state = .installed
        }
    }

    func rollback() throws {
        try lock.withLock {
            guard state == .installed else { throw InstallError("No update is waiting for a restart.") }
            state = .preserved
            try swap(current: replacement, staged: original)
            state = .rolledBack
        }
    }

    private func swap(current: InstallBundle, staged: InstallBundle) throws {
        guard parent.isCurrent, work.isCurrent,
              try InstallBundle(destination) == current, try InstallBundle(previousURL) == staged else {
            throw InstallError("The app or its update changed. Both copies have been left in place.")
        }
        guard renameatx_np(parent.fd, "Dumptruck.app", work.fd, "Dumptruck.app",
                           UInt32(RENAME_SWAP | RENAME_NOFOLLOW_ANY)) == 0 else {
            throw InstallError("macOS couldn't swap the two apps. Check write access to Applications.")
        }
    }

    /// Before install or after rollback, remove only our verified scratch
    /// copy. After install, keep the old app recoverable in the Trash. If
    /// rollback or cleanup cannot be verified, leave both bundles in place.
    func discard() {
        lock.withLock {
            guard state != .preserved, state != .discarded, parent.isCurrent, work.isCurrent else { return }
            let fm = FileManager.default
            do {
                if state == .installed {
                    guard try InstallBundle(destination) == replacement,
                          try InstallBundle(previousURL) == original else { return }
                    try fm.trashItem(at: previousURL, resultingItemURL: nil)
                } else {
                    guard try InstallBundle(previousURL) == replacement else { return }
                    try fm.removeItem(at: previousURL)
                }
                unlinkat(parent.fd, work.url.lastPathComponent, AT_REMOVEDIR)
                state = .discarded
            } catch {
                // Never fall back to deleting a backup that couldn't be trashed.
            }
        }
    }
}
