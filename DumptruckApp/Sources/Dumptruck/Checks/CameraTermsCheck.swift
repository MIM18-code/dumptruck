import Foundation

/// The bundled camera helpers must stay off until the operator agrees to the
/// exact terms shown, and copying must never wait on that answer.
enum CameraTermsCheck {

static func require(_ condition: @autoclosure () -> Bool, _ message: String) {
    guard condition() else { fatalError(message) }
}

static func run() throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent("camera-terms-\(UUID().uuidString)")
    defer { try? fm.removeItem(at: root) }
    try fm.createDirectory(at: root.appendingPathComponent("tools"), withIntermediateDirectories: true)
    try fm.createDirectory(at: root.appendingPathComponent("legal"), withIntermediateDirectories: true)
    let (defaults, suite) = scratchDefaults("camera-terms-check")
    defer { discardScratchDefaults(defaults, suite: suite) }
    func status() -> CameraComponentTerms.Status {
        CameraComponentTerms.status(engineRoot: root.path, defaults: defaults, bundleResources: nil)
    }

    require(status() == .notApplicable, "an engine without helpers has nothing to agree to")
    require(CameraComponentTerms.helpersAllowed(status()), "no helpers must not switch anything off")

    let helper = root.appendingPathComponent("tools/r3d-probe")
    try Data("#!/bin/sh\n".utf8).write(to: helper)
    try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: helper.path)
    require(status() == .unavailable && !CameraComponentTerms.helpersAllowed(status()),
            "helpers without a terms file must stay off")
    require(!CameraComponentTerms.shouldAskAtLaunch(status()), "missing terms must not prompt")

    let terms = root.appendingPathComponent("legal/CAMERA_COMPONENT_TERMS.txt")
    try Data(" \n".utf8).write(to: terms)
    require(status() == .unavailable, "blank terms cannot authorize a helper")
    try Data("Terms v1\n".utf8).write(to: terms)
    guard case .pending(_, let first) = status() else { fatalError("unanswered terms must be pending") }
    require(!CameraComponentTerms.helpersAllowed(status()), "pending terms must keep helpers off")
    require(CameraComponentTerms.shouldAskAtLaunch(status()), "pending terms must ask at launch")
    require(CameraComponentTerms.formatsPresent(engineRoot: root.path) == ["RED"],
            "the sheet must name only the helpers this engine has")

    func environment() -> [String: String] {
        EngineRootResolver.processEnvironment(root: root.path,
            base: ["PATH": "/usr/bin", "DUMPTRUCK_CAMERA_TERMS_SHA256": first,
                   "DUMPTRUCK_CAMERA_HELPERS": "1"], defaults: defaults)
    }
    let off = environment()
    require(off["DUMPTRUCK_CAMERA_HELPERS"] == "0" && off["DUMPTRUCK_CAMERA_TERMS_SHA256"] == nil,
            "an inherited answer cannot enable helpers before agreement")
    require(off["PATH"]?.hasPrefix(root.appendingPathComponent(".venv/bin").path) == true,
            "the helper switch must not disturb the engine PATH")

    // The About panel's ARRI probe runs on the main thread: a hung helper
    // must be killed within the deadline, and a good one still reads back.
    let hungProbe = root.appendingPathComponent("arri-probe-hung")
    try Data("#!/bin/sh\nexec /bin/sleep 30\n".utf8).write(to: hungProbe)
    try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: hungProbe.path)
    let probeStart = Date()
    require(CameraComponents.probeArriLine(helper: hungProbe.path) == nil,
            "a hung ARRI probe must give no line")
    require(Date().timeIntervalSince(probeStart) < 3, "a hung ARRI probe must not hold the panel past its deadline")
    let goodProbe = root.appendingPathComponent("arri-probe-good")
    try Data("#!/bin/sh\necho 'ARRI Image SDK Version 1.2.3 / ARRI MXF Library Version 4'\n".utf8)
        .write(to: goodProbe)
    try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: goodProbe.path)
    require(CameraComponents.probeArriLine(helper: goodProbe.path)
                == "ARRI Image SDK Version 1.2.3 / ARRI MXF Library Version 4",
            "a working ARRI probe must give its version line")
    let arri = root.appendingPathComponent("tools/arri-probe")
    try fm.moveItem(at: goodProbe, to: arri)
    func about() -> String? {
        CameraComponents.arriLine(engineRoot: root.path, bundleResources: root, defaults: defaults)
    }
    require(about() == nil, "About must not probe before agreement")

    require(CameraComponentTerms.reflowed("One\ntwo\n\nThree\n  four\n") == "One two\n\nThree four",
            "display reflow must join wrapped lines and keep paragraph breaks")

    CameraComponentTerms.record(accepted: true, digest: first, defaults: defaults)
    require(status() == .accepted, "agreement must be remembered")
    require(CameraComponentTerms.helpersAllowed(status()), "accepted terms must allow helpers")
    require(environment()["DUMPTRUCK_CAMERA_TERMS_SHA256"] == first && about() != nil,
            "only the current agreement can enable the engine and development probe")

    try Data("Terms v2\n".utf8).write(to: terms)
    guard case .pending(_, let second) = status() else { fatalError("changed terms must ask again") }
    require(second != first, "changed terms must have a new digest")
    require(environment()["DUMPTRUCK_CAMERA_TERMS_SHA256"] == nil && about() == nil,
            "an earlier agreement cannot enable the changed terms")

    CameraComponentTerms.record(accepted: false, digest: second, defaults: defaults)
    require(status() == .declined, "a decline must be remembered")
    require(!CameraComponentTerms.helpersAllowed(status()), "declined terms must keep helpers off")
    require(!CameraComponentTerms.shouldAskAtLaunch(status()), "a decline must not nag every launch")
    require(defaults.string(forKey: CameraComponentTerms.acceptedKey) == nil,
            "a decline must withdraw the earlier agreement")
    require(environment()["DUMPTRUCK_CAMERA_HELPERS"] == "0" && about() == nil,
            "About and the engine must honor a decline")
    let credit = "ARRI Image SDK Version 5 / ARRI MXF Library Version 6"
    let folder = root.appendingPathComponent("legal/cameras")
    try fm.createDirectory(at: folder, withIntermediateDirectories: true)
    try Data((credit + "\n").utf8).write(to: folder.appendingPathComponent("ARRI_VERSION.txt"))
    require(about() == credit, "About must show the packaged credit even after a decline")
}
}
