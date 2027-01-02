import SwiftUI
import AppKit
import QuartzCore
import AlasCore

/// Non-interactive overlay used inside `AlasBackdropNSView` so mouse clicks and
/// drags pass through unimpeded.
private final class AlasPassthroughOverlayView: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// Hosts a single window-wide translucent backdrop (`NSGlassEffectView` for
/// `.liquidGlass`, `NSVisualEffectView` for `.frostedGlass`, opaque system
/// window fill for `.solid` or Reduce Transparency) plus a clarity-tuned veil.
final class AlasBackdropNSView: NSView {
    private var material: AppBackgroundMaterial = .liquidGlass
    private var clarity: Double = DesignMath.defaultTranslucency
    private var cornerRadius: CGFloat = 0
    private var isFloatingSurface: Bool = false
    private var reduceTransparency: Bool = false

    private var appliedMaterial: AppBackgroundMaterial?
    private var effectView: NSView?
    private let veilView = AlasPassthroughOverlayView()
    private let topSheen = CAGradientLayer()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        veilView.wantsLayer = true
        veilView.autoresizingMask = [.width, .height]
        topSheen.startPoint = CGPoint(x: 0.5, y: 1.0)
        topSheen.endPoint = CGPoint(x: 0.5, y: 0.0)
        topSheen.locations = [0.0, 0.35, 1.0]
        veilView.layer?.addSublayer(topSheen)
        addSubview(veilView)
        rebuildIfNeeded()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func configure(
        material: AppBackgroundMaterial,
        clarity: Double,
        cornerRadius: CGFloat,
        isFloatingSurface: Bool,
        reduceTransparency: Bool
    ) {
        self.material = material
        self.clarity = DesignMath.clampTranslucency(clarity)
        self.cornerRadius = max(0, cornerRadius)
        self.isFloatingSurface = isFloatingSurface
        self.reduceTransparency = reduceTransparency
        rebuildIfNeeded()
        updateVeilAndAppearance()
    }

    override func layout() {
        super.layout()
        effectView?.frame = bounds
        veilView.frame = bounds
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        topSheen.frame = bounds
        CATransaction.commit()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateVeilAndAppearance()
    }

    private var effectiveMaterial: AppBackgroundMaterial {
        let systemReduce = NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
        if reduceTransparency || systemReduce {
            return .solid
        }
        return material
    }

    private func rebuildIfNeeded() {
        let desired = effectiveMaterial
        if appliedMaterial == desired, effectView != nil {
            if let glass = effectView as? NSGlassEffectView {
                glass.cornerRadius = cornerRadius
            }
            return
        }
        appliedMaterial = desired
        effectView?.removeFromSuperview()
        effectView = nil

        switch desired {
        case .liquidGlass:
            let glass = NSGlassEffectView(frame: bounds)
            glass.autoresizingMask = [.width, .height]
            glass.style = .regular
            glass.cornerRadius = cornerRadius
            addSubview(glass, positioned: .below, relativeTo: veilView)
            effectView = glass

        case .frostedGlass:
            let visual = NSVisualEffectView(frame: bounds)
            visual.autoresizingMask = [.width, .height]
            visual.material = isFloatingSurface ? .popover : .underWindowBackground
            visual.blendingMode = .behindWindow
            visual.state = isFloatingSurface ? .active : .followsWindowActiveState
            visual.wantsLayer = true
            visual.layer?.cornerRadius = cornerRadius
            visual.layer?.masksToBounds = cornerRadius > 0
            addSubview(visual, positioned: .below, relativeTo: veilView)
            effectView = visual

        case .solid:
            let solid = NSView(frame: bounds)
            solid.autoresizingMask = [.width, .height]
            solid.wantsLayer = true
            solid.layer?.cornerRadius = cornerRadius
            solid.layer?.masksToBounds = cornerRadius > 0
            addSubview(solid, positioned: .below, relativeTo: veilView)
            effectView = solid
        }

        veilView.layer?.cornerRadius = cornerRadius
        veilView.layer?.masksToBounds = cornerRadius > 0
    }

    private func updateVeilAndAppearance() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            let desired = effectiveMaterial
            let clamped = DesignMath.clampTranslucency(clarity)
            let veilStrength = 1.0 - clamped // lower clarity => stronger opaque tint veil

            CATransaction.begin()
            CATransaction.setDisableActions(true)

            switch desired {
            case .solid:
                let solidColor: NSColor = isFloatingSurface
                    ? (isDark
                        ? NSColor(srgbRed: 0.13, green: 0.14, blue: 0.17, alpha: 0.98)
                        : NSColor(srgbRed: 0.97, green: 0.975, blue: 0.985, alpha: 0.98))
                    : NSColor.windowBackgroundColor
                effectView?.layer?.backgroundColor = solidColor.cgColor
                veilView.layer?.backgroundColor = NSColor.clear.cgColor
                topSheen.isHidden = true

            case .liquidGlass:
                let tintAlpha: CGFloat
                let tintColor: NSColor
                if isDark {
                    tintAlpha = CGFloat(min(0.46, max(0.08, 0.12 + veilStrength * 0.36)))
                    tintColor = NSColor(srgbRed: 0.08, green: 0.09, blue: 0.12, alpha: tintAlpha)
                } else {
                    tintAlpha = CGFloat(min(0.54, max(0.10, 0.16 + veilStrength * 0.40)))
                    tintColor = NSColor(srgbRed: 0.96, green: 0.975, blue: 1.0, alpha: tintAlpha)
                }
                veilView.layer?.backgroundColor = tintColor.cgColor
                topSheen.isHidden = false
                let sheenTop = isDark
                    ? NSColor.white.withAlphaComponent(0.045).cgColor
                    : NSColor.white.withAlphaComponent(0.26).cgColor
                let sheenMid = isDark
                    ? NSColor.white.withAlphaComponent(0.01).cgColor
                    : NSColor.white.withAlphaComponent(0.06).cgColor
                topSheen.colors = [sheenTop, sheenMid, NSColor.clear.cgColor]

            case .frostedGlass:
                let tintAlpha: CGFloat
                let tintColor: NSColor
                if isDark {
                    tintAlpha = CGFloat(min(0.50, max(0.10, 0.16 + veilStrength * 0.36)))
                    tintColor = NSColor(srgbRed: 0.09, green: 0.10, blue: 0.13, alpha: tintAlpha)
                } else {
                    tintAlpha = CGFloat(min(0.58, max(0.14, 0.22 + veilStrength * 0.38)))
                    tintColor = NSColor(srgbRed: 0.97, green: 0.98, blue: 0.995, alpha: tintAlpha)
                }
                veilView.layer?.backgroundColor = tintColor.cgColor
                topSheen.isHidden = false
                let sheenTop = isDark
                    ? NSColor.white.withAlphaComponent(0.035).cgColor
                    : NSColor.white.withAlphaComponent(0.18).cgColor
                topSheen.colors = [sheenTop, NSColor.clear.cgColor, NSColor.clear.cgColor]
            }

            CATransaction.commit()
        }
    }
}

/// SwiftUI wrapper for the single window backdrop surface.
struct AlasBackdropView: NSViewRepresentable {
    @Environment(\.alasTheme) private var theme

    var cornerRadius: CGFloat = 0
    var isFloatingSurface: Bool = false

    func makeNSView(context: Context) -> AlasBackdropNSView {
        let view = AlasBackdropNSView(frame: .zero)
        view.configure(
            material: theme.effectiveMaterial,
            clarity: theme.clarity,
            cornerRadius: cornerRadius,
            isFloatingSurface: isFloatingSurface,
            reduceTransparency: theme.reduceTransparency
        )
        return view
    }

    func updateNSView(_ nsView: AlasBackdropNSView, context: Context) {
        nsView.configure(
            material: theme.effectiveMaterial,
            clarity: theme.clarity,
            cornerRadius: cornerRadius,
            isFloatingSurface: isFloatingSurface,
            reduceTransparency: theme.reduceTransparency
        )
    }
}

/// Applies full-size transparent Liquid Glass window chrome & appearance mode
/// consistently across Main Window, Settings Window, and Companion Panels.
@MainActor
enum AlasWindowChromeConfigurator {
    static func apply(
        to window: NSWindow,
        appearanceMode: AppAppearanceMode,
        material: AppBackgroundMaterial
    ) {
        let reduceTransparency = NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
        let isSolid = (material == .solid || reduceTransparency)

        window.appearance = appearanceMode.nsAppearance
        if window.styleMask.contains(.titled) {
            window.styleMask.insert(.fullSizeContentView)
            window.titlebarAppearsTransparent = true
            window.titlebarSeparatorStyle = .none
        }
        window.isOpaque = isSolid
        window.backgroundColor = isSolid ? .windowBackgroundColor : .clear
    }

    static func syncApplicationAppearance(_ mode: AppAppearanceMode) {
        NSApp.appearance = mode.nsAppearance
    }
}
