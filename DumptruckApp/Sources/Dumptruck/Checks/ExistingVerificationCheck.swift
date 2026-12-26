import Foundation

enum ExistingVerificationCheck {

static func require(_ condition: @autoclosure () -> Bool, _ message: String) {
    guard condition() else { fatalError(message) }
}

static func requireThrows(_ body: () throws -> Void, _ message: String) {
    do {
        try body()
        fatalError(message)
    } catch {
        // Expected.
    }
}

static func run() throws {
let cleanLine = """
{"event":"verify_done","passed":3,"failed":[],"missing":[],"new":[],"unverifiable":[],"chain_problems":[],"seconds":1.25,"protocol":3,"f_nocache":true,"report_paths":["/Volumes/DEST/Reports/report.html"],"custody_paths":["/Volumes/DEST/ascmhl/CARD.mhl"]}
"""
let cleanJSON = Data(cleanLine.utf8)

let clean = try ExistingVerificationProtocolParser.parseLine(cleanJSON)
require(clean.passed == 3, "clean summary lost passed count")
require(clean.isClean, "clean summary was not clean")
require(clean.protocolVersion == 3, "clean summary protocol was not exact v3")
require(clean.fNocache, "clean summary lost F_NOCACHE status")
require(clean.reportPaths == ["/Volumes/DEST/Reports/report.html"],
        "emitted report path was not retained")
require(clean.custodyPaths == ["/Volumes/DEST/ascmhl/CARD.mhl"],
        "emitted custody path was not retained")

// Framing must tolerate pipe chunks splitting the JSON object, but only one
// terminal event is permitted and EOF must land on a complete line.
var stream = ExistingVerificationJSONStream()
for chunk in stride(from: 0, to: cleanLine.count, by: 7) {
    let start = cleanLine.index(cleanLine.startIndex, offsetBy: chunk)
    let end = cleanLine.index(start, offsetBy: min(7, cleanLine.distance(from: start, to: cleanLine.endIndex)))
    try stream.append(Data(cleanLine[start..<end].utf8))
}
try stream.append(Data("\n".utf8))
let reassembled = try stream.finish()
require(reassembled == clean, "fragmented JSON did not reassemble")

requireThrows({ _ = try ExistingVerificationProtocolParser.parseLine(
    Data("{\"event\":\"job_done\"}".utf8)) },
              "wrong/missing event was accepted")
requireThrows({ _ = try ExistingVerificationProtocolParser.parseLine(
    Data("{\"event\":\"verify_done\",\"passed\":0,\"failed\":[],\"missing\":[],\"new\":[],\"unverifiable\":[],\"chain_problems\":[],\"seconds\":0,\"surprise\":1}".utf8)) },
              "unknown protocol field was accepted")
requireThrows({ _ = try ExistingVerificationProtocolParser.parseLine(
    Data("{\"event\":\"verify_done\",\"passed\":0.5,\"failed\":[],\"missing\":[],\"new\":[],\"unverifiable\":[],\"chain_problems\":[],\"seconds\":0}".utf8)) },
              "fractional protocol count was accepted")
requireThrows({ _ = try ExistingVerificationProtocolParser.parseLine(
    Data("{\"event\":\"verify_done\",\"passed\":0,\"failed\":[],\"missing\":[],\"new\":[],\"unverifiable\":[],\"chain_problems\":[],\"seconds\":0,\"protocol\":99}".utf8)) },
              "protocol mismatch was accepted")
requireThrows({ _ = try ExistingVerificationProtocolParser.parseLine(
    Data("{\"event\":\"verify_done\",\"passed\":0,\"failed\":[],\"missing\":[],\"new\":[],\"unverifiable\":[],\"chain_problems\":[],\"seconds\":0,\"f_nocache\":false}".utf8)) },
              "missing exact protocol was accepted")
requireThrows({ _ = try ExistingVerificationProtocolParser.parseLine(
    Data("{\"event\":\"verify_done\",\"passed\":0,\"failed\":[],\"missing\":[],\"new\":[],\"unverifiable\":[],\"chain_problems\":[],\"seconds\":0,\"protocol\":3,\"f_nocache\":false,\"report_paths\":[\"/tmp/../etc/passwd\"]}".utf8)) },
              "non-canonical emitted path was accepted")

// A badly damaged card sends only the first part of each long list plus the
// true totals. The totals must carry through, and can never undercount a list.
let shortened = try ExistingVerificationProtocolParser.parseLine(Data("""
{"event":"verify_done","passed":5,"failed":[],"missing":["A.dng","B.dng"],"new":[],"unverifiable":[],"chain_problems":[],"seconds":1,"protocol":3,"f_nocache":true,"failed_count":0,"missing_count":30000,"new_count":0,"unverifiable_count":0,"chain_problems_count":0}
""".utf8))
require(shortened.missing.count == 2 && shortened.missingCount == 30000,
        "missing total was not kept")
require(!shortened.isClean && shortened.issueCount == 30000,
        "a shortened list with a large total read as clean or undercounted")
let blocked = AuditRow(path: "/Volumes/Backup/Roll", summary: shortened, confirmation: nil,
                       repairUnavailable: "Make a fresh copy in another folder.")
require(blocked.details.first == blocked.repairUnavailable
        && blocked.details.contains("Missing: A.dng"),
        "a drive without safe replacement lost its recovery advice or the missing filename")
let countOnly = ExistingVerificationSummary(
    passed: 0, failed: [], missing: [], new: [], unverifiable: [],
    chainProblems: [], seconds: 0, failedCount: 7)
require(!countOnly.isClean, "a failure total with an empty list read as clean")
let roundTrip = try JSONDecoder().decode(ExistingVerificationSummary.self,
                                         from: JSONEncoder().encode(shortened))
require(roundTrip == shortened, "totals were lost on a save and reload")
requireThrows({ _ = try ExistingVerificationProtocolParser.parseLine(Data("""
{"event":"verify_done","passed":0,"failed":["A.mov","B.mov"],"missing":[],"new":[],"unverifiable":[],"chain_problems":[],"seconds":0,"protocol":3,"f_nocache":false,"failed_count":1}
""".utf8)) }, "a total smaller than its list was accepted")

var truncated = ExistingVerificationJSONStream()
try truncated.append(Data(cleanJSON.prefix(30)))
requireThrows({ _ = try truncated.finish() }, "truncated JSON line was accepted")

var oversizedCompleteLine = ExistingVerificationJSONStream()
do {
    var oversized = Data(repeating: 0x20,
                         count: ExistingVerificationJSONStream.maximumLineBytes + 1)
    oversized.append(0x0A)
    try oversizedCompleteLine.append(oversized)
    fatalError("newline-terminated oversized JSON line was accepted")
} catch let error as ExistingVerificationProtocolError {
    require(error == .lineTooLong,
            "oversized complete line failed for the wrong reason: \(error)")
}

var twoEvents = ExistingVerificationJSONStream()
try twoEvents.append(cleanJSON + Data("\n".utf8))
requireThrows({ try twoEvents.append(cleanJSON + Data("\n".utf8)) },
              "second terminal event was accepted")

let dirty = ExistingVerificationSummary(
    passed: 2, failed: ["A.mov"], missing: [], new: ["new.txt"],
    unverifiable: [], chainProblems: [], seconds: 2)
switch ExistingVerificationEvaluator.settle(exitStatus: 0, cancelled: false,
                                             protocolError: nil,
                                             summary: clean, stderr: "") {
case .verified: break
case .failed: fatalError("clean zero-exit verification was not verified")
}
for (count, cold) in [(0, true), (3, false)] {
    let unproven = ExistingVerificationSummary(
        passed: count, failed: [], missing: [], new: [], unverifiable: [],
        chainProblems: [], seconds: 0, fNocache: cold)
    let result = ExistingVerificationEvaluator.settle(
        exitStatus: 0, cancelled: false, protocolError: nil, summary: unproven, stderr: "")
    require(!result.isVerified && result.cardSummary == nil,
            "a possibly cached or empty check could erase a previous damage warning")
}
switch ExistingVerificationEvaluator.settle(exitStatus: 0, cancelled: false,
                                             protocolError: nil,
                                             summary: dirty, stderr: "") {
case .verified: fatalError("dirty summary was upgraded to verified")
case let .failed(reason, _): require(reason.contains("1 failed checksum"), "dirty reason lost: \(reason)")
}
// The engine exits 1 whenever it finds damage; the headline must report the
// damage, not call the check itself untrusted.
switch ExistingVerificationEvaluator.settle(exitStatus: 1, cancelled: false,
                                             protocolError: nil,
                                             summary: dirty, stderr: "") {
case .verified: fatalError("dirty nonzero summary was upgraded to verified")
case let .failed(reason, _):
    require(reason.contains("1 failed checksum") && reason.contains("1 file not in the checksum list")
            && !reason.contains("not trusted") && !reason.contains("status 1"),
            "damage found on exit 1 read as an untrusted check: \(reason)")
}
let newOnly = ExistingVerificationSummary(
    passed: 2, failed: [], missing: [], new: ["new.txt", "b.txt"],
    unverifiable: [], chainProblems: [], seconds: 2)
switch ExistingVerificationEvaluator.settle(exitStatus: 1, cancelled: false,
                                             protocolError: nil,
                                             summary: newOnly, stderr: "") {
case .verified: fatalError("new-file-only summary was upgraded to verified")
case let .failed(reason, _):
    require(reason.contains("2 files not in the checksum list") && !reason.contains("failed")
            && reason.contains("incomplete"), "new-file-only reason: \(reason)")
}
switch ExistingVerificationEvaluator.settle(exitStatus: 0, cancelled: false,
                                             protocolError: "bad frame",
                                             summary: nil, stderr: "") {
case .verified: fatalError("protocol error was upgraded to verified")
case let .failed(reason, _): require(reason.contains("not trusted"), "protocol error lost its warning")
}
switch ExistingVerificationEvaluator.settle(exitStatus: 0, cancelled: true,
                                             protocolError: nil,
                                             summary: clean, stderr: "") {
case .verified: fatalError("cancelled verification was upgraded to verified")
case let .failed(reason, _): require(reason.contains("cancelled"), "cancel reason lost")
}
switch ExistingVerificationEvaluator.settle(exitStatus: 1, cancelled: false,
                                             protocolError: nil,
                                             summary: clean, stderr: "bad custody") {
case .verified: fatalError("nonzero verification was upgraded to verified")
case let .failed(reason, _): require(reason.contains("status 1"), "exit status was lost")
}
// A drive or parent folder asks for a card folder instead of reading as
// broken custody; it still never verifies.
let parentFolder = ExistingVerificationSummary(
    passed: 0, failed: [], missing: [], new: [], unverifiable: [],
    chainProblems: ["no ascmhl/ generations found",
                    "this folder holds card folders (A001); choose one card folder to verify"],
    seconds: 0)
switch ExistingVerificationEvaluator.settle(exitStatus: 1, cancelled: false,
                                             protocolError: nil,
                                             summary: parentFolder, stderr: "") {
case .verified: fatalError("a parent folder was upgraded to verified")
case let .failed(reason, _):
    require(reason.contains("choose one card folder") && reason.contains("(A001)"),
            "parent folder reason did not name the card folders: \(reason)")
}
let noHistoryFolder = ExistingVerificationSummary(
    passed: 0, failed: [], missing: [], new: [], unverifiable: [],
    chainProblems: ["no ascmhl/ generations found"], seconds: 0)
switch ExistingVerificationEvaluator.settle(exitStatus: 1, cancelled: false,
                                             protocolError: nil,
                                             summary: noHistoryFolder, stderr: "") {
case .verified: fatalError("a folder with no history was upgraded to verified")
case let .failed(reason, _):
    require(reason.contains("Choose a card folder"), "no-history reason lost: \(reason)")
}

// Only a trusted clean result, or damage, may go on the job card.
func cardSummary(exit: Int32, cancelled: Bool,
                 _ summary: ExistingVerificationSummary) -> ExistingVerificationSummary? {
    ExistingVerificationEvaluator.settle(exitStatus: exit, cancelled: cancelled,
                                         protocolError: nil, summary: summary,
                                         stderr: "").cardSummary
}
require(cardSummary(exit: 1, cancelled: false, clean) == nil,
        "a clean summary with a nonzero exit reached the card")
require(cardSummary(exit: 0, cancelled: true, clean) == nil,
        "a clean summary from a cancelled run reached the card")
require(cardSummary(exit: 1, cancelled: false, dirty) == dirty,
        "damage from a nonzero exit did not reach the card")
require(cardSummary(exit: 0, cancelled: true, dirty) == dirty,
        "damage from a cancelled run did not reach the card")
require(cardSummary(exit: 0, cancelled: false, clean) == clean,
        "a trusted clean result did not reach the card")

// This secondary engine surface must follow the same standalone-repo bundle
// walk as the main transfer model. A hardcoded former workspace path makes
// Verify Existing Offload silently diverge after the app/repo is relocated.
let engineRoot = FileManager.default.temporaryDirectory
    .appendingPathComponent("dumptruck-existing-root-\(UUID().uuidString)")
let engineCLI = engineRoot.appendingPathComponent("dumptruck/cli.py")
let engineBundle = engineRoot.appendingPathComponent("DumptruckApp/build/Dumptruck.app")
try FileManager.default.createDirectory(
    at: engineCLI.deletingLastPathComponent(), withIntermediateDirectories: true)
try FileManager.default.createDirectory(at: engineBundle, withIntermediateDirectories: true)
require(FileManager.default.createFile(atPath: engineCLI.path, contents: Data()),
        "setup: could not create relocated engine marker")
let (engineDefaults, engineSuite) = scratchDefaults("dumptruck-existing-root")
require(ExistingVerificationModel.resolvedEngineRoot(
    bundleURL: engineBundle, defaults: engineDefaults) == engineRoot.path,
        "Verify Existing Offload bypassed bundle-walk engine resolution")
discardScratchDefaults(engineDefaults, suite: engineSuite)
try FileManager.default.removeItem(at: engineRoot)

print("ExistingVerificationCheck: PASS")
}
}
