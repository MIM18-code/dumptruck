import Foundation
import Darwin

enum OrphanEngineCheck {

final class FakeInspector: OrphanEngineProcessInspecting {
    var processes: [pid_t: OrphanEngineProcess]
    var signals: [Int32] = []
    var failEnumeration = false
    var onSignal: ((Int32, pid_t) -> Void)?

    init(_ process: OrphanEngineProcess) {
        processes = [process.pid: process]
    }

    func allProcesses() throws -> [OrphanEngineProcess] {
        if failEnumeration {
            throw OrphanEngineInspectionError.unavailable("test enumeration failure")
        }
        return Array(processes.values)
    }

    func process(pid: pid_t) throws -> OrphanEngineProcess {
        guard let process = processes[pid] else {
            throw OrphanEngineInspectionError.processGone
        }
        return process
    }

    @discardableResult
    func send(signal: Int32, to pid: pid_t) -> Bool {
        signals.append(signal)
        onSignal?(signal, pid)
        return true
    }
}

static func require(_ condition: @autoclosure () -> Bool, _ message: String) {
    guard condition() else { fatalError(message) }
}

/// The real inspector on this Mac: root-owned daemons answer EPERM and must
/// be skipped, not turn into a recovery block (round 7, R7-02).
static func checkSystemInspectorSkipsInaccessibleProcesses() {
    let inspector = SystemOrphanEngineProcessInspector()
    do {
        let processes = try inspector.allProcesses()
        require(processes.contains(where: { $0.pid == getpid() }),
                "the system inspector must list this process")
        require(!processes.contains(where: { $0.pid == 1 }), "launchd is never inspected")
    } catch {
        fatalError("the system inspector must not fail on unreadable system processes: \(error)")
    }
    do {
        _ = try inspector.process(pid: 1)
        // launchd may be inspectable on some configurations; that is fine.
    } catch OrphanEngineInspectionError.inaccessible {
        // expected on a standard Mac
    } catch {
        fatalError("an unreadable process must be reported as inaccessible, got \(error)")
    }
}

/// A real process with more arguments than any engine launch (another
/// tool's `ls` of 1000+ frame paths) must be skipped by the full scan, not
/// fail it; looked up by PID it is reported, never matched.
static func checkSystemInspectorSkipsOversizedArguments() {
    let child = Process()
    child.executableURL = URL(fileURLWithPath: "/bin/sh")
    child.arguments = ["-c", "sleep 10", "sh"] + (0..<600).map { "arg\($0)" }
    do { try child.run() } catch {
        fatalError("could not start the oversized-argv fixture: \(error)")
    }
    defer { child.terminate(); child.waitUntilExit() }
    let inspector = SystemOrphanEngineProcessInspector()
    do {
        _ = try inspector.process(pid: child.processIdentifier)
        fatalError("a 600-argument process must not be inspectable as an engine")
    } catch OrphanEngineInspectionError.oversizedArguments(let pid) {
        require(pid == child.processIdentifier, "oversized error names the wrong pid")
    } catch {
        fatalError("an oversized argv must be reported as oversizedArguments, got \(error)")
    }
    do {
        let processes = try inspector.allProcesses()
        require(!processes.contains(where: { $0.pid == child.processIdentifier }),
                "the scan must skip the oversized process")
        require(processes.contains(where: { $0.pid == getpid() }),
                "the scan must still list this process")
    } catch {
        fatalError("an oversized argv must not fail the whole scan: \(error)")
    }
}

/// The shipped .venv/bin/python is a /bin/sh wrapper that execs the real
/// interpreter (make_dmg.sh, prepare_runtime.py). A real process started
/// through such a wrapper must still be found and stopped, so recovery
/// cannot rely on the executable path or argv[0].
static func checkRealWrapperProcessIsRecovered() {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("dumptruck-orphan-\(UUID().uuidString)")
    let bin = root.appendingPathComponent(".venv/bin")
    do {
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
    } catch {
        fatalError("could not create the wrapper fixture: \(error)")
    }
    defer { try? FileManager.default.removeItem(at: root) }
    let wrapper = bin.appendingPathComponent("python")
    do {
        try "#!/bin/sh\nexec /usr/bin/perl \"$@\"\n".write(to: wrapper, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: wrapper.path)
    } catch {
        fatalError("could not write the wrapper fixture: \(error)")
    }
    // perl runs the sleep and ignores everything after "--".
    let identity = OrphanEngineLaunchIdentity(
        executablePath: wrapper.path, currentDirectory: root.path,
        arguments: ["-e", "sleep 30", "--", "-m", "dumptruck.cli", "offload",
                    "/Volumes/CARD", "/Volumes/DEST"],
        runID: UUID())
    let child = Process()
    child.executableURL = wrapper
    child.currentDirectoryURL = root
    child.arguments = identity.expectedArguments
    do { try child.run() } catch {
        fatalError("could not start the wrapper fixture: \(error)")
    }
    defer { if child.isRunning { child.terminate() }; child.waitUntilExit() }
    let inspector = SystemOrphanEngineProcessInspector()
    // Wait for the wrapper to exec perl, as a real orphan would have long ago.
    let deadline = Date().addingTimeInterval(5)
    var execed = false
    while Date() < deadline {
        if let current = try? inspector.process(pid: child.processIdentifier),
           current.arguments.count == identity.expectedArguments.count + 1,
           Array(current.arguments.dropFirst()) == identity.expectedArguments {
            require(current.arguments.first != wrapper.path,
                    "the wrapper fixture did not replace argv[0]")
            execed = true
            break
        }
        Thread.sleep(forTimeInterval: 0.02)
    }
    require(execed, "the wrapper fixture never exec'd perl")
    let result = OrphanEngineRecovery(inspector: inspector).recover(identity: identity)
    require(result == .terminated, "a real engine behind the shell wrapper was not recovered: \(result)")
}

static func run() {

    checkSystemInspectorSkipsOversizedArguments()
    checkSystemInspectorSkipsInaccessibleProcesses()
    checkRealWrapperProcessIsRecovered()
let runID = UUID()
let executable = "/tmp/dumptruck-engine/.venv/bin/python"
let cwd = "/tmp/dumptruck-engine"
let baseArguments = ["-m", "dumptruck.cli", "offload", "/Volumes/CARD", "/Volumes/DEST",
                     "--label", "CARD", "--json"]
let identity = OrphanEngineLaunchIdentity(executablePath: executable,
                                           currentDirectory: cwd,
                                           arguments: baseArguments,
                                           runID: runID)
func process(birth: UInt64 = 1, arguments: [String]? = nil) -> OrphanEngineProcess {
    OrphanEngineProcess(pid: 4242, birthSeconds: birth, birthMicroseconds: 7,
                        executablePath: executable,
                        arguments: arguments ?? [executable] + identity.expectedArguments,
                        currentDirectory: cwd)
}

// A stubborn exact match gets bounded TERM, then KILL, and disappears before
// recovery returns. No shell, PID-only lookup, or substring parsing is used.
let termThenKill = FakeInspector(process())
termThenKill.onSignal = { signal, pid in
    if signal == SIGKILL { termThenKill.processes.removeValue(forKey: pid) }
}
let result = OrphanEngineRecovery(inspector: termThenKill,
                                  sleep: { _ in }, now: { Date() },
                                  termGrace: 0, killGrace: 0)
    .recover(identity: identity)
require(result == .terminated, "stubborn orphan was not terminated")
require(termThenKill.signals == [SIGCONT, SIGTERM, SIGKILL],
        "recovery did not use bounded TERM then KILL")

// An orphan left paused (SIGSTOP) only acts on TERM after CONT, so it exits
// on TERM and never needs KILL.
let stopped = FakeInspector(process())
var stoppedResumed = false
stopped.onSignal = { signal, pid in
    if signal == SIGCONT { stoppedResumed = true }
    if signal == SIGTERM && stoppedResumed { stopped.processes.removeValue(forKey: pid) }
}
let stoppedResult = OrphanEngineRecovery(inspector: stopped,
                                         sleep: { _ in }, now: { Date() },
                                         termGrace: 0, killGrace: 0)
    .recover(identity: identity)
require(stoppedResult == .terminated, "a paused orphan was not stopped")
require(stopped.signals == [SIGCONT, SIGTERM], "a paused orphan needed KILL")

// The bundled wrapper execs the interpreter, so the live orphan shows the
// interpreter as its executable and argv[0]. Records written by 0.6.6 keep
// .venv/bin/python as the executable; both must still match.
let interpreter = "/tmp/dumptruck-engine/python/bin/python3.13"
let wrapped = FakeInspector(OrphanEngineProcess(
    pid: 4242, birthSeconds: 1, birthMicroseconds: 7,
    executablePath: interpreter,
    arguments: [interpreter] + identity.expectedArguments,
    currentDirectory: cwd))
wrapped.onSignal = { signal, pid in
    if signal == SIGKILL { wrapped.processes.removeValue(forKey: pid) }
}
let wrappedResult = OrphanEngineRecovery(inspector: wrapped,
                                         sleep: { _ in }, now: { Date() },
                                         termGrace: 0, killGrace: 0)
    .recover(identity: identity)
require(wrappedResult == .terminated, "an orphan behind the bundled wrapper was not terminated")
require(wrapped.signals == [SIGCONT, SIGTERM, SIGKILL],
        "the wrapped orphan did not get bounded TERM then KILL")

// If the PID is recycled after TERM, recovery must withhold KILL and remain
// visibly blocked instead of touching the replacement process.
let reused = FakeInspector(process())
reused.onSignal = { signal, pid in
    if signal == SIGTERM { reused.processes[pid] = process(birth: 99) }
}
let reusedResult = OrphanEngineRecovery(inspector: reused,
                                        sleep: { _ in }, now: { Date() },
                                        termGrace: 0, killGrace: 0)
    .recover(identity: identity)
require({ if case .blocked = reusedResult { return true }; return false }(),
        "PID reuse was not blocked")
require(reused.signals == [SIGCONT, SIGTERM], "PID-reused process received KILL")

// A process with the same engine shape but a different run token is not ours;
// it may be a new operator-started transfer and must interlock Start visibly.
let wrongToken = FakeInspector(process(arguments: [executable] + baseArguments
                                       + ["--gui-run-id", UUID().uuidString]))
let wrongResult = OrphanEngineRecovery(inspector: wrongToken,
                                       sleep: { _ in }, now: { Date() },
                                       termGrace: 0, killGrace: 0)
    .recover(identity: identity)
require({ if case .blocked = wrongResult { return true }; return false }(),
        "mismatched run token was treated as gone")
require(wrongToken.signals.isEmpty, "mismatched process was signalled")

// Two parallel jobs from one crash each leave an exact orphan. Each record
// stops its own engine; neither blocks the other.
let siblingIdentity = OrphanEngineLaunchIdentity(executablePath: executable,
                                                  currentDirectory: cwd,
                                                  arguments: baseArguments,
                                                  runID: UUID())
let siblingProcess = OrphanEngineProcess(pid: 4243, birthSeconds: 1, birthMicroseconds: 7,
                                         executablePath: executable,
                                         arguments: [executable] + siblingIdentity.expectedArguments,
                                         currentDirectory: cwd)
let siblings = FakeInspector(process())
siblings.processes[4243] = siblingProcess
var siblingSignalled: [pid_t] = []
siblings.onSignal = { signal, pid in
    siblingSignalled.append(pid)
    if signal == SIGTERM { siblings.processes.removeValue(forKey: pid) }
}
let siblingRecovery = OrphanEngineRecovery(inspector: siblings,
                                           sleep: { _ in }, now: { Date() },
                                           termGrace: 0, killGrace: 0)
require(siblingRecovery.recover(identity: identity, otherLiveIdentities: [siblingIdentity]) == .terminated,
        "a sibling orphan blocked recovery of this record")
require(siblingSignalled == [4242, 4242], "recovery signalled another record's engine")
require(siblingRecovery.recover(identity: siblingIdentity, otherLiveIdentities: [identity]) == .terminated,
        "the second sibling orphan was not recovered")
require(siblingSignalled == [4242, 4242, 4243, 4243], "the second sibling was not signalled on its own")

// An engine-like process that no live record explains still blocks both.
let unexplained = FakeInspector(process())
unexplained.processes[4243] = siblingProcess
unexplained.processes[4244] = OrphanEngineProcess(
    pid: 4244, birthSeconds: 1, birthMicroseconds: 7, executablePath: executable,
    arguments: [executable] + baseArguments + ["--gui-run-id", UUID().uuidString],
    currentDirectory: cwd)
let unexplainedRecovery = OrphanEngineRecovery(inspector: unexplained,
                                               sleep: { _ in }, now: { Date() },
                                               termGrace: 0, killGrace: 0)
for (mine, other) in [(identity, siblingIdentity), (siblingIdentity, identity)] {
    let blocked = unexplainedRecovery.recover(identity: mine, otherLiveIdentities: [other])
    require({ if case .blocked = blocked { return true }; return false }(),
            "an unexplained engine did not block recovery")
}
require(unexplained.signals.isEmpty, "a process was signalled despite an unexplained engine")

let unavailable = FakeInspector(process())
unavailable.failEnumeration = true
let unavailableResult = OrphanEngineRecovery(inspector: unavailable)
    .recover(identity: identity)
require({ if case .blocked = unavailableResult { return true }; return false }(),
        "inspection failure did not block recovery")

print("OrphanEngineCheck: all assertions passed")
}
}
