import AppKit
import SwiftUI

extension AppModel {
    var hudActiveJobs: [Job] {
        jobs.filter { $0.isRunning && $0.phase != .queued }
    }

    var hudAggregateSpeed: Double {
        hudActiveJobs.reduce(0) { $0 + max(0, $1.currentSpeed) }
    }

    /// Status-bar text: compact and active-only. An idle menu bar shows the
    /// truck icon alone (plus the warning badge when a bad verdict stands).
    var hudTitle: String {
        let count = hudActiveJobs.count
        guard count > 0 else { return "" }
        // Every transfer paused: say so, not "0 KB/s".
        if hudActiveJobs.allSatisfy(\.isPaused) { return "\(count) · paused" }
        return "\(count) · \(speedString(hudAggregateSpeed))"
    }

    /// The presence verdict with its referent: a bare "FAILED — DO NOT WIPE"
    /// next to a freshly staged card reads as if it means THAT card. Naming
    /// the job's label keeps the warning honest (round-24 finding).
    var hudPresenceLine: String? {
        if let bad = settledBadVerdictJob {
            return "\(bad.displayVerdictLine) · \(bad.label)"
        }
        if let safe = latestCurrentSafeJob { return "\(safe.verdictLine) · \(safe.label)" }
        return nil
    }

    /// Same amber-versus-red split as the rail's echo line: a stopped copy,
    /// an unverified run and a keep-the-card result are amber, not red.
    var hudPresenceTint: Color {
        if let bad = settledBadVerdictJob {
            if bad.hasCustodyFailure { return Semantics.dangerText }
            if bad.verifiedNeedsAttention || bad.safeWithdrawnByCopyChange { return Semantics.warningText }
            switch bad.verdict {
            case .unverified: return Semantics.warningText
            case .failed where bad.stoppedByOperator: return Semantics.warningText
            default: return Semantics.dangerText
            }
        }
        return Semantics.successText
    }
}

/// The menu bar's moving numbers. Assigns only on change, so the label
/// redraws at most once a second and only when its text differs.
@MainActor final class HUDTicker: ObservableObject {
    @Published private(set) var title = ""
    @Published private(set) var speed: Double = 0
    func update(title: String, speed: Double) {
        if title != self.title { self.title = title }
        if speed != self.speed { self.speed = speed }
    }
}

struct MenuBarHUDLabel: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var ticker: HUDTicker

    var body: some View {
        Label {
            if !ticker.title.isEmpty { Text(ticker.title) }
        } icon: {
            Image(systemName: model.settledBadVerdict != nil
                  ? "externaldrive.badge.exclamationmark"
                  : "externaldrive.fill")
        }
        .accessibilityLabel(hudAccessibilityLabel)
    }

    private var hudAccessibilityLabel: String {
        var parts = ["Dumptruck"]
        if !ticker.title.isEmpty {
            parts.append("\(model.hudActiveJobs.count) active, "
                         + speedString(ticker.speed))
        }
        if let line = model.hudPresenceLine { parts.append(line) }
        return parts.joined(separator: ", ")
    }
}

struct MenuBarHUDView: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var ticker: HUDTicker
    @Environment(\.openWindow) private var openWindow
    // The menu bar panel is its own scene, so it reads Text Size itself.
    @AppStorage(Pref.textScale) private var textScaleRaw = TextScale.standard.rawValue

    var body: some View {
        MenuBarHUDPanel(activeJobCount: model.hudActiveJobs.count,
                        aggregateSpeed: ticker.speed,
                        verdict: model.settledPresenceVerdict,
                        verdictLine: model.hudPresenceLine,
                        verdictTint: model.hudPresenceTint,
                        allPaused: !model.hudActiveJobs.isEmpty && model.hudActiveJobs.allSatisfy(\.isPaused),
                        waitingCount: model.jobs.filter { $0.isRunning && $0.phase == .queued }.count,
                        openAction: openMainWindow)
            .environment(\.dynamicTypeSize, TextScale.current(textScaleRaw).dynamicTypeSize)
    }

    private func openMainWindow() {
        openWindow(id: "main")
        NSApp.activate(ignoringOtherApps: true)
    }
}

/// Parameterized panel keeps the status-item presentation renderable without
/// constructing AppModel, which would inspect mounted volumes at launch.
struct MenuBarHUDPanel: View {
    let activeJobCount: Int
    let aggregateSpeed: Double
    let verdict: Job.Verdict?
    var verdictLine: String?
    var verdictTint: Color = Semantics.dangerText
    var allPaused = false
    var waitingCount = 0
    let openAction: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Button(action: openAction) {
                Label("Open Dumptruck", systemImage: "rectangle.on.rectangle")
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .buttonStyle(HoverHighlightButtonStyle())

            Divider()

            LabeledContent("Active jobs", value: "\(activeJobCount)")
            // An idle panel read "Zero KB/s"; show a speed only while working.
            if activeJobCount > 0 {
                LabeledContent("Aggregate speed", value: allPaused ? "Paused" : speedString(aggregateSpeed))
            }
            if waitingCount > 0 { LabeledContent("Waiting", value: "\(waitingCount)") }
            if let verdict {
                Text(verdictLine ?? verdict.displayLine)
                    .font(Typo.safety)
                    // The tint follows the words: a SAFE whose copy changed
                    // reads KEEP CARD, in amber.
                    .foregroundStyle(verdictTint)
                    // Preserve the verdict at the start of a long card name.
                    .lineLimit(2)
                    .truncationMode(.tail)
                    .help(verdictLine ?? verdict.displayLine)
            }
        }
        .padding(12)
        .frame(width: 260)
    }
}
