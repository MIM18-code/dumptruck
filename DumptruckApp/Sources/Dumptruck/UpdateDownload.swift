import CryptoKit
import Darwin
import Foundation

/// Stage a disk image in the installer's private temporary directory. The
/// installer checks the signature, channel and version on every path.
enum UpdateDownload {
    private enum Failure: String, LocalizedError {
        case unavailable = "Couldn’t download the update. Try again later."
        case privateAccess = "Couldn’t get the private update. Sign in with the GitHub CLI or use Choose Disk Image…"
        case checksum = "The disk image doesn’t match GitHub’s checksum. Download it again."
        case local = "Couldn’t copy that disk image. Choose a readable .dmg file and check the free space on this Mac."

        var errorDescription: String? { rawValue }
    }

    static func fetch(_ update: AvailableUpdate, privateRepo: String?, into directory: URL) async throws -> URL {
        try Task.checkCancellation()
        let version = update.version
        guard version.range(of: #"\A[0-9]+(\.[0-9]+){1,3}\z"#, options: .regularExpression) != nil else {
            throw Failure.unavailable
        }
        let image = directory.appendingPathComponent(UUID().uuidString + ".dmg")
        do {
            let expected: String
            if let repo = privateRepo {
                expected = try await privateImage(repo, version: version, image: image)
            } else {
                let path = "https://github.com/MIM18-code/dumptruck/releases/download/v\(version)-beta/Dumptruck-\(version)-beta-arm64.dmg"
                guard let url = update.downloadURL, url.absoluteString == path,
                      let digest = update.digest, validDigest(digest) else { throw Failure.unavailable }
                expected = digest
                let session = URLSession(configuration: .ephemeral)
                defer { session.invalidateAndCancel() }
                var request = URLRequest(url: url)
                request.setValue("Dumptruck", forHTTPHeaderField: "User-Agent")
                let (file, response) = try await session.download(for: request, delegate: Redirects())
                defer { try? FileManager.default.removeItem(at: file) }
                guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw Failure.unavailable }
                try Task.checkCancellation()
                try FileManager.default.moveItem(at: file, to: image)
            }
            try verify(image, expected: expected)
            try Task.checkCancellation()
            return image
        } catch {
            try? FileManager.default.removeItem(at: image)
            try Task.checkCancellation()
            // Network errors can include signed URLs. Never hand them to the UI.
            throw error as? Failure ?? .unavailable
        }
    }

    private final class Redirects: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest,
                        completionHandler: @escaping (URLRequest?) -> Void) {
            guard let url = request.url, url.scheme == "https",
                  url.host == "release-assets.githubusercontent.com",
                  url.port == nil, url.user == nil, url.password == nil else {
                completionHandler(nil)
                return
            }
            completionHandler(request)
        }
    }

    private static func validDigest(_ text: String) -> Bool {
        text.utf8.count == 64 && text.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    private static func verify(_ image: URL, expected: String) throws {
        let file = try FileHandle(forReadingFrom: image)
        defer { try? file.close() }
        var hash = SHA256()
        while true {
            try Task.checkCancellation()
            guard let data = try file.read(upToCount: 1024 * 1024), !data.isEmpty else { break }
            hash.update(data: data)
        }
        let digest = hash.finalize().map { String(format: "%02x", $0) }.joined()
        guard digest == expected else { throw Failure.checksum }
    }

    private struct Release: Decodable {
        let tag_name: String
        let draft: Bool
        let assets: [Asset]
        struct Asset: Decodable {
            let id: Int64
            let name: String
            let state: String
            let digest: String?
        }
    }

    private static func privateImage(_ repo: String, version: String, image: URL) async throws -> String {
        guard repo.range(of: #"\A[A-Za-z0-9][-A-Za-z0-9]*/[A-Za-z0-9][-A-Za-z0-9_.]*\z"#,
                         options: .regularExpression) != nil else { throw Failure.privateAccess }
        let tag = "v\(version)-beta"
        let metadata = image.appendingPathExtension("json")
        defer { try? FileManager.default.removeItem(at: metadata) }
        try await github("repos/\(repo)/releases/tags/\(tag)", binary: false, output: metadata)
        guard let release = try? JSONDecoder().decode(Release.self, from: Data(contentsOf: metadata)),
              !release.draft, release.tag_name == tag,
              let asset = release.assets.first(where: { $0.name == "Dumptruck-\(version)-private-arm64.dmg" }),
              asset.state == "uploaded", asset.id > 0,
              let hash = asset.digest, hash.hasPrefix("sha256:"),
              validDigest(String(hash.dropFirst(7))) else { throw Failure.privateAccess }
        try await github("repos/\(repo)/releases/assets/\(asset.id)", binary: true, output: image)
        return String(hash.dropFirst(7))
    }

    private static func github(_ path: String, binary: Bool, output: URL) async throws {
        try Task.checkCancellation()
        guard let gh = ["/opt/homebrew/bin/gh", "/usr/local/bin/gh"].first(where: {
            FileManager.default.isExecutableFile(atPath: $0)
        }) else { throw Failure.privateAccess }
        let fd = open(output.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw Failure.local }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: gh)
        let mime = binary ? "application/octet-stream" : "application/vnd.github+json"
        process.arguments = ["api", "--hostname", "github.com", "-H", "Accept: \(mime)", path]
        // Only use the operator's signed-in CLI. Inherited tokens, hosts,
        // proxies, debug settings and interactive prompts stay out of this run.
        process.environment = ["HOME": FileManager.default.homeDirectoryForCurrentUser.path,
                               "PATH": "/usr/bin:/bin", "GH_PROMPT_DISABLED": "1",
                               "GH_NO_UPDATE_NOTIFIER": "1"]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = file
        process.standardError = FileHandle.nullDevice
        let ok = await withTaskCancellationHandler {
            await withCheckedContinuation { done in
                process.terminationHandler = { done.resume(returning: $0.terminationStatus == 0) }
                do {
                    try process.run()
                    if Task.isCancelled && process.isRunning { process.terminate() }
                } catch {
                    done.resume(returning: false)
                }
            }
        } onCancel: {
            if process.isRunning { process.terminate() }
        }
        try Task.checkCancellation()
        guard ok else { throw Failure.privateAccess }
    }

    /// Run on the installer's worker. Copy the selected regular file by
    /// descriptor so a path change cannot redirect the copy to a symlink.
    static func copyLocal(_ file: URL, into directory: URL) throws -> URL {
        try Task.checkCancellation()
        guard file.isFileURL, (file.host ?? "").isEmpty || file.host == "localhost",
              !file.path.utf8.contains(0), file.pathExtension.lowercased() == "dmg" else { throw Failure.local }
        let source = open(file.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard source >= 0 else { throw Failure.local }
        defer { close(source) }
        var st = stat()
        guard fstat(source, &st) == 0, st.st_mode & S_IFMT == S_IFREG, st.st_size > 0 else {
            throw Failure.local
        }
        let image = directory.appendingPathComponent(UUID().uuidString + ".dmg")
        let target = open(image.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard target >= 0 else { throw Failure.local }
        defer { close(target) }
        guard fcopyfile(source, target, nil, copyfile_flags_t(COPYFILE_DATA | COPYFILE_XATTR)) == 0,
              !Task.isCancelled else {
            try? FileManager.default.removeItem(at: image)
            try Task.checkCancellation()
            throw Failure.local
        }
        return image
    }
}
