import Foundation

/// Changes to the job list, including while no agent is connected. Keep only
/// small progress records here. Card clearance always requires a fresh check.
@MainActor
final class JobEvents {
    private struct Progress: Equatable {
        let id: UUID
        let run: UUID
        let label: String
        let parent: UUID?
        let phase: String
        let queuePosition: Int?
        let paused: Bool
        let stopping: Bool
        let bytes: Int64
        let total: Int64
        let failed: Int
        let attention: Bool

        @MainActor init(_ job: Job, queuePosition: Int?) {
            self.queuePosition = queuePosition
            id = job.id
            run = job.runID
            label = job.label
            parent = job.launchPlanSnapshot?.shoot?.parentRun
            phase = AppControl.phaseKey(job.phase)
            paused = job.isPaused
            stopping = job.stopRequested
            bytes = job.displayedBytesDone
            total = job.bytesTotal
            failed = job.filesFailed
            attention = job.verifiedNeedsAttention || job.safeWithdrawnByCopyChange
                || job.hasCustodyFailure || job.phase == .refused || job.phase == .failed
                || (job.phase == .done && (!job.fullyVerified || failed > 0))
        }

        var json: [String: Any] {
            var result: [String: Any] = [
                "id": id.uuidString, "runID": run.uuidString, "label": label, "phase": phase,
                "paused": paused, "stopRequested": stopping, "bytesDone": bytes,
                "bytesTotal": total, "filesFailed": failed, "needsAttention": attention,
            ]
            if let parent { result["parentRun"] = parent.uuidString }
            if let queuePosition { result["queuePosition"] = queuePosition }
            return result
        }
    }

    private let session = UUID()
    private var sequence = 0
    private var recent: [[String: Any]] = []
    private var previous: [UUID: Progress] = [:]
    private var held = false
    private let capacity: Int

    init(capacity: Int = 1024) {
        self.capacity = max(1, capacity)
    }

    private var cursor: String { "\(session.uuidString):\(sequence)" }

    private func record(_ change: [String: Any]) {
        sequence += 1
        var event = change
        event["cursor"] = cursor
        recent.append(event)
    }

    func sample(_ model: AppModel) {
        if held != model.isDispatchPaused {
            held = model.isDispatchPaused
            record(["type": "queue", "dispatchPaused": held])
        }
        var current: [UUID: Progress] = [:]
        current.reserveCapacity(model.jobs.count)
        // The operator can reorder two queued jobs without changing either phase.
        var position = 0
        for job in model.jobs {
            if job.phase == .queued { position += 1 }
            let progress = Progress(job, queuePosition: job.phase == .queued ? position : nil)
            current[job.id] = progress
            if previous[job.id] != progress {
                record(["type": "job", "job": progress.json])
            }
        }
        for id in previous.keys where current[id] == nil {
            record(["type": "removed", "id": id.uuidString])
        }
        previous = current
        if recent.count > capacity { recent.removeFirst(recent.count - capacity) }
    }

    func read(_ model: AppModel, after raw: Any?) -> [String: Any] {
        sample(model)
        func snapshot(_ reason: String? = nil) -> [String: Any] {
            var event: [String: Any] = [
                "type": reason == nil ? "snapshot" : "reset", "cursor": cursor,
                "dispatchPaused": held, "jobs": model.jobs.compactMap { previous[$0.id]?.json },
            ]
            if let reason { event["reason"] = reason }
            return ["ok": true, "events": [event]]
        }
        guard let raw else { return snapshot() }
        let parts = (raw as? String)?.split(separator: ":", omittingEmptySubsequences: false) ?? []
        guard parts.count == 2, let id = UUID(uuidString: String(parts[0])),
              let n = Int(parts[1]), n >= 0, String(n) == parts[1] else {
            return ["ok": false, "error": "Use the cursor from a complete events line, or omit --after to start again."]
        }
        guard id == session else { return snapshot("restarted") }
        guard n <= sequence else { return snapshot("ahead") }
        guard sequence - n <= recent.count else { return snapshot("expired") }
        return ["ok": true, "events": Array(recent.suffix(sequence - n))]
    }
}
