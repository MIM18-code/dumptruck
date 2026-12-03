import Foundation
import Darwin

/// Loose files as a source (Joshua, 2026-09-15): "I should be able to drag
/// a bunch of files to source too." The engine copies one pinned folder and
/// hangs identity, camera history, the second read and the wipe verdict off
/// it, so loose files never reach the engine as files. They are staged as a
/// folder of APFS clones, instant, zero bytes, same volume, and that folder
/// runs through the ordinary card path with `--loose-files`, which turns off
/// card identity, label memory and wipe authorization. Nothing in the copy
/// or verify path changes.
///
/// Rules: flatten (a drop is "these files", not their folders), refuse a
/// name collision rather than rename, refuse anything that is not a plain
/// readable file. A refusal leaves nothing behind.
///
/// Files on another drive cannot be cloned here (Joshua, 2026-10-27: picking
/// clips off an 8 TB URSA module was refused). They stage as a selection
/// set instead: the set folder holds only a list of the picked files and the
/// drive folder they share, and the engine (`--selection`) copies those
/// files straight from the drive, keeping their folders below that one.
enum LooseSourceStaging {
    struct Refusal: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    /// Where staged sets live. Checks point this at a temp folder.
    nonisolated(unsafe) static var root: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory,
                                            in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        return base.appendingPathComponent("Dumptruck/loose-sources", isDirectory: true)
    }()

    /// New sets are named "Picked <timestamp>". "Loose" read as jargon to
    /// a beta tester (2026-11-03); sets from older builds keep their name
    /// and are still swept.
    static let folderPrefix = "Picked "
    static let legacyFolderPrefixes = ["Loose "]

    /// Inside a selection set. A set of clones is flat files, so a folder
    /// here marks a selection set; a dropped file can never fake one.
    /// Must match engine.SELECTION_MANIFEST.
    static let selectionFolder = ".selection"
    static let selectionManifest = "manifest.json"

    /// True for a path inside the staging root (the staged set itself or
    /// anything below it). Detection by location, not by a journal flag, so
    /// old journals need no migration and a set is loose wherever it shows up.
    static func isLoosePath(_ path: String, root: URL = root) -> Bool {
        let std = URL(fileURLWithPath: path).standardizedFileURL.path
        let r = root.standardizedFileURL.path
        return std == r || std.hasPrefix(r + "/")
    }

    /// True for the staged set folder itself (a direct child of the root).
    static func isStagedSet(_ path: String, root: URL = root) -> Bool {
        let std = URL(fileURLWithPath: path).standardizedFileURL.path
        return isLoosePath(std, root: root)
            && (std as NSString).deletingLastPathComponent == root.standardizedFileURL.path
    }

    /// True for a staged set that lists files on a drive rather than
    /// holding clones. The engine runs it with `--selection`.
    static func isSelectionSet(_ path: String, root: URL = root) -> Bool {
        guard isStagedSet(path, root: root) else { return false }
        let std = URL(fileURLWithPath: path).standardizedFileURL.path
        var st = stat()
        return lstat(std + "/" + selectionFolder, &st) == 0 && st.st_mode & S_IFMT == S_IFDIR
    }

    /// Where a set's bytes are read from: the drive folder a selection set
    /// lists, else the path itself. Eject and drive-use checks compare this,
    /// so a drive a selection is copying from counts as in use.
    static func sourceLocation(of path: String, root: URL = root) -> String {
        guard isSelectionSet(path, root: root) else { return path }
        let std = URL(fileURLWithPath: path).standardizedFileURL.path
        if let cached = selectionRoots[std] { return cached }
        let manifest = URL(fileURLWithPath: std + "/" + selectionFolder + "/" + selectionManifest)
        guard let data = try? Data(contentsOf: manifest),
              let body = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let driveFolder = body["root"] as? String else { return path }
        selectionRoots[std] = driveFolder
        return driveFolder
    }

    /// A set's manifest never changes once written.
    nonisolated(unsafe) private static var selectionRoots: [String: String] = [:]

    /// The folder the dropped files came from, by set path. Lives for the
    /// app session: the label is settled before Start, and a relaunch
    /// falls back to the engine's suggestion.
    nonisolated(unsafe) private static var originFolders: [String: String] = [:]

    /// A card name for a staged set: the name of the folder its files came
    /// from ("mm1", "Day 2 Audio"), so picked files land in a folder named
    /// like any other source instead of "Loose <timestamp>" (tester
    /// feedback, 2026-11-03). nil when no usable name is known.
    static func suggestedLabel(for path: String, root: URL = root) -> String? {
        guard isStagedSet(path, root: root) else { return nil }
        let std = URL(fileURLWithPath: path).standardizedFileURL.path
        let folder = isSelectionSet(std, root: root)
            ? sourceLocation(of: std, root: root)
            : originFolders[std]
        guard let folder else { return nil }
        let name = (folder as NSString).lastPathComponent
        guard !name.isEmpty, name != "/",
              !name.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7f })
        else { return nil }
        return name
    }

    /// What the rails call a staged set: "Files picked from A001", never the
    /// staging folder's own name. nil for any path outside the staging root.
    /// The lexical prefix test runs first, so a drive path (which may sit on
    /// a wedged mount) is never stat'ed from a view body.
    static func displayName(for path: String, root: URL = root) -> String? {
        let r = root.path
        guard path.hasPrefix(r + "/") || path.hasPrefix(root.standardizedFileURL.path + "/"),
              isStagedSet(path, root: root) else { return nil }
        guard let origin = suggestedLabel(for: path, root: root) else { return "Picked files" }
        return "Files picked from \(origin)"
    }

    /// The path to show for a source: a pick shows the folder its files
    /// came from (empty when that is unknown), never the staging folder.
    static func sourceLocationForDisplay(_ path: String) -> String {
        guard displayName(for: path) != nil else { return path }
        let std = URL(fileURLWithPath: path).standardizedFileURL.path
        if isSelectionSet(std) { return sourceLocation(of: std) }
        return originFolders[std] ?? ""
    }

    /// The {Volume} folder-template value for a source. A pick takes the
    /// drive its files are on, or for files on this Mac the folder they came
    /// from; never the staging folder's name ("Picked 2026-…"). Any other
    /// source keeps its own last path component.
    static func templateVolumeName(for path: String) -> String {
        let own = (path as NSString).lastPathComponent
        guard displayName(for: path) != nil else { return own }
        let origin = sourceLocationForDisplay(path)
        if origin.hasPrefix("/Volumes/"),
           let drive = origin.dropFirst("/Volumes/".count).split(separator: "/").first {
            return String(drive)
        }
        return suggestedLabel(for: path) ?? "Picked files"
    }

    /// Engine arguments that mark a staged set, after the source path.
    static func engineFlags(for path: String, root: URL = root) -> [String] {
        isSelectionSet(path, root: root) ? ["--selection"] : []
    }

    /// Stage `files` as one set. Returns the set folder's path.
    /// Validation runs to completion before the first clone: a refused drop
    /// creates nothing. Any clone failure removes the half-built set.
    static func stage(files rawFiles: [String], root: URL = root,
                      now: Date = Date()) throws -> String {
        let files = rawFiles.map { URL(fileURLWithPath: $0).standardizedFileURL.path }
        guard !files.isEmpty else { throw Refusal(message: "No files were dropped") }

        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        var rootStat = stat()
        guard stat(root.path, &rootStat) == 0 else {
            throw Refusal(message: "Cannot reach the staging folder at \(root.path)")
        }

        var seenPaths = Set<String>()
        var accepted: [(path: String, device: dev_t)] = []
        for path in files {
            guard seenPaths.insert(path).inserted else { continue }
            var st = stat()
            guard lstat(path, &st) == 0 else {
                throw Refusal(message: "\(display(path)) does not exist")
            }
            let mode = st.st_mode & S_IFMT
            if mode == S_IFLNK {
                throw Refusal(message: "\(display(path)) is a symlink, drop the real file")
            }
            if mode == S_IFDIR {
                throw Refusal(message: "\(display(path)) is a folder, folders stage on their own")
            }
            guard mode == S_IFREG else {
                throw Refusal(message: "\(display(path)) is not a regular file")
            }
            guard access(path, R_OK) == 0 else {
                throw Refusal(message: "\(display(path)) is not readable")
            }
            // An iCloud-evicted file passes every other gate and then
            // clonefile blocks the main thread while iCloud downloads it
            // (Opus review 2026-09-15, finding 4). Say so instead.
            if st.st_flags & UInt32(SF_DATALESS) != 0 {
                throw Refusal(message: "\(display(path)) is not downloaded from iCloud yet, "
                    + "download it first, then drop it again")
            }
            let name = (path as NSString).lastPathComponent
            if name.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7f }) {
                throw Refusal(message: "\(display(path)) has control characters in its name")
            }
            // The engine refuses a backslash in a picked file's path, since
            // Verify can't read it back from the checksum manifests.
            if name.contains("\\") {
                throw Refusal(message: "\(display(path)) has a backslash in its name")
            }
            accepted.append((path, st.st_dev))
        }

        let devices = Set(accepted.map(\.device))
        if devices != [rootStat.st_dev] {
            guard devices.count == 1 else {
                let names = Set(accepted.map { volumeName(of: $0.path) }).sorted()
                throw Refusal(message: "These files are on more than one drive "
                    + "(\(names.joined(separator: ", "))). Add each drive's files on their own")
            }
            return try stageSelection(accepted.map(\.path), root: root, now: now)
        }

        var seenNames: [String: String] = [:]   // NFC+casefold key -> first path
        for (path, _) in accepted {
            let name = (path as NSString).lastPathComponent
            let key = name.precomposedStringWithCanonicalMapping.lowercased()
            if let first = seenNames[key] {
                throw Refusal(message: "Two files are both named \(name) "
                    + "(\(display(first)) and \(display(path))), a flat set can hold only one. "
                    + "Rename one, or drop their folders instead")
            }
            seenNames[key] = path
        }

        let setURL = try uniqueSetFolder(root: root, now: now)
        do {
            for (path, _) in accepted {
                let dest = setURL.appendingPathComponent((path as NSString).lastPathComponent).path
                try clone(path, to: dest)
            }
        } catch {
            try? FileManager.default.removeItem(at: setURL)
            throw error
        }
        originFolders[setURL.standardizedFileURL.path] = commonFolder(of: accepted.map(\.path)).root
        return setURL.path
    }

    /// The folder all `paths` share, and each path relative to it.
    static func commonFolder(of paths: [String]) -> (root: String, relative: [String]) {
        let split = paths.map { ($0 as NSString).pathComponents }
        var common = Array(split[0].dropLast())
        for parts in split.dropFirst() {
            let parent = parts.dropLast()
            var n = 0
            while n < common.count, n < parent.count, common[n] == parent[n] { n += 1 }
            common = Array(common.prefix(n))
        }
        let root = NSString.path(withComponents: common)
        let relative = split.map { NSString.path(withComponents: Array($0.dropFirst(common.count))) }
        return (root, relative)
    }

    /// Files on one drive: write the list, copy nothing. Paths keep their
    /// folders below the shared one, so same-named clips from two folders
    /// do not collide.
    private static func stageSelection(_ paths: [String], root: URL, now: Date) throws -> String {
        let (driveFolder, relative) = commonFolder(of: paths)
        var seen: [String: String] = [:]
        for (path, rel) in zip(paths, relative) {
            let key = rel.precomposedStringWithCanonicalMapping.lowercased()
            if let first = seen[key] {
                throw Refusal(message: "\(display(first)) and \(display(path)) differ only "
                    + "in letter case. Add one at a time")
            }
            seen[key] = path
        }
        let body: [String: Any] = ["version": 1, "root": driveFolder, "files": relative]
        let data = try JSONSerialization.data(withJSONObject: body,
                                              options: [.prettyPrinted, .sortedKeys])
        let setURL = try uniqueSetFolder(root: root, now: now)
        do {
            let folder = setURL.appendingPathComponent(selectionFolder, isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            try data.write(to: folder.appendingPathComponent(selectionManifest), options: .atomic)
        } catch {
            try? FileManager.default.removeItem(at: setURL)
            throw Refusal(message: "Cannot write the list of picked files: \(error.localizedDescription)")
        }
        return setURL.path
    }

    /// Remove a staged set. Refuses anything that is not a direct child of
    /// the staging root, so a misrouted path can never delete real footage.
    @discardableResult
    static func remove(_ path: String, root: URL = root) -> Bool {
        guard isStagedSet(path, root: root) else { return false }
        let std = URL(fileURLWithPath: path).standardizedFileURL.path
        var st = stat()
        guard lstat(std, &st) == 0, st.st_mode & S_IFMT == S_IFDIR else { return false }
        return (try? FileManager.default.removeItem(atPath: std)) != nil
    }

    /// Launch-time sweep: sets nothing live refers to, older than `olderThan`.
    /// Returns the paths removed.
    @discardableResult
    static func sweep(root: URL = root, keeping: Set<String>,
                      olderThan: TimeInterval, now: Date = Date()) -> [String] {
        let keep = Set(keeping.map { URL(fileURLWithPath: $0).standardizedFileURL.path })
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: root.path) else {
            return []
        }
        var removed: [String] = []
        let prefixes = [folderPrefix] + legacyFolderPrefixes
        for name in names where prefixes.contains(where: { name.hasPrefix($0) }) {
            let path = root.appendingPathComponent(name).standardizedFileURL.path
            if keep.contains(path) { continue }
            guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
                  (attrs[.type] as? FileAttributeType) == .typeDirectory,
                  let modified = attrs[.modificationDate] as? Date,
                  now.timeIntervalSince(modified) > olderThan else { continue }
            if remove(path, root: root) { removed.append(path) }
        }
        return removed
    }

    // MARK: - internals

    private static func uniqueSetFolder(root: URL, now: Date) throws -> URL {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH.mm.ss"   // no colons: Finder shows them as slashes
        let base = folderPrefix + f.string(from: now)
        for attempt in 0..<100 {
            let name = attempt == 0 ? base : "\(base) (\(attempt + 1))"
            let url = root.appendingPathComponent(name, isDirectory: true)
            // O_EXCL semantics: mkdir fails if the name exists, so two drops
            // in the same second cannot share a folder.
            if mkdir(url.path, 0o755) == 0 { return url }
            if errno != EEXIST {
                throw Refusal(message: "Cannot create the staging folder: \(String(cString: strerror(errno)))")
            }
        }
        throw Refusal(message: "Cannot find a free staging folder name")
    }

    /// APFS clone: same bytes, zero copy, a new file. Falls back to a plain
    /// copy only where cloning is unsupported (same volume already proven).
    private static func clone(_ src: String, to dest: String) throws {
        if clonefile(src, dest, UInt32(CLONE_NOFOLLOW)) == 0 { return }
        let err = errno
        if err == ENOTSUP || err == EXDEV {
            try FileManager.default.copyItem(atPath: src, toPath: dest)
            return
        }
        if err == EDEADLK {
            // The dataless probe above missed it (evicted between the two
            // calls): the kernel refuses to materialize under this policy.
            throw Refusal(message: "\(display(src)) is not downloaded from iCloud yet, "
                + "download it first, then drop it again")
        }
        throw Refusal(message: "Cannot stage \(display(src)): \(String(cString: strerror(err)))")
    }

    private static func display(_ path: String) -> String {
        (path as NSString).lastPathComponent
    }

    private static func volumeName(of path: String) -> String {
        let url = URL(fileURLWithPath: path)
        if let name = (try? url.resourceValues(forKeys: [.volumeNameKey]))?.volumeName {
            return name
        }
        return "another volume"
    }
}
