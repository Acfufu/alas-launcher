import SwiftUI
import AppKit
import AlasCore

// MARK: - Geometry & Spacing Constants

enum AlasRadius {
    static let control: CGFloat = 6
    static let chip: CGFloat = 8
    static let nestedCard: CGFloat = 10
    static let card: CGFloat = 14
    static let panelOuter: CGFloat = 20

    static func concentric(outer: CGFloat, inset: CGFloat, minimum: CGFloat = 4) -> CGFloat {
        CGFloat(DesignMath.concentricRadius(outer: Double(outer), inset: Double(inset), minimum: Double(minimum)))
    }
}

enum AlasSpacing {
    static let tight: CGFloat = 4
    static let control: CGFloat = 8
    static let related: CGFloat = 12
    static let inset: CGFloat = 16
    static let section: CGFloat = 20
}

// MARK: - Semantic Tones

enum AlasSemanticTone: Sendable, Equatable {
    case neutral
    case accent
    case info
    case success
    case warning
    case destructive
}

// MARK: - Appearance Mode AppKit / SwiftUI Helpers

extension AppAppearanceMode {
    var nsAppearance: NSAppearance? {
        switch self {
        case .system: return nil
        case .light: return NSAppearance(named: .aqua)
        case .dark: return NSAppearance(named: .darkAqua)
        }
    }

    var swiftUIColorScheme: ColorScheme? {
        switch self {
        case .system: return nil
        case .light: return .light
        case .dark: return .dark
        }
    }

    var symbolName: String {
        switch self {
        case .system: return "circle.lefthalf.filled"
        case .light: return "sun.max"
        case .dark: return "moon"
        }
    }

    func localizedTitle(locale: Locale) -> String {
        switch self {
        case .system: return String(localized: LocalizedStringResource("Follow System", locale: locale))
        case .light: return String(localized: LocalizedStringResource("Light", locale: locale))
        case .dark: return String(localized: LocalizedStringResource("Dark", locale: locale))
        }
    }
}

extension AppBackgroundMaterial {
    func localizedTitle(locale: Locale) -> String {
        switch self {
        case .liquidGlass: return String(localized: LocalizedStringResource("Liquid Glass", locale: locale))
        case .frostedGlass: return String(localized: LocalizedStringResource("Frosted Glass", locale: locale))
        case .solid: return String(localized: LocalizedStringResource("Solid", locale: locale))
        }
    }

    var symbolName: String {
        switch self {
        case .liquidGlass: return "sparkles.rectangle.stack"
        case .frostedGlass: return "square.on.square.intersection.dashed"
        case .solid: return "rectangle.fill"
        }
    }
}

// MARK: - Calibrated RGB Ink Tables (shared with unit tests)

enum AlasInkPalette {
    // Opaque secondary text calibrated >= 4.5:1 against worst-case frosted/glass cards.
    static let secondaryLight: (Double, Double, Double) = (0.26, 0.28, 0.33)
    static let secondaryDark: (Double, Double, Double) = (0.82, 0.84, 0.88)

    static let tertiaryLight: (Double, Double, Double) = (0.38, 0.40, 0.46)
    static let tertiaryDark: (Double, Double, Double) = (0.68, 0.71, 0.76)

    // Calibrated semantic foreground inks (deepened in light mode, brightened in dark mode).
    static let successLight: (Double, Double, Double) = (0.08, 0.38, 0.18)
    static let successDark: (Double, Double, Double) = (0.44, 0.88, 0.56)

    static let warningLight: (Double, Double, Double) = (0.56, 0.26, 0.02)
    static let warningDark: (Double, Double, Double) = (1.00, 0.70, 0.32)

    static let destructiveLight: (Double, Double, Double) = (0.64, 0.09, 0.09)
    static let destructiveDark: (Double, Double, Double) = (1.00, 0.58, 0.55)

    static let infoLight: (Double, Double, Double) = (0.07, 0.31, 0.64)
    static let infoDark: (Double, Double, Double) = (0.50, 0.76, 1.00)

    static func color(_ rgb: (Double, Double, Double), opacity: Double = 1.0) -> Color {
        Color(.sRGB, red: rgb.0, green: rgb.1, blue: rgb.2, opacity: opacity)
    }
}

// MARK: - Resolved Theme Snapshot

struct AlasTheme: Equatable, Sendable {
    let isDark: Bool
    let requestedMaterial: AppBackgroundMaterial
    let effectiveMaterial: AppBackgroundMaterial
    let clarity: Double
    let rimGlintEnabled: Bool
    let reduceTransparency: Bool
    let reduceMotion: Bool
    let isHighContrast: Bool
    let terminalTranslucent: Bool
    let terminalForceDark: Bool

    static let defaultLight = AlasTheme(
        isDark: false,
        requestedMaterial: .liquidGlass,
        effectiveMaterial: .liquidGlass,
        clarity: DesignMath.defaultTranslucency,
        rimGlintEnabled: true,
        reduceTransparency: false,
        reduceMotion: false,
        isHighContrast: false,
        terminalTranslucent: false,
        terminalForceDark: false
    )

    init(
        isDark: Bool,
        requestedMaterial: AppBackgroundMaterial,
        effectiveMaterial: AppBackgroundMaterial,
        clarity: Double,
        rimGlintEnabled: Bool,
        reduceTransparency: Bool,
        reduceMotion: Bool,
        isHighContrast: Bool,
        terminalTranslucent: Bool,
        terminalForceDark: Bool
    ) {
        self.isDark = isDark
        self.requestedMaterial = requestedMaterial
        self.effectiveMaterial = effectiveMaterial
        self.clarity = DesignMath.clampTranslucency(clarity)
        self.rimGlintEnabled = rimGlintEnabled
        self.reduceTransparency = reduceTransparency
        self.reduceMotion = reduceMotion
        self.isHighContrast = isHighContrast
        self.terminalTranslucent = terminalTranslucent
        self.terminalForceDark = terminalForceDark
    }

    init(
        settings: AppSettings,
        colorScheme: ColorScheme,
        reduceTransparency: Bool,
        reduceMotion: Bool,
        contrast: ColorSchemeContrast
    ) {
        let resolvedDark: Bool
        switch settings.appearanceMode {
        case .system: resolvedDark = (colorScheme == .dark)
        case .light: resolvedDark = false
        case .dark: resolvedDark = true
        }
        let effMaterial: AppBackgroundMaterial = reduceTransparency ? .solid : settings.backgroundMaterial
        self.init(
            isDark: resolvedDark,
            requestedMaterial: settings.backgroundMaterial,
            effectiveMaterial: effMaterial,
            clarity: settings.glassTranslucency,
            rimGlintEnabled: settings.rimGlintEnabled,
            reduceTransparency: reduceTransparency,
            reduceMotion: reduceMotion,
            isHighContrast: contrast == .increased,
            terminalTranslucent: settings.terminalTranslucentBackground,
            terminalForceDark: settings.terminalForceDarkSurface
        )
    }

    var effectiveRimGlintEnabled: Bool {
        rimGlintEnabled && effectiveMaterial != .solid && !reduceMotion && !reduceTransparency
    }

    var isTranslucentBackdrop: Bool {
        effectiveMaterial != .solid && !reduceTransparency
    }

    // MARK: Surfaces

    var cardFill: Color {
        let alpha = DesignMath.cardVeilAlpha(
            isDark: isDark,
            clarity: clarity,
            material: effectiveMaterial,
            reduceTransparency: reduceTransparency
        )
        if effectiveMaterial == .solid || reduceTransparency {
            return isDark
                ? Color(.sRGB, red: 0.145, green: 0.155, blue: 0.185, opacity: alpha)
                : Color(.sRGB, red: 1.0, green: 1.0, blue: 1.0, opacity: alpha)
        }
        return Color.white.opacity(alpha)
    }

    var nestedSurfaceFill: Color {
        if effectiveMaterial == .solid || reduceTransparency {
            return isDark
                ? Color.white.opacity(0.055)
                : Color.black.opacity(0.04)
        }
        return isDark
            ? Color.white.opacity(0.06)
            : Color.black.opacity(0.045)
    }

    var cardBorder: Color {
        if isHighContrast {
            return isDark ? Color.white.opacity(0.36) : Color.black.opacity(0.28)
        }
        return isDark
            ? Color.white.opacity(isTranslucentBackdrop ? 0.13 : 0.10)
            : Color.black.opacity(isTranslucentBackdrop ? 0.075 : 0.09)
    }

    var cardTopSpecular: Color {
        guard !reduceTransparency else { return .clear }
        return isDark
            ? Color.white.opacity(0.17)
            : Color.white.opacity(0.68)
    }

    var softSeparatorCenter: Color {
        if isHighContrast {
            return isDark ? Color.white.opacity(0.28) : Color.black.opacity(0.22)
        }
        return isDark
            ? Color.white.opacity(0.14)
            : Color.black.opacity(0.10)
    }

    var progressTrack: Color {
        isDark ? Color.white.opacity(0.12) : Color.black.opacity(0.10)
    }

    // MARK: Typography & Semantic Inks

    var secondaryText: Color {
        if isHighContrast { return .primary }
        return AlasInkPalette.color(isDark ? AlasInkPalette.secondaryDark : AlasInkPalette.secondaryLight)
    }

    var tertiaryText: Color {
        if isHighContrast { return secondaryText }
        return AlasInkPalette.color(isDark ? AlasInkPalette.tertiaryDark : AlasInkPalette.tertiaryLight)
    }

    func semanticText(_ tone: AlasSemanticTone) -> Color {
        switch tone {
        case .neutral: return secondaryText
        case .accent: return Color.accentColor
        case .info: return AlasInkPalette.color(isDark ? AlasInkPalette.infoDark : AlasInkPalette.infoLight)
        case .success: return AlasInkPalette.color(isDark ? AlasInkPalette.successDark : AlasInkPalette.successLight)
        case .warning: return AlasInkPalette.color(isDark ? AlasInkPalette.warningDark : AlasInkPalette.warningLight)
        case .destructive: return AlasInkPalette.color(isDark ? AlasInkPalette.destructiveDark : AlasInkPalette.destructiveLight)
        }
    }

    func semanticDot(_ tone: AlasSemanticTone) -> Color {
        switch tone {
        case .neutral: return secondaryText.opacity(0.65)
        case .accent: return .accentColor
        case .info: return .blue
        case .success: return .green
        case .warning: return .orange
        case .destructive: return .red
        }
    }

    func semanticFill(_ tone: AlasSemanticTone) -> Color {
        let base: Color
        switch tone {
        case .neutral: base = isDark ? .white : .black
        case .accent: base = .accentColor
        case .info: base = .blue
        case .success: base = .green
        case .warning: base = .orange
        case .destructive: base = .red
        }
        return base.opacity(isDark ? 0.17 : 0.12)
    }

    // MARK: Terminal Surface

    var terminalSurfaceIsDark: Bool {
        terminalForceDark || isDark
    }

    var terminalCanvasAlpha: Double {
        DesignMath.terminalCanvasAlpha(
            isDark: terminalSurfaceIsDark,
            translucentEnabled: terminalTranslucent,
            clarity: clarity,
            material: effectiveMaterial,
            reduceTransparency: reduceTransparency
        )
    }

    var terminalCanvasNSColor: NSColor {
        let alpha = CGFloat(terminalCanvasAlpha)
        if terminalSurfaceIsDark {
            return NSColor(srgbRed: 0.085, green: 0.095, blue: 0.115, alpha: alpha)
        } else {
            return NSColor(srgbRed: 0.985, green: 0.988, blue: 0.995, alpha: alpha)
        }
    }

    var terminalCanvasColor: Color {
        Color(nsColor: terminalCanvasNSColor)
    }
}

// MARK: - Environment Injection

private struct AlasThemeKey: EnvironmentKey {
    static let defaultValue: AlasTheme = .defaultLight
}

extension EnvironmentValues {
    var alasTheme: AlasTheme {
        get { self[AlasThemeKey.self] }
        set { self[AlasThemeKey.self] = newValue }
    }
}

struct AlasThemeModifier: ViewModifier {
    let settings: AppSettings

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast

    private var resolvedTheme: AlasTheme {
        AlasTheme(
            settings: settings,
            colorScheme: colorScheme,
            reduceTransparency: reduceTransparency,
            reduceMotion: reduceMotion,
            contrast: colorSchemeContrast
        )
    }

    func body(content: Content) -> some View {
        content
            .environment(\.alasTheme, resolvedTheme)
            .preferredColorScheme(settings.appearanceMode.swiftUIColorScheme)
    }
}

extension View {
    func alasThemed(_ settings: AppSettings) -> some View {
        modifier(AlasThemeModifier(settings: settings))
    }
}
