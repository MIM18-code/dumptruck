import CoreServices
import Foundation

/// The C stream owns this callback box independently of the Swift monitor.
/// A callback already executing while `stop()` tears down the stream can still
/// finish safely without dereferencing a deallocated SourceMutationMonitor.
final class SourceMutationCallbackBox: @unchecked Sendable {
    let handler: @Sendable () -> Void
    let settled: @Sendable () -> Void
    let filter: MutationEventFilter?
    let judge: DestinationChangeJudge?
    /// The watched path itself and its device id when the watcher started
    /// (see SourceMutationMonitor.droppingOwnMount).
    let watchedRoots: Set<String>
    let watchedDevice: dev_t?
    private let lock = NSLock()
    private var mutationSeen = false

    init(filter: MutationEventFilter?, judge: DestinationChangeJudge?,
         watchedRoots: Set<String> = [], watchedDevice: dev_t? = nil,
         settled: @escaping @Sendable () -> Void,
         handler: @escaping @Sendable () -> Void) {
        self.filter = filter
        self.judge = judge
        self.watchedRoots = watchedRoots
        self.watchedDevice = watchedDevice
        self.handler = handler
        self.settled = settled
        judge?.onCaptureFailed = { [weak self] in self?.fire() }
    }

    /// `forced` carries the FSEvents flags that mean the change set is
    /// unknown (dropped events, a scan-subdirs hint, root or mount changes):
    /// those bypass the filter and the judge, because an unknown change
    /// set must fail closed.
    /// `eventMetadataOnly[i]` is true when event i only touched metadata
    /// (xattrs, inode fields): a filter that `ignoresMetadataOnly` drops a
    /// burst whose remaining relevant events are all like that.
    func receiveEvent(paths: [String], forced: Bool, metadataOnly: Bool = false,
                      eventMetadataOnly: [Bool] = []) {
        judge?.beginChecking()
        settled()
        defer { judge?.endChecking(); settled() }
        if forced {
            fire()
            return
        }
        // A filtered stream drops a burst that touched only ignorable
        // names. An empty path list (or no filter) is always a mutation.
        var relevant = paths
        if let filter, judge == nil, !paths.isEmpty {
            let kept = paths.indices.filter { !filter.isIgnorable(paths[$0]) }
            if kept.isEmpty { return }
            // Judged per remaining event, never over the whole burst: a
            // Finder visit writes .DS_Store (dropped above) in the same
            // burst that tags a clip's last-opened date.
            if filter.ignoresMetadataOnly, eventMetadataOnly.count == paths.count,
               kept.allSatisfy({ eventMetadataOnly[$0] }) {
                return
            }
            relevant = kept.map { paths[$0] }
        }
        // Delayed pre-arm events are harmless only when the current bytes
        // still match verified evidence. A timestamp match is insufficient.
        if let judge, !relevant.isEmpty, !relevant.contains(where: { judge.provesChange($0, metadataOnly: metadataOnly) }) {
            return
        }
        fire()
    }

    private func fire() {
        lock.lock()
        let first = !mutationSeen
        mutationSeen = true
        lock.unlock()
        if first || judge == nil { handler() }
    }

    var hasSeenMutation: Bool {
        lock.lock()
        defer { lock.unlock() }
        return mutationSeen
    }
}

/// Recursive, event-driven observation of the staged source tree. Directory
/// vnode sources only see direct-child changes; FSEvents with file events sees
/// nested creates, deletes, renames, metadata changes, and same-size rewrites.
/// Source watchers filter only what cannot change the offload's evidence:
/// the engine's own junk names and metadata-only events (see
/// MutationEventFilter.sourceJunk). Any content write, create, delete,
/// rename, or unknown change set under the card still retires authority.
final class SourceMutationMonitor: @unchecked Sendable {
    private let queue = DispatchQueue(label: "dumptruck.source-mutation", qos: .utility)
    private let callbackBox: SourceMutationCallbackBox
    let judge: DestinationChangeJudge?
    private var stream: FSEventStreamRef?

    /// `filter` is a struct, not a closure, so the trailing-closure call
    /// sites keep binding to `handler`. A source watcher passes
    /// `MutationEventFilter.sourceJunk(root:)`: Finder litter and tags on the
    /// card are not changes to what was copied. A destination watcher
    /// passes `MutationEventFilter.destinationJunk` so a Finder visit to the
    /// verified lane (Reveal in Finder writes .DS_Store) is not mistaken
    /// for a damaged copy.
    /// FSEvents flags that mean the change set is unknown, so the event
    /// bypasses every filter and fails closed.
    static let unknownChangeSet = FSEventStreamEventFlags(
        kFSEventStreamEventFlagMustScanSubDirs
            | kFSEventStreamEventFlagKernelDropped
            | kFSEventStreamEventFlagUserDropped
            | kFSEventStreamEventFlagRootChanged
            | kFSEventStreamEventFlagMount
            | kFSEventStreamEventFlagUnmount)

    /// The roots a watcher on `path` treats as itself: the path as given
    /// and with symlinks resolved, never with a trailing slash.
    static func watchedRoots(for path: String) -> Set<String> {
        Set([path, (path as NSString).resolvingSymlinksInPath].map {
            $0.count > 1 && $0.hasSuffix("/") ? String($0.dropLast()) : $0
        })
    }

    /// Drops the Mount notice FSEvents delivers for the watched volume
    /// itself. A card that has just mounted gets one at its own root a
    /// moment later, even on a stream created after the mount, and it said
    /// "unknown change" to a job that pressed Start right away (Joshua,
    /// 2026-11-19: A001 failed as "source changed after Start" 34 s in;
    /// reproduced on a fresh exFAT disk image). Only a bare notice is
    /// dropped: flags exactly Mount (IsDir allowed), path exactly the root,
    /// and the root still the volume it was when the watcher started
    /// (`rootIsSameVolume`), so another volume mounted over the path still
    /// fires. A Mount below the root, or one carrying any other flag, is kept.
    static func droppingOwnMount(paths: [String], flags: [FSEventStreamEventFlags],
                                 watchedRoots: Set<String>,
                                 rootIsSameVolume: (String) -> Bool)
        -> [(path: String, flags: FSEventStreamEventFlags)] {
        let mount = FSEventStreamEventFlags(kFSEventStreamEventFlagMount)
        let bare = mount | FSEventStreamEventFlags(kFSEventStreamEventFlagItemIsDir)
        return zip(paths, flags).compactMap { path, flag in
            let normalized = path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
            let ownMount = flag & mount != 0 && flag & ~bare == 0
                && watchedRoots.contains(normalized) && rootIsSameVolume(normalized)
            return ownMount ? nil : (path, flag)
        }
    }

    /// The device id of `path` now, nil when it cannot be read.
    static func deviceID(of path: String) -> dev_t? {
        var st = stat()
        return stat(path, &st) == 0 ? st.st_dev : nil
    }

    init?(path: String, filter: MutationEventFilter? = nil,
          judge: DestinationChangeJudge? = nil,
          settled: @escaping @Sendable () -> Void = {},
          handler: @escaping @Sendable () -> Void) {
        let callbackBox = SourceMutationCallbackBox(filter: filter, judge: judge,
                                                    watchedRoots: Self.watchedRoots(for: path),
                                                    watchedDevice: Self.deviceID(of: path),
                                                    settled: settled, handler: handler)
        self.callbackBox = callbackBox
        self.judge = judge

        var context = FSEventStreamContext(
            version: 0,
            info: Unmanaged.passUnretained(callbackBox).toOpaque(),
            retain: { info in
                guard let info else { return nil }
                return UnsafeRawPointer(Unmanaged<SourceMutationCallbackBox>
                    .fromOpaque(info)
                    .retain()
                    .toOpaque())
            },
            release: { info in
                guard let info else { return }
                Unmanaged<SourceMutationCallbackBox>
                    .fromOpaque(info)
                    .release()
            },
            copyDescription: nil
        )
        let flags = FSEventStreamCreateFlags(
            kFSEventStreamCreateFlagFileEvents
                | kFSEventStreamCreateFlagNoDefer
                | kFSEventStreamCreateFlagWatchRoot
                | kFSEventStreamCreateFlagUseCFTypes
        )
        guard let stream = FSEventStreamCreate(
            kCFAllocatorDefault,
            { _, info, count, eventPaths, eventFlags, _ in
                guard let info else { return }
                let box = Unmanaged<SourceMutationCallbackBox>
                    .fromOpaque(info)
                    .takeUnretainedValue()
                // UseCFTypes: eventPaths is a CFArray of CFString.
                let allPaths = (unsafeBitCast(eventPaths, to: NSArray.self) as? [String]) ?? []
                let kept = SourceMutationMonitor.droppingOwnMount(
                    paths: allPaths, flags: (0..<count).map { eventFlags[$0] },
                    watchedRoots: box.watchedRoots,
                    rootIsSameVolume: { matched in
                        // The path the notice named, re-read now.
                        guard let start = box.watchedDevice,
                              let now = SourceMutationMonitor.deviceID(of: matched) else { return false }
                        return now == start
                    })
                // Nothing left means the burst was only this volume's own
                // late mount notice: no change to judge.
                if count > 0, kept.isEmpty { return }
                let paths = kept.map(\.path)
                let flags = kept.map(\.flags)
                let forced = flags.contains { $0 & SourceMutationMonitor.unknownChangeSet != 0 }
                let metadataFlags = FSEventStreamEventFlags(
                    kFSEventStreamEventFlagItemInodeMetaMod | kFSEventStreamEventFlagItemXattrMod
                    | kFSEventStreamEventFlagItemIsFile | kFSEventStreamEventFlagItemIsDir)
                let eventMetadataOnly = flags.map { $0 != 0 && $0 & ~metadataFlags == 0 }
                let metadataOnly = !flags.isEmpty && eventMetadataOnly.allSatisfy { $0 }
                box.receiveEvent(paths: paths, forced: forced, metadataOnly: metadataOnly,
                                 eventMetadataOnly: eventMetadataOnly)
            },
            &context,
            [path] as CFArray,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
            0.20,
            flags
        ) else { return nil }

        self.stream = stream
        FSEventStreamSetDispatchQueue(stream, queue)
        // Queue the baseline before FSEvents can queue a callback, but do not
        // let the walk start until the stream is live. This covers mutations
        // during capture without judging a stale event against no baseline.
        queue.suspend()
        if let judge { queue.async { judge.capture(); settled() } }
        guard FSEventStreamStart(stream) else {
            judge?.cancel()
            queue.resume()
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
            self.stream = nil
            return nil
        }
        queue.resume()
    }

    var isReady: Bool { (judge?.isReady ?? true) && !callbackBox.hasSeenMutation }

    /// Delivers events still held in the stream's latency window, so an
    /// `isReady` read right after also counts a change already on disk.
    /// Source watchers only: a destination judge reads in the background.
    func flush() {
        guard let stream, judge == nil else { return }
        FSEventStreamFlushSync(stream)
    }

    /// Flush before teardown so a file change already committed by the kernel
    /// cannot hide in the stream's latency window while a terminal verdict is
    /// being published. The callback box records the event synchronously even
    /// if its main-actor UI task has not run yet.
    @discardableResult
    func stop() -> Bool {
        guard let stream else { return callbackBox.hasSeenMutation }
        if let judge {
            judge.cancel()
            self.stream = nil
            // No authority survives removal from AppModel. Do not block the
            // main actor waiting for a background destination read to finish.
            queue.async {
                FSEventStreamStop(stream)
                FSEventStreamInvalidate(stream)
                FSEventStreamRelease(stream)
            }
            return callbackBox.hasSeenMutation
        }
        FSEventStreamFlushSync(stream)
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
        self.stream = nil
        return callbackBox.hasSeenMutation
    }

    deinit {
        stop()
    }
}

/// The stat identity the engine recorded for a verified copy right after
/// committing it (file_done "identity"). Any write since then moves the
/// ctime, and a replacement moves the inode, so a match at capture means the
/// file is still the bytes the engine just read back.
struct DestinationFileIdentity: Equatable, Sendable {
    let dev: UInt32
    let ino: UInt64
    let size: Int64
    let mtimeNs: Int64
    let ctimeNs: Int64

    init(dev: UInt32, ino: UInt64, size: Int64, mtimeNs: Int64, ctimeNs: Int64) {
        self.dev = dev; self.ino = ino; self.size = size
        self.mtimeNs = mtimeNs; self.ctimeNs = ctimeNs
    }

    /// Parses one engine identity object; nil when any field is missing.
    init?(json: [String: Any]) {
        guard let dev = (json["dev"] as? NSNumber)?.uint32Value,
              let ino = (json["ino"] as? NSNumber)?.uint64Value,
              let size = (json["size"] as? NSNumber)?.int64Value,
              let mtime = (json["mtime_ns"] as? NSNumber)?.int64Value,
              let ctime = (json["ctime_ns"] as? NSNumber)?.int64Value else { return nil }
        self.init(dev: dev, ino: ino, size: size, mtimeNs: mtime, ctimeNs: ctime)
    }

    /// The identity of whatever is at `path` now (lstat), or nil.
    static func current(at path: String) -> DestinationFileIdentity? {
        var st = stat()
        guard lstat(path, &st) == 0, st.st_mode & S_IFMT == S_IFREG else { return nil }
        return DestinationFileIdentity(
            dev: UInt32(bitPattern: st.st_dev), ino: UInt64(st.st_ino),
            size: Int64(st.st_size),
            mtimeNs: Int64(st.st_mtimespec.tv_sec) * 1_000_000_000 + Int64(st.st_mtimespec.tv_nsec),
            ctimeNs: Int64(st.st_ctimespec.tv_sec) * 1_000_000_000 + Int64(st.st_ctimespec.tv_nsec))
    }
}

/// A destination baseline is checked against the hashes carried by file_done.
/// Metadata alone cannot prove unchanged content, except against the stat
/// identity the engine took right after its own readback: a file whose
/// identity still matches is not read again. Every other file is hashed.
/// Capture and event checks run on the stream queue, with current wipe
/// authority suspended until they finish.
final class DestinationChangeJudge: @unchecked Sendable {
    struct Entry: Equatable {
        let size: Int64
        let mtimeNs: Int64
        let dev: UInt64
        let ino: UInt64
        /// File type only. Permission bits do not move the bytes, and a DIT
        /// may lock verified copies with chmod.
        let mode: UInt16
        var digest: UInt64?
        var isDir: Bool { mode & UInt16(S_IFMT) == UInt16(S_IFDIR) }
    }

    let root: String
    private let expected: [String: UInt64]
    private let identities: [String: DestinationFileIdentity]
    private let resolvedRoot: String
    private let rootIdentity: Entry?
    private let lock = NSLock()
    private var snapshot: [String: Entry]?
    private var captureFailed = false
    private var checking = false
    private var cancelled = false
    var onCaptureFailed: (@Sendable () -> Void)?

    init(root: String, expectedHashes: [String: UInt64],
         expectedIdentities: [String: DestinationFileIdentity] = [:]) {
        self.root = root
        expected = expectedHashes
        identities = expectedIdentities
        if let real = realpath(root, nil) {
            resolvedRoot = String(cString: real)
            free(real)
        } else { resolvedRoot = root }
        rootIdentity = Self.entry(at: root)
    }

    var isReady: Bool {
        lock.lock()
        defer { lock.unlock() }
        return snapshot != nil && !captureFailed && !checking && !cancelled
    }

    func beginChecking() { lock.lock(); checking = true; lock.unlock() }
    func endChecking() { lock.lock(); checking = false; lock.unlock() }
    func cancel() { lock.lock(); cancelled = true; lock.unlock() }
    private var isCancelled: Bool {
        lock.lock(); defer { lock.unlock() }; return cancelled
    }

    private static func entry(at path: String) -> Entry? {
        var st = stat()
        guard lstat(path, &st) == 0 else { return nil }
        return Entry(size: Int64(st.st_size),
                     mtimeNs: Int64(st.st_mtimespec.tv_sec) * 1_000_000_000
                         + Int64(st.st_mtimespec.tv_nsec),
                     dev: UInt64(st.st_dev), ino: UInt64(st.st_ino),
                     mode: st.st_mode & UInt16(S_IFMT))
    }

    private func digest(_ path: String, matching entry: Entry) -> UInt64? {
        let fd = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, st.st_mode & S_IFMT == S_IFREG,
              UInt64(st.st_dev) == entry.dev, UInt64(st.st_ino) == entry.ino else { return nil }
        let before = st
        var hash = DestinationXXH64()
        var buffer = [UInt8](repeating: 0, count: 1024 * 1024)
        while !isCancelled {
            let n = read(fd, &buffer, buffer.count)
            if n < 0 { if errno == EINTR { continue }; return nil }
            if n == 0 {
                guard fstat(fd, &st) == 0,
                      st.st_size == before.st_size,
                      st.st_mtimespec.tv_sec == before.st_mtimespec.tv_sec,
                      st.st_mtimespec.tv_nsec == before.st_mtimespec.tv_nsec,
                      st.st_ctimespec.tv_sec == before.st_ctimespec.tv_sec,
                      st.st_ctimespec.tv_nsec == before.st_ctimespec.tv_nsec,
                      Self.entry(at: path) == entry else { return nil }
                return hash.value
            }
            hash.update(buffer.prefix(n))
        }
        return nil
    }

    func capture() {
        guard !isCancelled else { return }
        var entries: [String: Entry] = [:]
        var failed = expected.isEmpty || rootIdentity?.isDir != true
        var found = Set<String>()
        let rootURL = URL(fileURLWithPath: resolvedRoot)
        let walker = FileManager.default.enumerator(at: rootURL,
            includingPropertiesForKeys: nil, options: [], errorHandler: { _, _ in
                failed = true
                return false
            })
        if let walker {
            while !failed, !isCancelled, let url = walker.nextObject() as? URL {
                let rel = String(url.path.dropFirst(resolvedRoot.count + 1))
                if MutationEventFilter.destinationJunk.isIgnorable(rel) {
                    walker.skipDescendants()
                    continue
                }
                // Another drive mounted in here is not on the drive that was counted.
                guard var e = Self.entry(at: url.path), e.dev == rootIdentity?.dev else { failed = true; break }
                if !e.isDir {
                    // The engine's readback still stands for a file whose
                    // identity has not moved since its commit: no third read.
                    if let proof = expected[rel], let recorded = identities[rel],
                       let now = DestinationFileIdentity.current(at: url.path),
                       now == recorded, now.dev == UInt32(truncatingIfNeeded: e.dev),
                       now.ino == e.ino, now.size == e.size, now.mtimeNs == e.mtimeNs {
                        e.digest = proof
                        found.insert(rel)
                        entries[rel] = e
                        continue
                    }
                    guard let hash = digest(url.path, matching: e) else { failed = true; break }
                    e.digest = hash
                    if let proof = expected[rel] {
                        guard hash == proof else { failed = true; break }
                        found.insert(rel)
                    }
                }
                entries[rel] = e
            }
        } else { failed = true }
        failed = failed || found.count != expected.count || !rootIsUnchanged()
        lock.lock()
        snapshot = failed || cancelled ? nil : entries
        captureFailed = failed
        lock.unlock()
        if failed { onCaptureFailed?() }
    }

    private func rootIsUnchanged() -> Bool {
        guard let now = Self.entry(at: root), let then = rootIdentity else { return false }
        return now.isDir && now.dev == then.dev && now.ino == then.ino
    }

    /// Compares every file with the baseline by size, date and identity. It
    /// reads no footage, so a release can ask right before it is granted.
    func looksUnchanged() -> Bool {
        lock.lock()
        let baseline = snapshot
        lock.unlock()
        guard let baseline, rootIsUnchanged() else { return false }
        return baseline.allSatisfy { rel, entry in
            var then = entry
            then.digest = nil
            return then.isDir || Self.entry(at: resolvedRoot + "/" + rel) == then
        }
    }

    func provesChange(_ path: String, metadataOnly: Bool = false) -> Bool {
        lock.lock()
        let baseline = snapshot
        let failed = captureFailed || cancelled
        lock.unlock()
        guard !failed, let baseline, rootIsUnchanged() else { return true }
        let resolved = path
        // FSEvents reports resolved paths. Resolve only the root alias, never
        // a changed leaf symlink that could redirect this read elsewhere.
        let canonical = resolved.hasPrefix(root + "/")
            ? resolvedRoot + resolved.dropFirst(root.count) : resolved
        if canonical == resolvedRoot || canonical == root { return false }
        guard canonical.hasPrefix(resolvedRoot + "/") else { return true }
        let rel = String(canonical.dropFirst(resolvedRoot.count + 1))
        if MutationEventFilter.destinationJunk.isIgnorable(rel) { return false }
        let now = Self.entry(at: canonical)
        let then = baseline[rel]
        switch (then, now) {
        case (nil, nil): return false // a vanished pre-arm staging file
        case (nil, _), (_, nil): return true
        case (var a?, let b?):
            let expectedDigest = a.digest
            a.digest = nil
            if a.isDir && b.isDir { return a.dev != b.dev || a.ino != b.ino }
            guard a == b else { return true }
            if metadataOnly { return false }
            guard let hash = digest(canonical, matching: b) else { return true }
            return hash != expectedDigest
        }
    }
}

/// Streaming xxHash64, seed zero, matching the engine's file_done checksum.
/// The buffer retains at most 31 bytes between reads.
struct DestinationXXH64 {
    private static let p1: UInt64 = 11400714785074694791
    private static let p2: UInt64 = 14029467366897019727
    private static let p3: UInt64 = 1609587929392839161
    private static let p4: UInt64 = 9650029242287828579
    private static let p5: UInt64 = 2870177450012600261
    private var v1 = p1 &+ p2
    private var v2 = p2
    private var v3: UInt64 = 0
    private var v4: UInt64 = 0 &- p1
    private var total: UInt64 = 0
    private var tail: [UInt8] = []
    private static func rotate(_ x: UInt64, _ n: UInt64) -> UInt64 { (x << n) | (x >> (64 - n)) }
    private static func word(_ bytes: [UInt8], _ i: Int, _ count: Int = 8) -> UInt64 {
        var value: UInt64 = 0
        for j in 0..<count { value |= UInt64(bytes[i + j]) << (8 * j) }
        return value
    }
    private static func round(_ acc: UInt64, _ input: UInt64) -> UInt64 {
        rotate(acc &+ input &* p2, 31) &* p1
    }
    mutating func update(_ bytes: ArraySlice<UInt8>) {
        total &+= UInt64(bytes.count)
        let data = tail + bytes
        var i = 0
        while i + 32 <= data.count {
            v1 = Self.round(v1, Self.word(data, i))
            v2 = Self.round(v2, Self.word(data, i + 8))
            v3 = Self.round(v3, Self.word(data, i + 16))
            v4 = Self.round(v4, Self.word(data, i + 24))
            i += 32
        }
        tail = Array(data[i...])
    }
    var value: UInt64 {
        var h = Self.p5
        if total >= 32 {
            h = Self.rotate(v1, 1) &+ Self.rotate(v2, 7) &+ Self.rotate(v3, 12) &+ Self.rotate(v4, 18)
            for v in [v1, v2, v3, v4] { h = (h ^ Self.round(0, v)) &* Self.p1 &+ Self.p4 }
        }
        h &+= total
        var i = 0
        while i + 8 <= tail.count {
            h ^= Self.round(0, Self.word(tail, i))
            h = Self.rotate(h, 27) &* Self.p1 &+ Self.p4
            i += 8
        }
        if i + 4 <= tail.count {
            h ^= Self.word(tail, i, 4) &* Self.p1
            h = Self.rotate(h, 23) &* Self.p2 &+ Self.p3
            i += 4
        }
        while i < tail.count {
            h ^= UInt64(tail[i]) &* Self.p5
            h = Self.rotate(h, 11) &* Self.p1
            i += 1
        }
        h ^= h >> 33; h &*= Self.p2
        h ^= h >> 29; h &*= Self.p3
        return h ^ (h >> 32)
    }
}

/// Every file on a card by size and date. A change can be on disk before its
/// event arrives, so a release compares this with the card at that moment.
struct CardListing: Equatable {
    struct File: Equatable {
        let size: Int64
        let mtimeNs: Int64
        let type: UInt16
    }
    private(set) var files: [String: File] = [:]

    init?(_ root: String) {
        var failed = false
        guard let walker = FileManager.default.enumerator(
            at: URL(fileURLWithPath: root), includingPropertiesForKeys: nil, options: [],
            errorHandler: { _, _ in failed = true; return false }) else { return nil }
        while let url = walker.nextObject() as? URL {
            if MutationEventFilter.isEngineJunk(url.lastPathComponent) { walker.skipDescendants(); continue }
            var st = stat()
            guard lstat(url.path, &st) == 0 else { return nil }
            if st.st_mode & S_IFMT == S_IFDIR { continue }
            files[url.path] = File(size: Int64(st.st_size),
                                   mtimeNs: Int64(st.st_mtimespec.tv_sec) * 1_000_000_000
                                       + Int64(st.st_mtimespec.tv_nsec),
                                   type: UInt16(st.st_mode & S_IFMT))
        }
        if failed || files.isEmpty { return nil }
    }
}

/// Which event paths a watcher may disregard. Deliberately narrow: only
/// names macOS itself writes into any folder it displays or indexes.
struct MutationEventFilter: Sendable {
    let isIgnorable: @Sendable (String) -> Bool
    /// Also drop events that only changed metadata (xattrs, inode fields)
    /// on the paths that remain. Source watchers only: see `sourceJunk`.
    var ignoresMetadataOnly = false

    /// Exactly what the engine never copies (dumptruck/ignore.py
    /// IGNORE_NAMES + IGNORE_PATTERNS; keep the two lists in step), matched
    /// on any path component below the watched card, because the engine
    /// skips a junk directory whole.
    static let engineJunkNames: Set<String> = [
        ".DS_Store", ".Trashes", ".TemporaryItems", ".Spotlight-V100", ".fseventsd",
        ".metadata_never_index", ".com.apple.timemachine.donotpresent",
        ".DocumentRevisions-V100", ".MobileBackups", ".PKInstallSandboxManager",
        "System Volume Information", "$RECYCLE.BIN", "Thumbs.db", "desktop.ini",
    ]
    static func isEngineJunk(_ name: String) -> Bool {
        if engineJunkNames.contains(name) { return true }
        return name.hasPrefix("._") || name.hasPrefix(".dumptruck-")
            || name.contains(".dumptruck-partial-")
            || name.hasPrefix(".DocumentRevisions-V100") || name.hasPrefix(".Spotlight-V100")
            || name.hasPrefix(".MobileBackups")
    }

    /// Browsing a card in Finder must not cost the offload (Joshua,
    /// 2026-09-28: "in Offshoot I can open stuff in Finder all the time").
    /// A Finder visit writes .DS_Store, AppleDouble "._" sidecars (exFAT
    /// cards), and last-opened tags. None of it is copied, and none of it
    /// can change what the engine attests: its checks are size, mtime and
    /// a full byte re-read, and a tag moves none of those. So a source
    /// watcher ignores exactly the engine's junk plus metadata-only events;
    /// any content write, create, delete or rename still fires, as does an
    /// unknown change set (forced). Paths outside `root` never match, so
    /// the filter fails closed on anything it cannot place.
    static func sourceJunk(root: String) -> MutationEventFilter {
        // A selection set is a list written once at staging, and FSEvents
        // delivers that write after the watcher arms (Terra GUI test,
        // 2026-10-27). The picked bytes are on the drive, which the engine
        // rescans. Forced events (root deleted, unmount) still fire.
        if LooseSourceStaging.isSelectionSet(root) {
            var all = MutationEventFilter { _ in true }
            all.ignoresMetadataOnly = true
            return all
        }
        let roots = Set([root, (root as NSString).resolvingSymlinksInPath].map {
            $0.hasSuffix("/") ? String($0.dropLast()) : $0
        })
        var filter = MutationEventFilter { path in
            guard let base = roots.first(where: { path.hasPrefix($0 + "/") }) else {
                return false
            }
            let rel = String(path.dropFirst(base.count + 1))
            return (rel as NSString).pathComponents.contains {
                MutationEventFilter.isEngineJunk($0)
            }
        }
        filter.ignoresMetadataOnly = true
        return filter
    }

    static let destinationJunk = MutationEventFilter { path in
        let name = (path as NSString).lastPathComponent
        if name == ".DS_Store" || name.hasPrefix("._") { return true }
        // Volume-root litter (indexing, trash, event log) lives at the top
        // of the drive, but a lane root is never the volume root, so any
        // of these names under a lane are a component of the path itself.
        let components = (path as NSString).pathComponents
        return components.contains { $0 == ".Spotlight-V100" || $0 == ".fseventsd"
                                     || $0 == ".Trashes" || $0 == ".TemporaryItems" }
    }
}
