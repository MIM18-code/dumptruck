import SwiftUI
import AppKit

// Shared pieces for the Dump Yard: the game list and its saved records, the
// art palette, the HUD, the start and result panels, and one ticker that
// every newer game drives its loop with. Game rules live in their own files.

// MARK: - The games

/// Every game in the Dump Yard, in menu order. Each record lives under its
/// own UserDefaults key. The four older keys are unchanged, so no one loses a
/// record to this menu.
enum ArcadeGame: Int, CaseIterable, Identifiable {
    case gravelDrop, convoy, scavenger, syncSlate, checksumPairs, drivePacker, patchBay

    var id: Int { rawValue }

    var title: String {
        switch self {
        case .gravelDrop: return "Gravel Drop"
        case .convoy: return "Convoy"
        case .scavenger: return "Scavenger"
        case .syncSlate: return "Sync Slate"
        case .checksumPairs: return "Checksum Pairs"
        case .drivePacker: return "Drive Packer"
        case .patchBay: return "Patch Bay"
        }
    }

    /// One line for the menu.
    var goal: String {
        switch self {
        case .gravelDrop: return "Catch clips in the truck bed and dodge the damaged ones."
        case .convoy: return "Drive the truck to set and hop every cone and pothole."
        case .scavenger: return "Collect loose media around the yard and dump it before the tank runs dry."
        case .syncSlate: return "Clap the slate on the mark. Every frame off costs points."
        case .checksumPairs: return "Flip cards to find matching checksums in as few moves as you can."
        case .drivePacker: return "Fit clips onto the drive. Full rows and columns offload."
        case .patchBay: return "Turn the cable tiles until the card reader feeds every drive."
        }
    }

    var style: String {
        switch self {
        case .gravelDrop, .convoy, .scavenger, .syncSlate: return "Action"
        case .checksumPairs, .drivePacker, .patchBay: return "Puzzle"
        }
    }

    var bestKey: String {
        switch self {
        case .gravelDrop: return "arcade.gravelDrop.best.v2"
        case .convoy: return "arcade.convoy.best"
        case .scavenger: return "arcade.scavenger.best"
        case .syncSlate: return "arcade.syncSlate.best"
        case .checksumPairs: return "arcade.checksumPairs.best"
        case .drivePacker: return "arcade.drivePacker.best"
        case .patchBay: return "arcade.patchBay.best"
        }
    }

    /// Checksum Pairs counts moves; fewer is better. 0 always means no record.
    var lowerIsBetter: Bool { self == .checksumPairs }

    func bestText(_ value: Int) -> String? {
        guard value > 0 else { return nil }
        switch self {
        case .gravelDrop, .syncSlate, .drivePacker:
            return "\(value) \(value == 1 ? "point" : "points")"
        case .convoy: return "\(value) m"
        case .scavenger: return "\(value) banked"
        case .checksumPairs: return "\(value) moves"
        case .patchBay: return "\(value) \(value == 1 ? "drive" : "drives") linked"
        }
    }

    /// Whether `value` beats `old`. A value of 0 is never a record.
    func isBetter(_ value: Int, than old: Int) -> Bool {
        guard value > 0 else { return false }
        guard old > 0 else { return true }
        return lowerIsBetter ? value < old : value > old
    }
}

/// Saves a record the moment it is earned, so closing the sheet mid-run
/// never discards one (the rule the older games already follow).
enum ArcadeRecords {
    static func best(_ game: ArcadeGame, in defaults: UserDefaults = .standard) -> Int {
        defaults.integer(forKey: game.bestKey)
    }

    /// Returns true when the value became the new record.
    @discardableResult
    static func commit(_ value: Int, for game: ArcadeGame, in defaults: UserDefaults = .standard) -> Bool {
        guard game.isBetter(value, than: best(game, in: defaults)) else { return false }
        defaults.set(value, forKey: game.bestKey)
        return true
    }
}

// MARK: - Palette

private func arcadeRGB(_ r: Int, _ g: Int, _ b: Int) -> NSColor {
    NSColor(srgbRed: Double(r) / 255, green: Double(g) / 255, blue: Double(b) / 255, alpha: 1)
}

private func arcadePinned(_ name: String, light: NSColor, dark: NSColor) -> Color {
    Color(nsColor: NSColor(name: NSColor.Name(name)) { appearance in
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
    })
}

/// Game art colors. The grounds are warm paper in light mode and warm
/// charcoal in dark mode, never the system gray. Sprites keep the logo's
/// own fixed pair (amber body, ink outline) in both modes, like the logo.
enum ArcadeInk {
    static let ground = arcadePinned("dt.arcadeGround", light: arcadeRGB(246, 241, 230), dark: arcadeRGB(36, 32, 28))
    static let groundDeep = arcadePinned("dt.arcadeGroundDeep", light: arcadeRGB(234, 225, 206), dark: arcadeRGB(27, 24, 21))
    /// Hairlines, grid lines and texture on the grounds.
    static let mark = arcadePinned("dt.arcadeMark", light: arcadeRGB(120, 104, 82), dark: arcadeRGB(190, 172, 146))
    static let hudBar = arcadePinned("dt.arcadeHUD", light: arcadeRGB(238, 231, 216), dark: arcadeRGB(30, 27, 24))

    static let amber = Brand.amber
    static let amberLo = Color(red: 0.878, green: 0.604, blue: 0.173)   // #E09A2C, TruckAnimations' bodyLo
    static let ink = Brand.ink
    static let cream = Color(red: 0.992, green: 0.953, blue: 0.863)     // #FDF3DC
    static let tyre = Color(red: 0.200, green: 0.161, blue: 0.122)      // #33291F

    // Media colors, fixed in both modes: every sprite carries an ink outline
    // and a cream detail, so it reads on either ground.
    static let video = Color(red: 0.11, green: 0.60, blue: 0.64)        // teal
    static let audio = Color(red: 0.20, green: 0.45, blue: 0.86)        // blue
    static let still = Color(red: 0.42, green: 0.36, blue: 0.82)        // indigo
    static let proxy = Color(red: 0.36, green: 0.62, blue: 0.30)        // green
    /// Hazards: red, and always a spiky or crossed shape, never a rounded one.
    static let hazard = Color(red: 0.86, green: 0.20, blue: 0.16)
    static let cone = Color(red: 0.93, green: 0.42, blue: 0.13)
}

// MARK: - Ticker

/// One main-run-loop timer for a game loop. Runs only while a game asks for
/// it, so a paused, hidden, ready or finished game costs no wakeups at all.
/// `step` gets the clamped seconds since the previous tick.
@MainActor
final class ArcadeTicker {
    private var timer: Timer?
    private var last: Date?
    private var interval: TimeInterval = 0

    var isRunning: Bool { timer != nil }

    /// Starts the loop, or changes its rate without a jump in the clock.
    func run(hz: Double, _ step: @escaping @MainActor (Double) -> Void) {
        let wanted = 1 / hz
        if timer != nil, abs(wanted - interval) < 0.0001 { return }
        timer?.invalidate()
        interval = wanted
        if last == nil { last = Date() }
        let t = Timer(timeInterval: wanted, repeats: true) { [weak self] _ in
            // Installed only on RunLoop.main: run in place, so no queued
            // tick can land after stop().
            MainActor.assumeIsolated {
                guard let self, self.timer != nil else { return }
                let now = Date()
                let dt = min(0.05, max(0, now.timeIntervalSince(self.last ?? now)))
                self.last = now
                step(dt)
            }
        }
        // The engine may be saturating the CPU while a card copies: let the
        // run loop coalesce wakeups. Every step is dt-driven.
        t.tolerance = wanted / 4
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        last = nil
    }
}

// MARK: - Navigation

private struct ArcadeShowMenuKey: EnvironmentKey {
    static let defaultValue: (() -> Void)? = nil
}

extension EnvironmentValues {
    /// Set by ArcadeSheet: returns to the game list. Nil outside the sheet.
    var arcadeShowMenu: (() -> Void)? {
        get { self[ArcadeShowMenuKey.self] }
        set { self[ArcadeShowMenuKey.self] = newValue }
    }
}

// MARK: - HUD

/// A small two-line readout: a label in caps over a bold number.
struct ArcadeStat: View {
    let label: String
    let value: String
    var tint: Color = .primary
    /// What VoiceOver reads, when the shown value is terse.
    var spoken: String? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(label.uppercased())
                .font(.system(size: 9, weight: .semibold, design: .rounded))
                .tracking(0.6)
                .foregroundStyle(.secondary)
            Text(value)
                .font(.system(size: 15, weight: .bold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(tint)
                .lineLimit(1)
                .fixedSize()
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
        .accessibilityValue(spoken ?? value)
    }
}

/// Lives as tyres: a full tyre is filled with a hub, a lost one is an empty
/// ring, so the count never rests on color alone.
struct ArcadeLives: View {
    let left: Int
    let total: Int
    /// The tyre just lost glows red for a moment.
    var flash: Bool = false

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("LIVES")
                .font(.system(size: 9, weight: .semibold, design: .rounded))
                .tracking(0.6)
                .foregroundStyle(.secondary)
            Canvas { ctx, size in
                let d: CGFloat = 12
                for i in 0..<total {
                    let r = CGRect(x: CGFloat(i) * (d + 4), y: (size.height - d) / 2, width: d, height: d)
                    if i < left {
                        ctx.fill(Path(ellipseIn: r), with: .color(ArcadeInk.tyre))
                        ctx.stroke(Path(ellipseIn: r), with: .color(ArcadeInk.amber), lineWidth: 1)
                        ctx.fill(Path(ellipseIn: r.insetBy(dx: 3.5, dy: 3.5)), with: .color(ArcadeInk.cream))
                    } else {
                        let lost = flash && i == left
                        ctx.stroke(Path(ellipseIn: r.insetBy(dx: 1, dy: 1)),
                                   with: .color(lost ? ArcadeInk.hazard : Color.secondary.opacity(0.5)),
                                   style: StrokeStyle(lineWidth: 1.4, dash: [2.5, 2]))
                    }
                }
            }
            .frame(width: CGFloat(total) * 16, height: 15)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Lives")
        .accessibilityValue("\(left) of \(total)")
    }
}

/// The strip above every playfield.
struct ArcadeHUDBar<Leading: View, Trailing: View>: View {
    @ViewBuilder var leading: Leading
    @ViewBuilder var trailing: Trailing

    var body: some View {
        HStack(alignment: .center, spacing: 18) {
            leading
            Spacer(minLength: 8)
            trailing
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
        .frame(minHeight: 44)
        .background(ArcadeInk.hudBar)
        .overlay(alignment: .bottom) {
            Rectangle().fill(ArcadeInk.mark.opacity(0.25)).frame(height: 1)
        }
    }
}

/// A key cap and what it does, for start panels and HUD hints.
struct ArcadeKeyHint: View {
    let keys: [String]
    let text: String

    var body: some View {
        HStack(spacing: 6) {
            HStack(spacing: 3) {
                ForEach(keys, id: \.self) { key in
                    Text(key)
                        .font(.system(size: 10, weight: .semibold, design: .rounded))
                        .foregroundStyle(.primary)
                        .padding(.horizontal, 5)
                        .frame(minWidth: 20, minHeight: 18)
                        .background(RoundedRectangle(cornerRadius: 4).fill(Color.primary.opacity(0.06)))
                        .overlay(RoundedRectangle(cornerRadius: 4)
                            .strokeBorder(Color.primary.opacity(0.22), lineWidth: 1))
                        .overlay(alignment: .bottom) {
                            RoundedRectangle(cornerRadius: 4)
                                .fill(Color.primary.opacity(0.16))
                                .frame(height: 1.5)
                                .padding(.horizontal, 2)
                        }
                }
            }
            Text(text)
                .font(.system(size: 11, design: .rounded))
                .foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(keys.joined(separator: " or ")): \(text)")
    }
}

// MARK: - Panels

private struct ArcadePanelChrome: ViewModifier {
    func body(content: Content) -> some View {
        content
            .padding(.horizontal, 24)
            .padding(.vertical, 20)
            .frame(maxWidth: 340)
            .background(
                RoundedRectangle(cornerRadius: 14)
                    .fill(ArcadeInk.ground)
                    .shadow(color: .black.opacity(0.18), radius: 14, y: 6)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 14)
                    .strokeBorder(ArcadeInk.mark.opacity(0.35), lineWidth: 1)
            )
            .overlay(alignment: .top) {
                // The logo's amber, as a tab on the panel's top edge.
                Capsule().fill(ArcadeInk.amber).frame(width: 44, height: 4).offset(y: -2)
            }
    }
}

/// Keep the timer stopped until the player has read the controls and chosen
/// Start. Returning to a window must preserve that choice.
enum ArcadeRunPhase { case ready, playing, over }

struct ArcadeStartPanel: View {
    let title: String
    let goal: String
    let controls: [ArcadeKeyHint]
    var startLabel: String = "Start"
    let start: () -> Void

    var body: some View {
        VStack(spacing: 12) {
            Text(title)
                .font(.system(size: 18, weight: .bold, design: .rounded))
                .accessibilityAddTraits(.isHeader)
            Text(goal)
                .font(.system(size: 12.5, design: .rounded))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            VStack(alignment: .leading, spacing: 6) {
                ForEach(Array(controls.enumerated()), id: \.offset) { _, hint in hint }
            }
            .padding(.vertical, 2)
            Button(action: start) {
                Text(startLabel).frame(minWidth: 90)
            }
            .buttonStyle(BrandProminentButtonStyle())
            .keyboardShortcut(.defaultAction)
            Text("Space or Return starts")
                .font(.system(size: 10, design: .rounded))
                .foregroundStyle(.tertiary)
        }
        .multilineTextAlignment(.center)
        .modifier(ArcadePanelChrome())
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// End of a run: what happened, the number that counts, the record line, and
/// the way back in.
struct ArcadeResultPanel: View {
    let title: String
    let score: String
    var detail: String? = nil
    let newBest: Bool
    var previousBest: String? = nil
    var playAgainLabel: String = "Play Again"
    let restart: () -> Void
    @Environment(\.arcadeShowMenu) private var showMenu

    var body: some View {
        VStack(spacing: 8) {
            Text(title.uppercased())
                .font(.system(size: 11, weight: .heavy, design: .rounded))
                .tracking(1.2)
                .foregroundStyle(.secondary)
                .accessibilityAddTraits(.isHeader)
            Text(score)
                .font(.system(size: 28, weight: .heavy, design: .rounded))
                .monospacedDigit()
            if let detail {
                Text(detail)
                    .font(.system(size: 12, design: .rounded))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .fixedSize(horizontal: false, vertical: true)
            }
            if newBest {
                HStack(spacing: 5) {
                    Image(systemName: "star.fill").font(.system(size: 10, weight: .bold))
                    Text("New best").font(.system(size: 11, weight: .bold, design: .rounded))
                }
                .foregroundStyle(Brand.ink)
                .padding(.horizontal, 9).padding(.vertical, 3)
                .background(Capsule().fill(ArcadeInk.amber))
            } else if let previousBest {
                Text("Best \(previousBest)")
                    .font(.system(size: 11, weight: .medium, design: .rounded))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            HStack(spacing: 10) {
                if let showMenu {
                    Button("All Games", action: showMenu)
                        .buttonStyle(HoverHighlightButtonStyle())
                        .foregroundStyle(.secondary)
                }
                Button(action: restart) {
                    Text(playAgainLabel).frame(minWidth: 90)
                }
                .buttonStyle(BrandProminentButtonStyle())
                .keyboardShortcut(.defaultAction)
            }
            .padding(.top, 6)
            Text("Return plays again")
                .font(.system(size: 10, design: .rounded))
                .foregroundStyle(.tertiary)
        }
        .multilineTextAlignment(.center)
        .modifier(ArcadePanelChrome())
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .contain)
    }
}

// MARK: - Shared drawing

extension GraphicsContext {
    /// Fills and outlines a path in one call, the house sprite style.
    func inked(_ path: Path, _ fill: Color, line: CGFloat = 1.4, ink: Color = ArcadeInk.ink) {
        self.fill(path, with: .color(fill))
        self.stroke(path, with: .color(ink),
                    style: StrokeStyle(lineWidth: line, lineCap: .round, lineJoin: .round))
    }
}

/// A deterministic 0...1 hash for static textures, so nothing reshuffles
/// between frames and nothing allocates.
func arcadeNoise(_ i: Int, _ salt: Int) -> CGFloat {
    var h = UInt64(truncatingIfNeeded: i &* 0x9E3779B1) &+ UInt64(truncatingIfNeeded: salt &* 0x85EBCA6B)
    h ^= h >> 30; h = h &* 0xBF58476D1CE4E5B9
    h ^= h >> 27; h = h &* 0x94D049BB133111EB
    h ^= h >> 31
    return CGFloat(h & 0xFF_FFFF) / CGFloat(0xFF_FFFF)
}
