import SwiftUI

/// Present one result in the same words on screen and in VoiceOver. Live
/// cards cannot borrow a historical SAFE while the current check is pending
/// or the source has changed. The dated History row can show a past result.
struct VerdictBadge: View {
    private let verdict: Job.Verdict
    private let paused: Bool
    private let compact: Bool
    private let needsAttention: Bool
    private let stopped: Bool
    private let checking: Bool
    private let historical: Bool
    let line: String

    init(job: Job, liveClearanceNote: String?, compact: Bool = false,
         datedHistory: Bool = false) {
        let verdict = job.verdict
        self.verdict = verdict
        paused = job.isPaused
        self.compact = compact
        stopped = job.stoppedByOperator
        let checking = verdict == .safeToWipe && job.destinationCheckPending
            && job.destinationAuthorityWithdrawn == nil
        self.checking = checking
        needsAttention = job.verifiedNeedsAttention || job.safeWithdrawnByCopyChange
            || (verdict == .safeToWipe && liveClearanceNote != nil && !checking)
        historical = verdict == .safeToWipe
            && (job.restoredFromJournal || job.destinationAuthorityWithdrawnByEjection)
        if checking {
            line = Job.pendingVerificationLine
        } else if needsAttention {
            line = Self.attentionLine
        } else if historical && !datedHistory {
            line = "VERIFIED AT OFFLOAD"
        } else {
            line = verdict == .running ? job.activityText : job.displayVerdictLine
        }
    }

    // nonisolated: the webhook payload builds off the main actor.
    nonisolated static let stoppedLine = "STOPPED · KEEP CARD"
    /// Shared so the job card and the Dump Yard sheet say the same thing
    /// while the copies are re-checked after SAFE.
    static let checkingLine = "Checking copies. Keep the card."

    private struct ChipStyle {
        let ink: AnyShapeStyle
        let background: AnyShapeStyle
        let border: AnyShapeStyle
    }

    private var style: ChipStyle {
        if checking || historical && !needsAttention {
            return neutral
        }
        if needsAttention {
            return ChipStyle(ink: AnyShapeStyle(Semantics.warningText),
                             background: AnyShapeStyle(Semantics.warning.opacity(Semantics.chip)),
                             border: AnyShapeStyle(Semantics.warningText.opacity(0.45)))
        }
        switch verdict {
        case .failed where stopped:
            return ChipStyle(ink: AnyShapeStyle(Semantics.badgeInk),
                             background: AnyShapeStyle(Semantics.warningText),
                             border: AnyShapeStyle(Color.clear))
        case .failed:
            return ChipStyle(ink: AnyShapeStyle(Semantics.badgeInk),
                             background: AnyShapeStyle(Semantics.dangerText),
                             border: AnyShapeStyle(Color.clear))
        case .unverified:
            // Copied clean but not read back (Fast mode, no source re-read).
            // Red read as a failed job (Joshua, 2026-10-27); a failed file
            // ends the job FAILED, so this is never one.
            return ChipStyle(ink: AnyShapeStyle(Semantics.badgeInk),
                             background: AnyShapeStyle(Semantics.warningText),
                             border: AnyShapeStyle(Color.clear))
        case .safeToWipe, .verifiedKeepCard:
            // A verified copy is the good outcome, card clearable or not.
            // Amber on a clean, verified copy read as a problem (tester
            // feedback, 2026-11-03).
            return ChipStyle(ink: AnyShapeStyle(Semantics.badgeInk),
                             background: AnyShapeStyle(Semantics.successText),
                             border: AnyShapeStyle(Color.clear))
        case .running:
            return neutral
        }
    }

    private var neutral: ChipStyle {
        ChipStyle(ink: AnyShapeStyle(Color(nsColor: .labelColor)),
                  background: AnyShapeStyle(Color(nsColor: .quaternaryLabelColor)),
                  border: AnyShapeStyle(Color(nsColor: .separatorColor)))
    }

    static let attentionLine = "VERIFIED · KEEP CARD"

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// Latched, not computed from reduceMotion inline: `symbolEffect(value:)`
    /// fires on ANY value change, so `reduceMotion ? false : …` bounced the
    /// badge at the moment the user switched Reduce Motion ON (Opus final
    /// bugcheck). Only a verdict change may move this, and only when motion
    /// is allowed at that moment.
    @State private var bounceTrigger = false

    private var symbol: String {
        if checking { return "hourglass" }
        if needsAttention { return "externaldrive.badge.exclamationmark" }
        if historical { return "clock.arrow.circlepath" }
        switch verdict {
        case .unverified: return "exclamationmark.triangle.fill"
        case .safeToWipe, .verifiedKeepCard: return "checkmark.seal.fill"
        case .failed: return stopped ? "hand.raised.fill" : "exclamationmark.octagon.fill"
        case .running: return paused ? "pause.fill" : "arrow.triangle.2.circlepath"
        }
    }

    private var success: Bool {
        !checking && !needsAttention && !historical
            && (verdict == .safeToWipe || verdict == .verifiedKeepCard)
    }

    var body: some View {
        chip(line, symbol)
            .symbolEffect(.bounce, options: .nonRepeating, value: bounceTrigger)
            .onChange(of: success) { _, earned in
                if !reduceMotion, earned { bounceTrigger = true }
            }
            .animation(!reduceMotion && success ? .spring(duration: 0.35, bounce: 0.15) : nil,
                       value: success)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(line)
    }

    private func chip(_ text: String, _ symbol: String) -> some View {
        let s = style
        return Label(text, systemImage: symbol)
            .font(compact ? Typo.evidence.weight(.semibold) : Typo.safety)
            .imageScale(.small)
            .tracking(0.4)
            .symbolEffect(.pulse, isActive: !reduceMotion && verdict == .running && !paused)
            .padding(.horizontal, 10).padding(.vertical, 4)
            .foregroundStyle(s.ink)
            .background(s.background, in: .capsule)
            .overlay(Capsule().strokeBorder(s.border))
            .transition(reduceMotion ? .opacity
                                     : .scale(scale: 0.92).combined(with: .opacity))
    }
}

extension Job.Verdict {
    /// Lowercase rail-echo pointer — computed from the SAME verdict value the
    /// badge renders, so the two can never drift. Never uppercase, never the
    /// badge vocabulary.
    var railEcho: String? {
        switch self {
        case .safeToWipe: return "verified · safe to clear"
        case .verifiedKeepCard: return "verified"
        case .unverified: return "copied, not verified"
        case .failed: return "failed · keep the card"
        case .running: return nil
        }
    }
}
