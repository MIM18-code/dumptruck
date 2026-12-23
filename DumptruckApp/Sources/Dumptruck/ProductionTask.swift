import AppKit
import Combine
import Foundation

struct ProductionError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

@MainActor
func selectProductionFolder(_ title: String, prompt: String, create: Bool = false) -> String? {
    let panel = NSOpenPanel()
    panel.message = title
    panel.prompt = prompt
    panel.canCreateDirectories = create
    panel.canChooseFiles = false
    panel.canChooseDirectories = true
    panel.allowsMultipleSelection = false
    return panel.runModal() == .OK ? panel.url?.resolvingSymlinksInPath().path : nil
}

/// The shoot-day tools emit a bounded JSON line per result. Read both pipes off
/// the main thread and deliver each line before accepting the next one.
@MainActor
final class ProductionTask: ObservableObject {
    @Published private(set) var running = false
    @Published private(set) var stopping = false
    @Published var error: String?
    @Published var detail = ""
    /// Names one run, so a caller can tell its own result from a later one.
    private(set) var id: UUID?
    private var process: Process?

    /// Drops the last run's name and error, so nobody reads them as current.
    func reset() {
        guard !running else { return }
        (id, error, detail) = (nil, nil, "")
    }

    func stop() {
        guard let process, process.isRunning, !stopping else { return }
        stopping = true
        process.interrupt()
    }

    func start(_ model: AppModel, module: String, arguments: [String],
               media: [String] = [], consume: @escaping @MainActor (Data) throws -> Void,
               finished: @escaping @MainActor (Bool) -> Void = { _ in }) {
        guard !running else { return }
        let run = UUID()
        id = run
        error = nil
        detail = ""
        if let reason = model.beginMediaTask(run, paths: media) {
            error = reason
            finished(false)
            return
        }
        let child = Process()
        child.executableURL = URL(fileURLWithPath: model.enginePython)
        child.arguments = ["-u", "-m", "dumptruck.\(module)"] + arguments
        child.currentDirectoryURL = URL(fileURLWithPath: model.engineRoot)
        child.environment = EngineRootResolver.processEnvironment(root: model.engineRoot)
        let out = Pipe(), err = Pipe()
        child.standardInput = FileHandle.nullDevice
        child.standardOutput = out
        child.standardError = err
        do { try child.run() }
        catch {
            model.endMediaTask(run)
            self.error = error.localizedDescription
            finished(false)
            return
        }
        process = child
        running = true
        let activity = ProcessInfo.processInfo.beginActivity(options: [.idleSystemSleepDisabled],
                                                            reason: "Checking media in Dumptruck")
        let diagnostic = Task.detached(priority: .utility) {
            var tail = Data()
            let handle = err.fileHandleForReading
            while let chunk = try? handle.read(upToCount: 16384), !chunk.isEmpty {
                tail.append(chunk)
                tail = tail.suffix(16384)
            }
            return String(decoding: tail, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let worker = Task.detached(priority: .utility) {
            var buffer = Data()
            var problem: String?
            let handle = out.fileHandleForReading
            do {
                while let chunk = try handle.read(upToCount: 65536), !chunk.isEmpty {
                    if problem != nil { continue }
                    buffer.append(chunk)
                    do {
                        while let newline = buffer.firstIndex(of: 10) {
                            let line = Data(buffer[..<newline])
                            buffer.removeSubrange(...newline)
                            if !line.isEmpty { try await consume(line) }
                        }
                        if buffer.count > 8 * 1024 * 1024 {
                            throw ProductionError("There is too much output to show. Try a smaller folder or a single roll.")
                        }
                    } catch {
                        problem = error.localizedDescription
                        if child.isRunning { child.interrupt() }
                    }
                }
            } catch {
                problem = error.localizedDescription
                try? handle.close()
                if child.isRunning { child.interrupt() }
            }
            child.waitUntilExit()
            let reason = await diagnostic.value
            if let problem { return problem }
            if child.terminationStatus != 0 {
                return reason.isEmpty ? "The task stopped before finishing. Try again." : reason
            }
            return buffer.isEmpty ? "" : "The task returned an incomplete result. Try again."
        }
        Task {
            let failure = await worker.value
            if stopping { error = "Stopped. Run the check again before relying on these results." }
            else if !failure.isEmpty { error = failure }
            process = nil
            stopping = false
            running = false
            ProcessInfo.processInfo.endActivity(activity)
            model.endMediaTask(run)
            finished(error == nil)
        }
    }
}
