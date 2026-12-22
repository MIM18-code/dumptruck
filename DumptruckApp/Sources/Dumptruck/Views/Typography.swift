import SwiftUI

/// Workbench type tiers. macOS collapses .footnote/.caption/.caption2 to
/// 10 pt, and a cart is read from standing height, so nothing the operator
/// needs is set below .subheadline (11 pt). Never use .system(size:): fixed
/// sizes ignore the Text Size preference (Pref.textScale).
enum Typo {
    /// 12 pt semibold: lines the operator acts on.
    static let safety = Font.callout.weight(.semibold)
    /// 12 pt regular: safety prose that is read, not scanned.
    static let safetyBody = Font.callout
    /// 11 pt medium: counts, paths, phases.
    static let evidence = Font.subheadline.weight(.medium)
    /// 11 pt regular: quiet supporting text.
    static let evidenceQuiet = Font.subheadline
    /// 10 pt medium: hints that can be missed.
    static let hint = Font.caption2
    /// Percent done. Condensed and large, so it reads from across the cart.
    static let readout = Font.system(.title, weight: .bold).width(.condensed).monospacedDigit()
    /// Colour for quantities and evidence an operator reads. The system
    /// secondary colour is about 4:1 on a light panel, too faint for a byte
    /// count at a cart. `.secondary` stays for timestamps and explanation.
    static let factInk = Color.primary.opacity(0.78)
}

enum TextScale: String, CaseIterable, Identifiable {
    case standard, large, extraLarge
    var id: String { rawValue }
    var title: String {
        switch self {
        case .standard:   return "Default"
        case .large:      return "Large"
        case .extraLarge: return "Extra Large"
        }
    }
    var dynamicTypeSize: DynamicTypeSize {
        switch self {
        case .standard:   return .large      // system default
        case .large:      return .xLarge
        case .extraLarge: return .xxLarge
        }
    }
    static func current(_ raw: String) -> TextScale { TextScale(rawValue: raw) ?? .standard }
}

/// Each Window and MenuBarExtra is its own root, so the Text Size setting
/// does not flow into them from the main window; each root applies it.
struct TextScaled: ViewModifier {
    @AppStorage(Pref.textScale) private var raw = TextScale.standard.rawValue
    func body(content: Content) -> some View {
        content.environment(\.dynamicTypeSize, TextScale.current(raw).dynamicTypeSize)
    }
}

extension View {
    func textScaled() -> some View { modifier(TextScaled()) }
}
