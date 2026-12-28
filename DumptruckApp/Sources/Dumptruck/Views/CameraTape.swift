import SwiftUI

/// A card's name is always shown on a strip of camera tape, the way a loader
/// labels the card itself. White cloth with black marker in dark mode, black
/// cloth with white marker in light mode: both are real, and both stay clear
/// of the verdict colours. Tape carries a name and nothing else. It never
/// changes with the state of a job.
enum Tape {
    static let cloth = Color(nsColor: NSColor(name: "dt.tapeCloth") { appearance in
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            ? NSColor(srgbRed: 0.93, green: 0.925, blue: 0.90, alpha: 1)
            : NSColor(srgbRed: 0.15, green: 0.15, blue: 0.16, alpha: 1)
    })
    static let marker = Color(nsColor: NSColor(name: "dt.tapeMarker") { appearance in
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            ? NSColor(srgbRed: 0.08, green: 0.08, blue: 0.09, alpha: 1)
            : NSColor(srgbRed: 0.97, green: 0.965, blue: 0.95, alpha: 1)
    })

    enum Size {
        case regular, small
        /// Text styles, not point sizes, so tape follows the Text Size setting.
        var font: TypeFont {
            switch self {
            case .regular: return .system(.title2, weight: .heavy).width(.condensed)
            case .small:   return .system(.callout, weight: .heavy).width(.condensed)
            }
        }
        var insets: EdgeInsets {
            switch self {
            case .regular: return EdgeInsets(top: 3, leading: 12, bottom: 3, trailing: 12)
            case .small:   return EdgeInsets(top: 1, leading: 8, bottom: 1, trailing: 8)
            }
        }
    }
}

/// Straight along the cloth edges, torn at both ends.
struct TornTape: Shape {
    /// How far each point of the tear sits in from the end, as a share of
    /// `depth`. Fixed, so a strip never shimmers as the window resizes.
    private static let left: [CGFloat] = [0.2, 0.9, 0.35, 0.75, 0.0, 0.6]
    private static let right: [CGFloat] = [0.7, 0.1, 0.8, 0.3, 0.95, 0.25]

    func path(in rect: CGRect) -> Path {
        let depth = min(3, rect.height * 0.12)
        let steps = CGFloat(Self.left.count - 1)
        var path = Path()
        for (i, inset) in Self.left.enumerated() {
            let p = CGPoint(x: rect.minX + inset * depth, y: rect.minY + rect.height * CGFloat(i) / steps)
            if i == 0 { path.move(to: p) } else { path.addLine(to: p) }
        }
        for (i, inset) in Self.right.enumerated().reversed() {
            path.addLine(to: CGPoint(x: rect.maxX - inset * depth,
                                     y: rect.minY + rect.height * CGFloat(i) / steps))
        }
        path.closeSubpath()
        return path
    }
}

struct RollTape: View {
    let name: String
    var size: Tape.Size = .regular

    var body: some View {
        Text(name)
            .typeFont(size.font)
            .foregroundStyle(Tape.marker)
            .lineLimit(1).truncationMode(.middle)
            .padding(size.insets)
            .background(Tape.cloth, in: TornTape())
            .help(name)
    }
}

/// The same strip, still being written on.
struct RollTapeField: View {
    let title: String
    let prompt: String
    @Binding var text: String
    @FocusState private var focused: Bool

    var body: some View {
        TextField(title, text: $text,
                  prompt: Text(prompt).foregroundStyle(Tape.marker.opacity(0.4)))
            .textFieldStyle(.plain)
            .typeFont(Tape.Size.regular.font)
            .foregroundStyle(Tape.marker)
            .focused($focused)
            .padding(Tape.Size.regular.insets)
            .overlay(alignment: .trailing) {
                // Tape looks printed. The pencil says this one can be changed.
                Image(systemName: "pencil")
                    .typeFont(.callout.weight(.semibold))
                    .foregroundStyle(Tape.marker.opacity(0.55))
                    .padding(.trailing, 10)
                    .opacity(focused ? 0 : 1)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
            .background(Tape.cloth, in: TornTape())
            // The system ring follows the text box, not the strip.
            .focusEffectDisabled()
            .overlay {
                TornTape()
                    .stroke(Color.accentColor, lineWidth: 2)
                    .padding(-2)
                    .opacity(focused ? 1 : 0)
            }
    }
}

/// Copy progress as a haul: the road fills behind the truck, and the truck
/// drives from the card's side to the drives' side as the bytes land. The
/// filled length is the exact fraction; the truck is only where the eye goes.
struct HaulRoad: View {
    let fraction: Double
    /// 0...1 of the throughput that counts as flat out.
    let speed: Double
    let accessibilityName: String
    var paused = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase

    private static let truck = CGSize(width: 75, height: 52)

    var body: some View {
        let clamped = min(1, max(0, fraction))
        VStack(alignment: .leading, spacing: 0) {
            GeometryReader { geo in
                TruckDrivingView(speed: speed, load: clamped)
                    // The truck idles and throws dust even at speed 0. Its
                    // own off-screen gate holds the frame while paused.
                    .environment(\.scenePhase, paused ? .inactive : scenePhase)
                    .frame(width: Self.truck.width, height: Self.truck.height)
                    // The artwork faces left. Footage travels right.
                    .scaleEffect(x: -1)
                    .offset(x: max(0, geo.size.width - Self.truck.width) * clamped)
                    .animation(reduceMotion ? nil : .linear(duration: 0.4), value: clamped)
            }
            .frame(height: Self.truck.height)
            .padding(.bottom, -3)
            .accessibilityHidden(true)
            PhaseBar(fraction: clamped, tint: Brand.amber, accessibilityName: accessibilityName)
        }
    }
}

extension View {
    /// The one raised surface on the stage: a setup or a job. No outline and
    /// no status colour; the tape names it and the badge judges it.
    func stagePanel() -> some View {
        background(Color.primary.opacity(0.055), in: .rect(cornerRadius: 10))
    }
}
