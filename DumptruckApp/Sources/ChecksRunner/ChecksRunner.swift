import DumptruckCore
import Foundation

@main
struct ChecksRunner {
    static func main() async {
        // Checks write presets, journals and reports. Without a scratch
        // DUMPTRUCK_HOME they fall back to the operator's real folder, which
        // once overwrote real presets (2026-10-12).
        let home = ProcessInfo.processInfo.environment["DUMPTRUCK_HOME"] ?? ""
        let real = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)
            .first?.appendingPathComponent("Dumptruck").standardizedFileURL.path
        guard !home.isEmpty, URL(fileURLWithPath: home).standardizedFileURL.path != real else {
            FileHandle.standardError.write(Data(("ChecksRunner: refusing to run without DUMPTRUCK_HOME "
                + "set to a scratch folder. Use DumptruckApp/run_checks.sh.\n").utf8))
            exit(2)
        }
        do {
            try await DumptruckChecks.runAll()
        } catch {
            let message = "ChecksRunner: FAIL: \(error)\n"
            FileHandle.standardError.write(Data(message.utf8))
            exit(EXIT_FAILURE)
        }
    }
}
