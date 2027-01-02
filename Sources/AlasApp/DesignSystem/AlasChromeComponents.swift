import SwiftUI
import AlasCore

// MARK: - Shared Status Formatting (single source of truth)

enum AlasStatusFormat {
    static func stateLabel(_ state: Int, locale: Locale) -> String {
        switch state {
        case 1: return String(localized: LocalizedStringResource("RUNNING", locale: locale))
        case 2: return String(localized: LocalizedStringResource("IDLE", locale: locale))
        case 3: return String(localized: LocalizedStringResource("ERROR", locale: locale))
        case 4: return String(localized: LocalizedStringResource("UPDATE", locale: locale))
        default: return String(localized: LocalizedStringResource("STATE \(state)", locale: locale))
        }
    }

    static func stateTone(_ state: Int) -> AlasSemanticTone {
        switch state {
        case 1: return .success
        case 2: return .neutral
        case 3: return .destructive
        case 4: return .info
        default: return .neutral
        }
    }

    static func avdModeLabel(_ mode: EmulatorRunMode?, locale: Locale) -> String {
        switch mode {
        case .headless: return String(localized: LocalizedStringResource("headless", locale: locale))
        case .windowed: return String(localized: LocalizedStringResource("windowed", locale: locale))
        case .none: return String(localized: LocalizedStringResource("running", locale: locale))
        }
    }
}

// MARK: - Status Badge (never hue alone: always pairs dot/symbol + label)

struct AlasStatusBadge: View {
    @Environment(\.alasTheme) private var theme

    let text: String
    let tone: AlasSemanticTone
    let symbol: String?
    let showDot: Bool

    init(
        _ text: String,
        tone: AlasSemanticTone = .neutral,
        symbol: String? = nil,
        showDot: Bool = false
    ) {
        self.text = text
        self.tone = tone
        self.symbol = symbol
        self.showDot = showDot
    }

    var body: some View {
        HStack(spacing: 5) {
            if let symbol {
                Image(systemName: symbol)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(theme.semanticText(tone))
            } else if showDot {
                Circle()
                    .fill(theme.semanticDot(tone))
                    .frame(width: 6.5, height: 6.5)
            }
            Text(text)
                .font(.caption.weight(.medium))
                .foregroundStyle(theme.semanticText(tone))
                .lineLimit(1)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3.5)
        .background(theme.semanticFill(tone), in: Capsule())
    }
}

// MARK: - Compact Key-Value Info Chip

struct AlasInfoChip: View {
    @Environment(\.alasTheme) private var theme

    let label: LocalizedStringKey
    let value: String

    init(_ label: LocalizedStringKey, _ value: String) {
        self.label = label
        self.value = value
    }

    var body: some View {
        HStack(spacing: 5) {
            Text(label)
                .font(.caption)
                .foregroundStyle(theme.secondaryText)
            Text(value)
                .font(.caption.monospacedDigit().weight(.medium))
                .foregroundStyle(.primary)
                .lineLimit(1)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(theme.nestedSurfaceFill, in: Capsule())
        .overlay {
            Capsule().strokeBorder(theme.cardBorder.opacity(0.6), lineWidth: 0.5)
        }
    }
}

// MARK: - Unified Alert Banner

struct AlasAlertBanner<Trailing: View>: View {
    @Environment(\.alasTheme) private var theme

    let symbol: String
    let tone: AlasSemanticTone
    let message: String
    @ViewBuilder let trailing: () -> Trailing

    init(
        symbol: String,
        tone: AlasSemanticTone,
        message: String,
        @ViewBuilder trailing: @escaping () -> Trailing
    ) {
        self.symbol = symbol
        self.tone = tone
        self.message = message
        self.trailing = trailing
    }

    init(symbol: String, tone: AlasSemanticTone, message: String) where Trailing == EmptyView {
        self.symbol = symbol
        self.tone = tone
        self.message = message
        self.trailing = { EmptyView() }
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: AlasRadius.nestedCard, style: .continuous)
        HStack(spacing: 10) {
            Image(systemName: symbol)
                .foregroundStyle(theme.semanticText(tone))
                .font(.callout.weight(.semibold))
            Text(message)
                .font(.callout)
                .foregroundStyle(.primary)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            trailing()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(theme.semanticFill(tone), in: shape)
        .overlay {
            shape.strokeBorder(theme.semanticText(tone).opacity(0.24), lineWidth: 0.75)
        }
    }
}

// MARK: - Segmented Pill Bar with Sliding Capsule Selection

struct AlasSegmentedPillItem<ID: Hashable>: Identifiable {
    let id: ID
    let title: String
    let symbol: String?
    let badgeCount: Int?

    init(id: ID, title: String, symbol: String? = nil, badgeCount: Int? = nil) {
        self.id = id
        self.title = title
        self.symbol = symbol
        self.badgeCount = badgeCount
    }
}

struct AlasSegmentedPillBar<ID: Hashable>: View {
    @Environment(\.alasTheme) private var theme
    @Namespace private var selectionNamespace

    let items: [AlasSegmentedPillItem<ID>]
    @Binding var selection: ID

    var body: some View {
        HStack(spacing: 4) {
            ForEach(items) { item in
                let isSelected = item.id == selection
                Button {
                    if theme.reduceMotion {
                        selection = item.id
                    } else {
                        withAnimation(.snappy(duration: 0.22, extraBounce: 0.04)) {
                            selection = item.id
                        }
                    }
                } label: {
                    HStack(spacing: 5) {
                        if let symbol = item.symbol {
                            Image(systemName: symbol)
                                .font(.caption.weight(.medium))
                        }
                        Text(item.title)
                            .font(.callout.weight(isSelected ? .semibold : .medium))
                            .lineLimit(1)
                        if let count = item.badgeCount, count > 0 {
                            Text(verbatim: "\(count)")
                                .font(.caption2.monospacedDigit().weight(.semibold))
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(
                                    isSelected ? Color.white.opacity(0.22) : theme.nestedSurfaceFill,
                                    in: Capsule()
                                )
                        }
                    }
                    .foregroundStyle(isSelected ? Color.white : .primary)
                    .padding(.horizontal, 11)
                    .padding(.vertical, 5.5)
                    .background {
                        if isSelected {
                            Capsule()
                                .fill(Color.accentColor)
                                .matchedGeometryEffect(id: "pill-selection", in: selectionNamespace)
                        }
                    }
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(3)
        .background(theme.nestedSurfaceFill, in: Capsule())
        .overlay {
            Capsule().strokeBorder(theme.cardBorder, lineWidth: 0.75)
        }
    }
}

// MARK: - Segmented Block Meter Bar (FinderX Telemetry Style)

struct AlasMeterSegment: Identifiable {
    let id: String
    let value: Int
    let color: Color
}

struct AlasSegmentedMeterBar: View {
    @Environment(\.alasTheme) private var theme

    let totalSlots: Int
    let filledSegments: [AlasMeterSegment]
    var height: CGFloat = 10

    var body: some View {
        let clampedSlots = max(4, min(totalSlots, 24))
        let totalValue = max(1, filledSegments.reduce(0) { $0 + max(0, $1.value) })
        let slotColors = computeSlotColors(slots: clampedSlots, total: totalValue)
        HStack(spacing: 3) {
            ForEach(0..<clampedSlots, id: \.self) { index in
                RoundedRectangle(cornerRadius: 2.5, style: .continuous)
                    .fill(slotColors[index])
                    .frame(height: height)
            }
        }
    }

    private func computeSlotColors(slots: Int, total: Int) -> [Color] {
        let sum = filledSegments.reduce(0) { $0 + max(0, $1.value) }
        guard sum > 0 else {
            return Array(repeating: theme.progressTrack, count: slots)
        }
        var result: [Color] = []
        result.reserveCapacity(slots)
        for seg in filledSegments where seg.value > 0 {
            let count = max(1, Int((Double(seg.value) / Double(max(sum, total)) * Double(slots)).rounded()))
            for _ in 0..<count where result.count < slots {
                result.append(seg.color)
            }
        }
        while result.count < slots {
            result.append(theme.progressTrack)
        }
        return result
    }
}

// MARK: - Native Liquid Glass Control Group

struct AlasGlassControlGroup<Content: View>: View {
    let spacing: CGFloat
    @ViewBuilder let content: () -> Content

    init(spacing: CGFloat = 8, @ViewBuilder content: @escaping () -> Content) {
        self.spacing = spacing
        self.content = content
    }

    var body: some View {
        GlassEffectContainer(spacing: spacing) {
            HStack(spacing: spacing) {
                content()
            }
        }
    }
}

// MARK: - Bento KPI Card (FinderX SystemStatusDashboardView Rhythm)

struct AlasKPICard<Accessory: View, Footer: View>: View {
    @Environment(\.alasTheme) private var theme

    let icon: String
    let iconTone: AlasSemanticTone
    let title: LocalizedStringKey
    let value: String
    let valueTone: AlasSemanticTone
    let subtitle: String
    @ViewBuilder let accessory: () -> Accessory
    @ViewBuilder let footer: () -> Footer

    init(
        icon: String,
        iconTone: AlasSemanticTone = .accent,
        title: LocalizedStringKey,
        value: String,
        valueTone: AlasSemanticTone = .neutral,
        subtitle: String,
        @ViewBuilder accessory: @escaping () -> Accessory = { EmptyView() },
        @ViewBuilder footer: @escaping () -> Footer = { EmptyView() }
    ) {
        self.icon = icon
        self.iconTone = iconTone
        self.title = title
        self.value = value
        self.valueTone = valueTone
        self.subtitle = subtitle
        self.accessory = accessory
        self.footer = footer
    }

    var body: some View {
        AlasOpticalCard(cornerRadius: AlasRadius.card, padding: 14) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 6) {
                    Image(systemName: icon)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(theme.semanticText(iconTone))
                    Text(title)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(theme.secondaryText)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    accessory()
                }

                Text(value)
                    .font(.system(size: 22, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(valueTone == .neutral ? .primary : theme.semanticText(valueTone))
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)

                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(theme.secondaryText)
                    .lineLimit(1)
                    .truncationMode(.middle)

                Spacer(minLength: 0)

                footer()
            }
            .frame(minHeight: 112, alignment: .topLeading)
        }
    }
}
