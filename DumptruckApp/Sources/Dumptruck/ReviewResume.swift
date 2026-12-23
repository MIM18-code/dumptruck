import Foundation
import SwiftUI

/// What `dumptruck.review` read from the card and every copy just now.
struct ReviewProof {
    var hashes: [String: UInt64] = [:]
    var savedAs: [String: [String: String]] = [:]
    var identities: [String: [String: DestinationFileIdentity]] = [:]
    var attestation: [String: Any] = [:]
    var bytes: Int64 = 0
    /// Taken before the first read, under the watch.
    let card: CardListing
    /// Which folder each copy was read from, as `folderID` gives it.
    var folders: [String: String] = [:]

    static func folderID(_ path: String) -> String? {
        var st = stat()
        guard lstat(path, &st) == 0, st.st_mode & S_IFMT == S_IFDIR else { return nil }
        return "\(UInt32(bitPattern: st.st_dev)):\(st.st_ino)"
    }
}

/// Quitting or ejecting ends the watch a sign-off depends on. This reads the
/// card and every copy again, started by hand, so the review can continue.
@MainActor
final class ReviewResume: ObservableObject {
    let task = ProductionTask()
    @Published private(set) var run: UUID?
    @Published private(set) var fraction = 0.0
    @Published private(set) var refusals: [UUID: String] = [:]
    /// The offload the current or last check was for.
    private(set) var lastRun: UUID?

    func start(_ job: Job, model: AppModel) {
        guard !task.running else { return }
        let run = job.runID, lanes = model.verdictLaneRoots(job)
        refusals[run] = model.reviewRefusal(job)
        guard refusals[run] == nil else { return }
        // Before the first read, so no change can slip in ahead of the watch.
        guard let watch = model.watchCardForReview(job.sourcePath) else {
            refusals[run] = "Could not watch the card for changes. Reconnect it and try again."
            return
        }
        guard let card = CardListing(job.sourcePath) else {
            watch.stop()
            refusals[run] = "Could not read the card. Reconnect it and try again."
            return
        }
        // The engine names folders by their real path.
        let lane = Dictionary(lanes.map { path in
            let real = realpath(path, nil)
            defer { free(real) }
            return (real.map { String(cString: $0) } ?? path, path)
        }, uniquingKeysWith: { first, _ in first })
        self.run = run
        lastRun = run
        fraction = 0
        var proof = ReviewProof(card: card), complete = false
        task.start(model, module: "review",
                   arguments: [job.sourcePath, "--run=\(run.uuidString)", "--label=\(job.label)"],
                   media: [job.sourcePath] + lanes, consume: { [self] data in
            let invalid = ProductionError("The check result was incomplete. Run it again.")
            guard !complete, let item = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let event = item["event"] as? String else { throw invalid }
            switch event {
            case "progress":
                guard let done = item["done"] as? Double, let total = item["total"] as? Double else { throw invalid }
                fraction = total > 0 ? min(1, done / total) : 0
            case "file":
                guard let path = item["path"] as? String, proof.hashes[path] == nil,
                      let hash = (item["xxh64"] as? String).flatMap({ UInt64($0, radix: 16) }),
                      let names = item["saved_as"] as? [String: String],
                      let identity = item["identity"] as? [String: [String: Any]],
                      Set(identity.keys) == Set(lane.keys),
                      names.keys.allSatisfy({ lane[$0] != nil }) else { throw invalid }
                proof.hashes[path] = hash
                for (root, name) in names { proof.savedAs[lane[root]!, default: [:]][path] = name }
                for (root, fields) in identity {
                    guard let id = DestinationFileIdentity(json: fields) else { throw invalid }
                    proof.identities[lane[root]!, default: [:]][path] = id
                }
            case "damaged":
                guard let folder = (item["folder"] as? String).flatMap({ lane[$0] }),
                      let path = item["path"] as? String, let missing = item["missing"] as? Bool
                else { throw invalid }
                model.recordLaterVerification(
                    folder: folder,
                    summary: .init(passed: 0, failed: missing ? [] : [path], missing: missing ? [path] : [],
                                   new: [], unverifiable: [], chainProblems: [], seconds: 0),
                    runID: run)
            case "complete":
                guard (item["run_id"] as? String).flatMap(UUID.init) == run,
                      item["files"] as? Int == proof.hashes.count,
                      let bytes = (item["bytes"] as? NSNumber)?.int64Value,
                      let folders = item["folders"] as? [String: String], Set(folders.keys) == Set(lane.keys),
                      let attestation = item["attestation"] as? [String: Any] else { throw invalid }
                proof.bytes = bytes
                for (root, id) in folders { proof.folders[lane[root]!] = id }
                proof.attestation = attestation.merging(["event": "attestation"]) { $1 }
                complete = true
            default: throw invalid
            }
        }, finished: { [self] succeeded in
            self.run = nil
            if succeeded, complete {
                refusals[run] = model.resumeReview(job, proof: proof, watch: watch)
            } else {
                watch.stop()
                refusals[run] = task.error ?? "The check ended without a result. Run it again."
            }
        })
    }
}

/// Shown in a roll's details while its sign-offs cannot be recorded. The
/// reason for the last refusal stays even when the check is not offered.
struct ReviewResumeView: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject var review: ReviewResume
    @ObservedObject private var task: ProductionTask
    let job: Job
    let offered: Bool

    init(review: ReviewResume, job: Job, offered: Bool) {
        self.review = review
        self.job = job
        self.offered = offered
        task = review.task
    }

    var body: some View {
        if review.run == job.runID {
            ProgressView("Checking the card and every copy", value: review.fraction)
            Button(task.stopping ? "Stopping…" : "Stop") { task.stop() }.disabled(task.stopping)
        } else if offered {
            Text("Sign-off is paused. Connect the card and its drives, then run the check. Dumptruck reads every file again. If nothing changed, you can sign off.")
                .fixedSize(horizontal: false, vertical: true)
            Button("Check Card and Resume Review") { review.start(job, model: model) }
                .disabled(task.running)
            if task.running {
                Text("Another card is being checked. Wait for it to finish.").foregroundStyle(.secondary)
            }
        }
        if !task.running, let reason = review.refusals[job.runID] {
            Text(reason).foregroundStyle(Semantics.warningText).fixedSize(horizontal: false, vertical: true)
        }
    }
}
