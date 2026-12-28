import SwiftUI

/// The two-sided workbench: SOURCES | FLOW | DESTINATIONS. A custom HStack —
/// not NavigationSplitView (collapses the SOURCES column first under width
/// pressure and ships a toolbar button that hides a rail mid-job), not
/// HSplitView (divider double-click collapses a pane to zero, no persistence
/// hook). Rails never auto-hide: a rail that vanishes takes the lock icons
/// and eject controls with it. ⌥⌘J "Focus on Jobs" collapses both rails to
/// 56pt icon spines — explicit, reversible, never automatic (this is also
/// the laptop-width answer to the "two rails cost horizontal room" concern).
struct WorkbenchLayout<S: View, C: View, D: View>: View {
    @AppStorage("railWidth.sources")      private var sourceWidth = 288.0
    @AppStorage("railWidth.destinations") private var destWidth   = 288.0
    @AppStorage("focusJobs")              private var focusJobs   = false

    @ViewBuilder var sources: S
    @ViewBuilder var center: C
    @ViewBuilder var destinations: D

    static var railMin: Double { 232 }
    static var railMax: Double { 420 }
    static var centerMin: Double { 440 }
    static var spineWidth: Double { 56 }

    var body: some View {
        GeometryReader { geo in
            let widths = effectiveWidths(total: geo.size.width)
            let source = focusJobs ? Self.spineWidth : widths.source
            let dest = focusJobs ? Self.spineWidth : widths.dest
            // Every column gets its exact size. With a flexible center the
            // stack asked it for its smallest and largest size as well, all
            // the way down, on every frame of every small animation: most of
            // the window's CPU during a copy (audit, 2026-12-28).
            let height = geo.size.height
            let center = max(0, geo.size.width - source - dest - 2 * RailDivider.grabWidth)
            HStack(spacing: 0) {
                self.sources
                    // Top: content taller than the window loses its end,
                    // never the warnings at its start.
                    .frame(width: source, height: height, alignment: .top)
                    // Rails sit a step below the stage. ORDER MATTERS: each
                    // .background goes BEHIND the previous one, so the tint
                    // must come first or the material paints over it — the
                    // old (.bar, then black 0.14) stack measured #F8F8F8,
                    // identical to the cards on it, and the documented recess
                    // never rendered (2026-08-28 color audit). 0.06 is the
                    // ceiling: at 0.08 destinationText drops under AA on the
                    // composite. underPageBackgroundColor stays rejected
                    // (~#A1A1A1 light, tokens below 2.5:1).
                    .background(Color.black.opacity(0.06))
                    .background(.bar)
                RailDivider(width: $sourceWidth, edge: .leading,
                            bound: bound(total: geo.size.width, other: widths.dest),
                            displayed: widths.source,
                            onBegin: { sourceWidth = widths.source; destWidth = widths.dest })
                    .disabled(focusJobs)
                self.center
                    .frame(width: center, height: height, alignment: .top)
                RailDivider(width: $destWidth, edge: .trailing,
                            bound: bound(total: geo.size.width, other: widths.source),
                            displayed: widths.dest,
                            onBegin: { sourceWidth = widths.source; destWidth = widths.dest })
                    .disabled(focusJobs)
                self.destinations
                    .frame(width: dest, height: height, alignment: .top)
                    .background(Color.black.opacity(0.06))
                    .background(.bar)
            }
        }
    }

    /// Widest this rail may become before the center hits its floor.
    private func bound(total: Double, other: Double) -> ClosedRange<Double> {
        let ceiling = max(Self.railMin,
                          min(Self.railMax, total - other - Self.centerMin - 16))
        return Self.railMin...ceiling
    }

    /// Persisted rail preferences may have been chosen on a 1600pt window.
    /// When that window returns to the supported 940pt minimum, scale only the
    /// preference *above* each rail's floor so the center still receives its
    /// promised 440pt. The stored preferences are untouched and return when
    /// the window grows again. A drag on a scaled window adopts the drawn
    /// widths as the new preferences.
    private func effectiveWidths(total: Double) -> (source: Double, dest: Double) {
        let s = min(max(sourceWidth, Self.railMin), Self.railMax)
        let d = min(max(destWidth, Self.railMin), Self.railMax)
        let dividerBudget = 16.0
        let railBudget = max(Self.railMin * 2,
                             total - Self.centerMin - dividerBudget)
        let extraBudget = max(0, railBudget - Self.railMin * 2)
        let sExtra = s - Self.railMin
        let dExtra = d - Self.railMin
        let requestedExtra = sExtra + dExtra
        guard requestedExtra > extraBudget, requestedExtra > 0 else { return (s, d) }
        let scale = extraBudget / requestedExtra
        return (Self.railMin + sExtra * scale,
                Self.railMin + dExtra * scale)
    }
}

/// Shared motion helper for the rails: endpoints sliding between AVAILABLE and
/// IN THIS JOB animate, unless the operator asked the system for less motion —
/// in which case the same state change lands instantly with no transition.
enum RailMotion {
    @discardableResult
    static func run<T>(reduceMotion: Bool, _ body: () -> T) -> T {
        reduceMotion ? body() : withAnimation(.snappy) { body() }
    }
}

/// 1pt hairline, 8pt grab area, clamped drag, resize cursor.
struct RailDivider: View {
    @Binding var width: Double
    let edge: HorizontalEdge
    let bound: ClosedRange<Double>
    /// The width actually drawn, which differs from `width` (the stored
    /// preference) when a narrow window scales the rails down.
    let displayed: Double
    /// Stores both drawn widths, so a drag starts from what the operator sees.
    let onBegin: () -> Void
    @State private var start: Double?
    /// True while the drag is pinned against a clamp bound — so the wall is
    /// felt once on arrival, not re-tapped on every frame of the same drag.
    @State private var hitEdge = false
    @State private var hovering = false
    @Environment(\.isEnabled) private var isEnabled

    private static let step = 16.0
    /// The hairline and its padding on both sides.
    static let grabWidth = 8.0

    var body: some View {
        Divider()
            .frame(width: 1)
            .frame(maxHeight: .infinity)
            .padding(.horizontal, 3.5)
            .contentShape(Rectangle())
            .onHover { inside in
                // §8: a disabled divider must not promise a drag it will not
                // perform (focusJobs pins both rails to 56pt spines).
                // Mid-drag the pointer can leave the 8pt strip (pinned at a
                // bound, or a fast flick); keep the resize cursor until release.
                hovering = inside
                if inside && isEnabled { NSCursor.resizeLeftRight.set() }
                else if start == nil { NSCursor.arrow.set() }
            }
            .onChange(of: isEnabled) { _, nowEnabled in
                if !nowEnabled { NSCursor.arrow.set() }   // cursor set while hovered, then disabled
            }
            .gesture(DragGesture(minimumDistance: 1).onChanged { g in
                if start == nil { onBegin(); start = displayed }
                let base = start ?? displayed
                let delta = edge == .leading ? g.translation.width : -g.translation.width
                let requested = base + delta
                width = min(max(requested, bound.lowerBound), bound.upperBound)
                NSCursor.resizeLeftRight.set()
                let atEdge = requested < bound.lowerBound || requested > bound.upperBound
                if atEdge != hitEdge {
                    if atEdge { Haptics.level() }
                    hitEdge = atEdge
                }
            }.onEnded { _ in
                start = nil
                hitEdge = false
                if !hovering { NSCursor.arrow.set() }
            })
            .accessibilityElement()
            .accessibilityLabel(edge == .leading ? "Sources rail width"
                                                 : "Destinations rail width")
            .accessibilityValue("\(Int(displayed.rounded())) points")
            .accessibilityAdjustableAction { direction in
                switch direction {
                case .increment: onBegin(); width = min(displayed + Self.step, bound.upperBound)
                case .decrement: onBegin(); width = max(displayed - Self.step, bound.lowerBound)
                @unknown default: break
                }
            }
    }
}
