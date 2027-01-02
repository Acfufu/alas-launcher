import SwiftUI

/// Primary content-layer translucent card following the Functional vs. Content
/// Layer split: uses a calibrated translucent veil over the single window
/// backdrop (no nested blur filter), a 1px crisp border, a top specular rim
/// highlight, optional pointer-tracking Rim Glint, and optional accent focus ring.
struct AlasOpticalCard<Content: View>: View {
    @Environment(\.alasTheme) private var theme

    let cornerRadius: CGFloat
    let contentPadding: CGFloat
    let isFocused: Bool
    let enablesRimGlint: Bool
    let allowsNonKeyGlint: Bool
    @ViewBuilder let content: () -> Content

    init(
        cornerRadius: CGFloat = AlasRadius.card,
        padding: CGFloat = AlasSpacing.inset,
        isFocused: Bool = false,
        enablesRimGlint: Bool = true,
        allowsNonKeyGlint: Bool = false,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.cornerRadius = cornerRadius
        self.contentPadding = padding
        self.isFocused = isFocused
        self.enablesRimGlint = enablesRimGlint
        self.allowsNonKeyGlint = allowsNonKeyGlint
        self.content = content
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        content()
            .padding(contentPadding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(theme.cardFill, in: shape)
            .overlay(alignment: .top) {
                if theme.isTranslucentBackdrop {
                    LinearGradient(
                        stops: [
                            .init(color: .clear, location: 0.0),
                            .init(color: theme.cardTopSpecular, location: 0.14),
                            .init(color: theme.cardTopSpecular, location: 0.86),
                            .init(color: .clear, location: 1.0),
                        ],
                        startPoint: .leading,
                        endPoint: .trailing
                    )
                    .frame(height: 1)
                    .padding(.horizontal, max(8, cornerRadius * 0.65))
                    .allowsHitTesting(false)
                }
            }
            .overlay {
                shape.strokeBorder(
                    isFocused ? Color.accentColor.opacity(0.88) : theme.cardBorder,
                    lineWidth: isFocused ? 1.5 : 1.0
                )
                .allowsHitTesting(false)
            }
            .overlay {
                if enablesRimGlint && theme.effectiveRimGlintEnabled {
                    AlasRimGlintOverlay(
                        cornerRadius: cornerRadius,
                        lineWidth: isFocused ? 1.75 : 1.5,
                        glowRadius: 132,
                        isEnabled: true,
                        allowsNonKeyTracking: allowsNonKeyGlint,
                        isAccentFocused: isFocused
                    )
                    .allowsHitTesting(false)
                }
            }
            .shadow(
                color: isFocused
                    ? Color.accentColor.opacity(theme.isDark ? 0.24 : 0.16)
                    : Color.black.opacity(theme.isDark ? 0.18 : 0.045),
                radius: isFocused ? 8 : 5,
                x: 0,
                y: isFocused ? 2 : 1.5
            )
    }
}

/// Concentric nested surface inside an `AlasOpticalCard`.
struct AlasNestedSurface<Content: View>: View {
    @Environment(\.alasTheme) private var theme

    let cornerRadius: CGFloat
    let contentPadding: CGFloat
    @ViewBuilder let content: () -> Content

    init(
        outerRadius: CGFloat = AlasRadius.card,
        inset: CGFloat = 5,
        padding: CGFloat = 10,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.cornerRadius = AlasRadius.concentric(outer: outerRadius, inset: inset)
        self.contentPadding = padding
        self.content = content
    }

    init(
        cornerRadius: CGFloat,
        padding: CGFloat = 10,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.cornerRadius = cornerRadius
        self.contentPadding = padding
        self.content = content
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        content()
            .padding(contentPadding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(theme.nestedSurfaceFill, in: shape)
            .overlay {
                shape.strokeBorder(theme.cardBorder.opacity(0.65), lineWidth: 0.75)
                    .allowsHitTesting(false)
            }
    }
}

/// Soft hairline separator whose ends fade smoothly into transparent edges
/// instead of cutting harshly across translucent surfaces.
struct AlasSoftSeparator: View {
    enum Axis {
        case horizontal
        case vertical
    }

    @Environment(\.alasTheme) private var theme
    let axis: Axis

    init(_ axis: Axis = .horizontal) {
        self.axis = axis
    }

    var body: some View {
        let gradient = LinearGradient(
            stops: [
                .init(color: .clear, location: 0.0),
                .init(color: theme.softSeparatorCenter, location: 0.12),
                .init(color: theme.softSeparatorCenter, location: 0.88),
                .init(color: .clear, location: 1.0),
            ],
            startPoint: axis == .horizontal ? .leading : .top,
            endPoint: axis == .horizontal ? .trailing : .bottom
        )
        switch axis {
        case .horizontal:
            gradient.frame(height: 1).frame(maxWidth: .infinity)
        case .vertical:
            gradient.frame(width: 1).frame(maxHeight: .infinity)
        }
    }
}
