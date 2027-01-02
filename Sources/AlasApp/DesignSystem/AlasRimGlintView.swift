import SwiftUI
import AppKit
import QuartzCore

/// Pure Core Animation radial specular rim glint overlay.
///
/// Tracks cursor proximity along the card's rounded border without triggering
/// SwiftUI body invalidations. Automatically detaches its mask and sleeps when:
/// - disabled by settings / `.solid` material
/// - macOS Reduce Motion or Reduce Transparency is enabled
/// - window resigns key (unless `allowsNonKeyTracking` is true)
/// - window enters live resize
/// - pointer leaves or stays idle for 15 seconds
final class AlasRimGlintNSView: NSView {
    private let glintLayer = CAGradientLayer()
    private let borderMask = CAShapeLayer()

    private var cornerRadius: CGFloat = 14
    private var lineWidth: CGFloat = 1.5
    private var glowRadius: CGFloat = 128
    private var isGlintEnabled = true
    private var allowsNonKeyTracking = false
    private var isAccentFocused = false

    private var trackingRef: NSTrackingArea?
    private var idleTimer: Timer?
    private var isPointerInside = false
    private var isNearRim = false
    private var isWindowKey = true
    private var isLiveResizing = false
    private var isIdleAsleep = false

    private static let idleTimeout: TimeInterval = 15.0

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = false

        borderMask.fillColor = nil
        borderMask.strokeColor = NSColor.white.cgColor
        borderMask.lineWidth = lineWidth
        // Detach mask when idle so Core Animation skips offscreen masking.
        layer?.mask = nil

        glintLayer.type = .radial
        glintLayer.startPoint = CGPoint(x: 0.5, y: 0.5)
        glintLayer.endPoint = CGPoint(x: 1.0, y: 1.0)
        glintLayer.locations = [0.0, 0.28, 0.58, 0.82, 1.0]
        glintLayer.opacity = 0
        glintLayer.isHidden = true
        glintLayer.bounds = CGRect(x: 0, y: 0, width: glowRadius * 2, height: glowRadius * 2)
        layer?.addSublayer(glintLayer)

        updateColors()

        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(accessibilityDidChange),
            name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
            object: nil
        )
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    isolated deinit {
        idleTimer?.invalidate()
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        NotificationCenter.default.removeObserver(self)
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func configure(
        cornerRadius: CGFloat,
        lineWidth: CGFloat,
        glowRadius: CGFloat,
        isEnabled: Bool,
        allowsNonKeyTracking: Bool,
        isAccentFocused: Bool
    ) {
        let radiusChanged = self.cornerRadius != cornerRadius || self.lineWidth != lineWidth
        let glowChanged = self.glowRadius != glowRadius
        let colorChanged = self.isAccentFocused != isAccentFocused

        self.cornerRadius = max(0, cornerRadius)
        self.lineWidth = max(0.75, lineWidth)
        self.glowRadius = max(48, glowRadius)
        self.allowsNonKeyTracking = allowsNonKeyTracking
        self.isAccentFocused = isAccentFocused

        if self.isGlintEnabled != isEnabled {
            self.isGlintEnabled = isEnabled
            if !isEnabled {
                sleepNow()
            }
            refreshTrackingArea()
        }

        if radiusChanged {
            borderMask.lineWidth = self.lineWidth
            updateMaskPath()
        }
        if glowChanged {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            glintLayer.bounds = CGRect(x: 0, y: 0, width: self.glowRadius * 2, height: self.glowRadius * 2)
            CATransaction.commit()
        }
        if colorChanged {
            updateColors()
        }
        syncVisibility(animated: false)
    }

    // MARK: Window lifecycle

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if let old = window {
            NotificationCenter.default.removeObserver(self, name: NSWindow.didBecomeKeyNotification, object: old)
            NotificationCenter.default.removeObserver(self, name: NSWindow.didResignKeyNotification, object: old)
            NotificationCenter.default.removeObserver(self, name: NSWindow.willStartLiveResizeNotification, object: old)
            NotificationCenter.default.removeObserver(self, name: NSWindow.didEndLiveResizeNotification, object: old)
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard let win = window else {
            sleepNow()
            return
        }
        isWindowKey = win.isKeyWindow
        isLiveResizing = win.inLiveResize
        NotificationCenter.default.addObserver(self, selector: #selector(windowDidBecomeKey), name: NSWindow.didBecomeKeyNotification, object: win)
        NotificationCenter.default.addObserver(self, selector: #selector(windowDidResignKey), name: NSWindow.didResignKeyNotification, object: win)
        NotificationCenter.default.addObserver(self, selector: #selector(windowWillStartLiveResize), name: NSWindow.willStartLiveResizeNotification, object: win)
        NotificationCenter.default.addObserver(self, selector: #selector(windowDidEndLiveResize), name: NSWindow.didEndLiveResizeNotification, object: win)
        refreshTrackingArea()
        syncVisibility(animated: false)
    }

    @objc private func windowDidBecomeKey() {
        isWindowKey = true
        syncVisibility(animated: false)
    }

    @objc private func windowDidResignKey() {
        isWindowKey = false
        if !allowsNonKeyTracking {
            sleepNow()
        }
    }

    @objc private func windowWillStartLiveResize() {
        isLiveResizing = true
        sleepNow()
    }

    @objc private func windowDidEndLiveResize() {
        isLiveResizing = false
        updateMaskPath()
    }

    @objc private func accessibilityDidChange() {
        if !canRender {
            sleepNow()
        }
    }

    // MARK: Layout & Appearance

    override func layout() {
        super.layout()
        updateMaskPath()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        refreshTrackingArea()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    private func refreshTrackingArea() {
        if let existing = trackingRef {
            removeTrackingArea(existing)
            trackingRef = nil
        }
        guard isGlintEnabled, !bounds.isEmpty else { return }
        let activity: NSTrackingArea.Options = allowsNonKeyTracking ? .activeAlways : .activeInKeyWindow
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .mouseMoved, activity, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingRef = area
    }

    // MARK: Pointer tracking

    override func mouseEntered(with event: NSEvent) {
        guard canRender else { return }
        isPointerInside = true
        isIdleAsleep = false
        updatePointer(event)
    }

    override func mouseMoved(with event: NSEvent) {
        guard canRender else { return }
        isPointerInside = true
        isIdleAsleep = false
        updatePointer(event)
    }

    override func mouseExited(with event: NSEvent) {
        isPointerInside = false
        isNearRim = false
        idleTimer?.invalidate()
        idleTimer = nil
        syncVisibility(animated: true)
    }

    private func updatePointer(_ event: NSEvent) {
        let local = convert(event.locationInWindow, from: nil)
        guard bounds.contains(local) else {
            isNearRim = false
            syncVisibility(animated: true)
            return
        }
        let distToEdge = min(
            min(local.x - bounds.minX, bounds.maxX - local.x),
            min(local.y - bounds.minY, bounds.maxY - local.y)
        )
        isNearRim = distToEdge <= glowRadius * 0.85

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        glintLayer.position = local
        CATransaction.commit()

        resetIdleTimer()
        syncVisibility(animated: true)
    }

    private func resetIdleTimer() {
        idleTimer?.invalidate()
        idleTimer = Timer.scheduledTimer(withTimeInterval: Self.idleTimeout, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.isIdleAsleep = true
                self?.syncVisibility(animated: true)
            }
        }
    }

    private func sleepNow() {
        idleTimer?.invalidate()
        idleTimer = nil
        isPointerInside = false
        isNearRim = false
        syncVisibility(animated: false)
    }

    private var canRender: Bool {
        guard isGlintEnabled, !isLiveResizing else { return false }
        if !allowsNonKeyTracking && !isWindowKey { return false }
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion { return false }
        if NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency { return false }
        return true
    }

    private func syncVisibility(animated: Bool) {
        let shouldShow = canRender && isPointerInside && isNearRim && !isIdleAsleep
        if shouldShow {
            if layer?.mask == nil {
                updateMaskPath()
                layer?.mask = borderMask
            }
            CATransaction.begin()
            CATransaction.setAnimationDuration(animated ? 0.06 : 0.0)
            glintLayer.isHidden = false
            glintLayer.opacity = 1.0
            CATransaction.commit()
        } else {
            CATransaction.begin()
            CATransaction.setAnimationDuration(animated ? 0.25 : 0.0)
            CATransaction.setCompletionBlock { [weak self] in
                guard let self, self.glintLayer.opacity < 0.01 else { return }
                self.glintLayer.isHidden = true
                self.layer?.mask = nil
            }
            glintLayer.opacity = 0.0
            CATransaction.commit()
            if !animated {
                glintLayer.isHidden = true
                layer?.mask = nil
            }
        }
    }

    private func updateMaskPath() {
        guard !bounds.isEmpty else { return }
        let inset = lineWidth / 2.0
        let rect = bounds.insetBy(dx: inset, dy: inset)
        let clampedRadius = min(cornerRadius, min(rect.width, rect.height) / 2.0)
        let path = CGPath(
            roundedRect: rect,
            cornerWidth: clampedRadius,
            cornerHeight: clampedRadius,
            transform: nil
        )
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        borderMask.frame = bounds
        borderMask.path = path
        CATransaction.commit()
    }

    private func updateColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            let accent = NSColor.controlAccentColor
            let s0: NSColor
            let s1: NSColor
            let s2: NSColor
            let s3: NSColor
            if isAccentFocused {
                s0 = accent.blended(withFraction: 0.30, of: .white)?.withAlphaComponent(isDark ? 0.90 : 0.82) ?? accent
                s1 = accent.withAlphaComponent(isDark ? 0.50 : 0.44)
                s2 = accent.withAlphaComponent(isDark ? 0.22 : 0.18)
                s3 = accent.withAlphaComponent(0.08)
            } else if isDark {
                s0 = NSColor.white.withAlphaComponent(0.58)
                s1 = accent.blended(withFraction: 0.55, of: .white)?.withAlphaComponent(0.28) ?? NSColor.white.withAlphaComponent(0.28)
                s2 = NSColor.white.withAlphaComponent(0.14)
                s3 = NSColor.white.withAlphaComponent(0.05)
            } else {
                s0 = accent.blended(withFraction: 0.24, of: .white)?.withAlphaComponent(0.48) ?? accent.withAlphaComponent(0.45)
                s1 = accent.withAlphaComponent(0.22)
                s2 = NSColor.white.withAlphaComponent(0.22)
                s3 = NSColor.white.withAlphaComponent(0.06)
            }
            let clear = s3.withAlphaComponent(0).cgColor
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            glintLayer.colors = [s0.cgColor, s1.cgColor, s2.cgColor, s3.cgColor, clear]
            CATransaction.commit()
        }
    }
}

/// SwiftUI bridge for `AlasRimGlintNSView`.
struct AlasRimGlintOverlay: NSViewRepresentable {
    var cornerRadius: CGFloat = AlasRadius.card
    var lineWidth: CGFloat = 1.5
    var glowRadius: CGFloat = 128
    var isEnabled: Bool = true
    var allowsNonKeyTracking: Bool = false
    var isAccentFocused: Bool = false

    func makeNSView(context: Context) -> AlasRimGlintNSView {
        let view = AlasRimGlintNSView(frame: .zero)
        view.configure(
            cornerRadius: cornerRadius,
            lineWidth: lineWidth,
            glowRadius: glowRadius,
            isEnabled: isEnabled,
            allowsNonKeyTracking: allowsNonKeyTracking,
            isAccentFocused: isAccentFocused
        )
        return view
    }

    func updateNSView(_ nsView: AlasRimGlintNSView, context: Context) {
        nsView.configure(
            cornerRadius: cornerRadius,
            lineWidth: lineWidth,
            glowRadius: glowRadius,
            isEnabled: isEnabled,
            allowsNonKeyTracking: allowsNonKeyTracking,
            isAccentFocused: isAccentFocused
        )
    }
}
