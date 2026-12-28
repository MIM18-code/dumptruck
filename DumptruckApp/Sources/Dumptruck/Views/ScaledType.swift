import SwiftUI

/// The Text Size setting, applied. macOS ignores `dynamicTypeSize` for its
/// text styles, so the setting changed nothing until 0.8.3: every size here
/// is the macOS size times the factor the operator chose. At the default
/// size the system's own font is used unchanged.
///
/// Reads like `Font`, so a view writes `.typeFont(.caption.monospaced())`.
struct TypeFont {
    private enum Base {
        case style(Font.TextStyle)
        case size(CGFloat)
    }

    private var base: Base
    private var weight: Font.Weight?
    private var traits: [(Font) -> Font] = []

    private init(_ base: Base, weight: Font.Weight? = nil) {
        self.base = base
        self.weight = weight
    }

    static let largeTitle = TypeFont(.style(.largeTitle))
    static let title = TypeFont(.style(.title))
    static let title2 = TypeFont(.style(.title2))
    static let title3 = TypeFont(.style(.title3))
    static let headline = TypeFont(.style(.headline))
    static let body = TypeFont(.style(.body))
    static let callout = TypeFont(.style(.callout))
    static let subheadline = TypeFont(.style(.subheadline))
    static let caption = TypeFont(.style(.caption))
    static let caption2 = TypeFont(.style(.caption2))

    static func system(_ style: Font.TextStyle, weight: Font.Weight? = nil) -> TypeFont {
        TypeFont(.style(style), weight: weight)
    }
    static func system(size: CGFloat, weight: Font.Weight? = nil) -> TypeFont {
        TypeFont(.size(size), weight: weight)
    }

    func weight(_ weight: Font.Weight) -> TypeFont {
        var copy = self
        copy.weight = weight
        return copy
    }
    func bold() -> TypeFont { weight(.bold) }
    func monospaced() -> TypeFont { adding { $0.monospaced() } }
    func monospacedDigit() -> TypeFont { adding { $0.monospacedDigit() } }
    func width(_ width: Font.Width) -> TypeFont { adding { $0.width(width) } }

    private func adding(_ trait: @escaping (Font) -> Font) -> TypeFont {
        var copy = self
        copy.traits.append(trait)
        return copy
    }

    func font(factor: CGFloat) -> Font {
        let plain: Font
        switch base {
        case .style(let style) where factor == 1:
            plain = weight.map { Font.system(style).weight($0) } ?? Font.system(style)
        case .style(let style):
            let mac = Self.macSize(style)
            plain = Font.system(size: mac.points * factor, weight: weight ?? mac.weight)
        case .size(let points):
            plain = Font.system(size: points * factor, weight: weight ?? .regular)
        }
        return traits.reduce(plain) { $1($0) }
    }

    /// The macOS text styles (Human Interface Guidelines, macOS built-in
    /// text styles).
    static func macSize(_ style: Font.TextStyle) -> (points: CGFloat, weight: Font.Weight) {
        switch style {
        case .largeTitle:  return (26, .regular)
        case .title:       return (22, .regular)
        case .title2:      return (17, .regular)
        case .title3:      return (15, .regular)
        case .headline:    return (13, .bold)
        case .callout:     return (12, .regular)
        case .subheadline: return (11, .regular)
        case .footnote:    return (10, .regular)
        case .caption:     return (10, .regular)
        case .caption2:    return (10, .medium)
        default:           return (13, .regular)
        }
    }
}

private struct TextFactorKey: EnvironmentKey {
    static let defaultValue: CGFloat = 1
}

extension EnvironmentValues {
    /// How much larger than the macOS size text is drawn.
    var textFactor: CGFloat {
        get { self[TextFactorKey.self] }
        set { self[TextFactorKey.self] = newValue }
    }
}

private struct TypeFontModifier: ViewModifier {
    @Environment(\.textFactor) private var factor
    let font: TypeFont

    func body(content: Content) -> some View {
        content.font(font.font(factor: factor))
    }
}

extension View {
    func typeFont(_ font: TypeFont) -> some View { modifier(TypeFontModifier(font: font)) }
}
