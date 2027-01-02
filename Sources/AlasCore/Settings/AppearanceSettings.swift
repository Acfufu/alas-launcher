import Foundation

/// App-wide light/dark appearance override.
public enum AppAppearanceMode: String, Codable, Sendable, CaseIterable {
    case system
    case light
    case dark

    /// Cycles through `system -> light -> dark -> system` for quick toolbar toggles.
    public var next: AppAppearanceMode {
        switch self {
        case .system: return .light
        case .light: return .dark
        case .dark: return .system
        }
    }
}

/// Window-level single-backdrop material mode (inspired by FinderX's three-tier backdrop).
public enum AppBackgroundMaterial: String, Codable, Sendable, CaseIterable {
    /// Native macOS 26 Liquid Glass (`NSGlassEffectView`).
    case liquidGlass
    /// Classic translucent frosted backdrop (`NSVisualEffectView`).
    case frostedGlass
    /// Opaque system window background.
    case solid
}

/// Main window multi-pane layout mode.
public enum WorkspaceSplitMode: String, Codable, Sendable, CaseIterable {
    case single
    case dualHorizontal
    case tripleMasterDetail
    case quadGrid

    public var paneCount: Int {
        switch self {
        case .single: return 1
        case .dualHorizontal: return 2
        case .tripleMasterDetail: return 3
        case .quadGrid: return 4
        }
    }

    public var isSplit: Bool { self != .single }
}

/// Content module displayed inside an individual split-workspace pane.
public enum WorkspacePaneContentKind: String, Codable, Sendable, CaseIterable {
    /// Scheduler status, running task, queue and Start/Stop controls.
    case schedulerQueue
    /// Live tail ANSI log stream for the pane's bound instance.
    case liveLog
    /// Read-only 1 fps emulator preview for a selected AVD.
    case emulatorPreview
    /// Compact KPI & health summary card for the pane's bound instance.
    case instanceSummary
}

/// Persisted configuration for one slot in the multi-pane workspace (0...3).
public struct WorkspacePaneSlot: Codable, Sendable, Equatable, Identifiable {
    public var id: Int
    public var contentKind: WorkspacePaneContentKind
    /// Optional explicit instance binding; `nil` follows the globally selected instance.
    public var instanceName: String?
    /// Optional explicit AVD binding for `.emulatorPreview`; `nil` picks first running or first AVD.
    public var avdName: String?

    public init(
        id: Int,
        contentKind: WorkspacePaneContentKind,
        instanceName: String? = nil,
        avdName: String? = nil
    ) {
        self.id = id
        self.contentKind = contentKind
        self.instanceName = instanceName
        self.avdName = avdName
    }
}

/// Persisted multi-pane workspace layout. Always normalizes to 4 slots (`0...3`)
/// so switching between 2, 3 and 4 panes preserves each slot's assignment.
public struct WorkspaceLayoutConfig: Codable, Sendable, Equatable {
    public static let slotCount = 4

    public var mode: WorkspaceSplitMode
    public var slots: [WorkspacePaneSlot]
    public var focusedSlotID: Int

    public static var `default`: WorkspaceLayoutConfig {
        WorkspaceLayoutConfig(
            mode: .single,
            slots: defaultSlots,
            focusedSlotID: 0
        )
    }

    public static var defaultSlots: [WorkspacePaneSlot] {
        [
            WorkspacePaneSlot(id: 0, contentKind: .schedulerQueue),
            WorkspacePaneSlot(id: 1, contentKind: .liveLog),
            WorkspacePaneSlot(id: 2, contentKind: .emulatorPreview),
            WorkspacePaneSlot(id: 3, contentKind: .instanceSummary),
        ]
    }

    public init(
        mode: WorkspaceSplitMode = .single,
        slots: [WorkspacePaneSlot] = WorkspaceLayoutConfig.defaultSlots,
        focusedSlotID: Int = 0
    ) {
        self.mode = mode
        self.slots = Self.normalizedSlots(slots)
        self.focusedSlotID = min(max(focusedSlotID, 0), max(0, mode.paneCount - 1))
    }

    private enum CodingKeys: String, CodingKey {
        case mode
        case slots
        case focusedSlotID
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let decodedMode = (try? container.decodeIfPresent(WorkspaceSplitMode.self, forKey: .mode)) ?? .single
        let decodedSlots = (try? container.decodeIfPresent([WorkspacePaneSlot].self, forKey: .slots)) ?? Self.defaultSlots
        let decodedFocus = (try? container.decodeIfPresent(Int.self, forKey: .focusedSlotID)) ?? 0
        self.init(mode: decodedMode, slots: decodedSlots, focusedSlotID: decodedFocus)
    }

    /// Returns a normalized 4-slot array keyed `0..<4`, filling any missing or duplicate ids from defaults.
    public static func normalizedSlots(_ raw: [WorkspacePaneSlot]) -> [WorkspacePaneSlot] {
        var byID: [Int: WorkspacePaneSlot] = [:]
        for slot in raw where (0..<slotCount).contains(slot.id) {
            if byID[slot.id] == nil {
                byID[slot.id] = slot
            }
        }
        return (0..<slotCount).map { idx in
            byID[idx] ?? defaultSlots[idx]
        }
    }

    /// Active visible slots for the current split mode.
    public var visibleSlots: [WorkspacePaneSlot] {
        Array(slots.prefix(mode.paneCount))
    }
}

/// Action taken when the user closes the main window (red close button or `⌘W`).
public enum MainWindowCloseAction: String, Sendable, Equatable {
    /// Hide the main window to the menu bar without quitting.
    case hideToMenuBar
    /// Run the normal quit confirmation / shutdown path instead of hiding.
    case requestQuit
}

/// Pure close-policy decision so both `MainWindowDelegate` and unit tests share one truth.
public enum MainWindowClosePolicy {
    public static func action(closeToTray: Bool) -> MainWindowCloseAction {
        closeToTray ? .hideToMenuBar : .requestQuit
    }
}

/// Pure geometry, opacity and WCAG 2.1 contrast calculations for the design system.
public enum DesignMath {
    public static let minTranslucency: Double = 0.15
    public static let maxTranslucency: Double = 0.85
    public static let defaultTranslucency: Double = 0.55

    /// Clamps glass translucency slider values to the safe legible range `[0.15, 0.85]`.
    public static func clampTranslucency(_ value: Double) -> Double {
        guard value.isFinite else { return defaultTranslucency }
        return min(max(value, minTranslucency), maxTranslucency)
    }

    /// Derives a concentric inner corner radius from `outer` and `inset`.
    public static func concentricRadius(outer: Double, inset: Double, minimum: Double = 4) -> Double {
        max(minimum, outer - inset)
    }

    /// Computes a balanced column count for an adaptive card grid so small item
    /// counts fill the row and 4 items prefer a 2×2 grid over an awkward 3+1 row.
    public static func adaptiveColumnCount(
        itemCount: Int,
        availableWidth: Double,
        minimumItemWidth: Double,
        spacing: Double
    ) -> Int {
        guard itemCount > 1,
              availableWidth.isFinite, availableWidth > 0,
              minimumItemWidth.isFinite, minimumItemWidth > 0,
              spacing.isFinite, spacing >= 0 else {
            return 1
        }
        let maxFit = max(1, Int(floor((availableWidth + spacing) / (minimumItemWidth + spacing))))
        if itemCount <= maxFit {
            return itemCount
        }
        if itemCount == 4 && maxFit == 3 {
            return 2
        }
        return maxFit
    }

    /// Effective card veil alpha over the single window backdrop (no double blur).
    public static func cardVeilAlpha(
        isDark: Bool,
        clarity: Double,
        material: AppBackgroundMaterial,
        reduceTransparency: Bool
    ) -> Double {
        if material == .solid || reduceTransparency {
            return isDark ? 0.96 : 1.0
        }
        let clamped = clampTranslucency(clarity)
        let delta = 0.55 - clamped
        if isDark {
            return min(0.13, max(0.05, 0.08 + delta * 0.06))
        } else {
            return min(0.56, max(0.18, 0.34 + delta * 0.36))
        }
    }

    /// Effective terminal canvas surface opacity (high contrast by default; translucent when opted in).
    public static func terminalCanvasAlpha(
        isDark: Bool,
        translucentEnabled: Bool,
        clarity: Double,
        material: AppBackgroundMaterial,
        reduceTransparency: Bool
    ) -> Double {
        if material == .solid || reduceTransparency {
            return 1.0
        }
        if !translucentEnabled {
            return isDark ? 0.88 : 0.92
        }
        let clamped = clampTranslucency(clarity)
        // Even in translucent terminal mode, keep a readable floor so ANSI logs never wash out.
        let base = isDark ? 0.62 : 0.72
        let adjusted = base + (0.55 - clamped) * 0.32
        return min(0.86, max(isDark ? 0.48 : 0.58, adjusted))
    }

    /// sRGB relative luminance per WCAG 2.1.
    public static func relativeLuminance(r: Double, g: Double, b: Double) -> Double {
        func linear(_ c: Double) -> Double {
            let clamped = min(max(c, 0), 1)
            return clamped <= 0.04045 ? clamped / 12.92 : pow((clamped + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(r) + 0.7152 * linear(g) + 0.0722 * linear(b)
    }

    /// WCAG 2.1 contrast ratio (`1.0 ... 21.0`).
    public static func contrastRatio(
        fg: (Double, Double, Double),
        bg: (Double, Double, Double)
    ) -> Double {
        let l1 = relativeLuminance(r: fg.0, g: fg.1, b: fg.2)
        let l2 = relativeLuminance(r: bg.0, g: bg.1, b: bg.2)
        let lighter = max(l1, l2)
        let darker = min(l1, l2)
        return (lighter + 0.05) / (darker + 0.05)
    }

    /// Composites a semi-transparent veil over an assumed backdrop tone and returns the resulting sRGB triple.
    public static func compositeOver(
        veil: (Double, Double, Double),
        alpha: Double,
        backdrop: (Double, Double, Double)
    ) -> (Double, Double, Double) {
        let a = min(max(alpha, 0), 1)
        return (
            veil.0 * a + backdrop.0 * (1 - a),
            veil.1 * a + backdrop.1 * (1 - a),
            veil.2 * a + backdrop.2 * (1 - a)
        )
    }
}
