import Foundation
import CoreGraphics

/// Pure geometric model for a MacBook physical camera housing (notch),
/// mirroring FinderX's `IslandNotchGeometry` validation and concave-ear contour.
public struct NotchGeometry: Sendable, Equatable {
    public static let shoulderWidth: CGFloat = 40
    public static let shoulderFlare: CGFloat = 10
    public static let minSafeTop: CGFloat = 16
    public static let maxSafeTop: CGFloat = 80
    public static let minGapWidth: CGFloat = 60
    public static let maxGapRatio: CGFloat = 0.45
    public static let topEdgeTolerance: CGFloat = 2
    public static let cachedHeightTolerance: CGFloat = 1
    public static let cachedCenterTolerance: CGFloat = 2
    public static let notchHitBottomSlop: CGFloat = 3

    /// Horizontal center of the physical camera housing in global screen coordinates.
    public let center: CGFloat
    /// Width of the physical camera housing gap (`right.minX - left.maxX`).
    public let gap: CGFloat
    /// Height of the notch / menu-bar safe inset (`safeAreaInsets.top`).
    public let height: CGFloat

    /// Total width of the header spanning both `40pt` ears plus the camera gap.
    public var headerWidth: CGFloat { gap + Self.shoulderWidth * 2 }

    /// Outer width of the top bezel attachment including both `10pt` concave flares.
    public var topAttachmentWidth: CGFloat { headerWidth + Self.shoulderFlare * 2 }

    public init(center: CGFloat, gap: CGFloat, height: CGFloat) {
        self.center = center
        self.gap = gap
        self.height = height
    }

    /// Validates raw `NSScreen` bounds and auxiliary top areas.
    /// Returns `nil` when the screen lacks a valid top-center camera housing.
    public init?(
        frame: CGRect,
        safeTop: CGFloat,
        auxiliaryTopLeft: CGRect?,
        auxiliaryTopRight: CGRect?
    ) {
        guard safeTop >= Self.minSafeTop, safeTop <= Self.maxSafeTop,
              let left = auxiliaryTopLeft,
              let right = auxiliaryTopRight,
              left.width > 0, right.width > 0 else {
            return nil
        }
        let gap = right.minX - left.maxX
        guard gap >= Self.minGapWidth,
              gap < frame.width * Self.maxGapRatio,
              abs(left.maxY - frame.maxY) < Self.topEdgeTolerance,
              abs(right.maxY - frame.maxY) < Self.topEdgeTolerance else {
            return nil
        }
        self.center = (left.maxX + right.minX) / 2
        self.gap = gap
        self.height = safeTop
    }

    /// Reuses a previously validated notch for the same display when macOS briefly
    /// omits auxiliary top rects during fullscreen or menu-bar transitions.
    public static func resolveCached(
        _ cached: NotchGeometry?,
        frame: CGRect,
        safeTop: CGFloat
    ) -> NotchGeometry? {
        guard let cached,
              safeTop > 0,
              abs(cached.height - safeTop) < Self.cachedHeightTolerance,
              abs(cached.center - frame.midX) < Self.cachedCenterTolerance else {
            return nil
        }
        return cached
    }

    /// Camera housing hit rectangle padded slightly below the notch edge for hover entry.
    public func hitRect(screenMaxY: CGFloat) -> CGRect {
        CGRect(
            x: center - gap / 2,
            y: screenMaxY - height - Self.notchHitBottomSlop,
            width: gap,
            height: height + Self.notchHitBottomSlop
        )
    }

    /// Inclusive hit test so a pointer slammed against the top bezel (`y == screenMaxY`) still triggers hover.
    public func hitRectContains(_ point: CGPoint, screenMaxY: CGFloat) -> Bool {
        let rect = hitRect(screenMaxY: screenMaxY)
        return point.x >= rect.minX && point.x <= rect.maxX
            && point.y >= rect.minY && point.y <= rect.maxY
    }

    /// Window frame flush with the screen's top edge (`screenMaxY`), never `visibleFrame`.
    public func windowFrame(bodySize: CGSize?, screenMaxY: CGFloat) -> CGRect {
        let width = max(headerWidth, bodySize?.width ?? 0) + Self.shoulderFlare * 2
        let totalHeight = height + (bodySize?.height ?? 0)
        return CGRect(
            x: (center - width / 2).rounded(),
            y: screenMaxY - totalHeight,
            width: width,
            height: totalHeight
        )
    }

    /// Builds the continuous pure-black notch silhouette path in non-flipped local bounds
    /// (`y = bounds.maxY` is top bezel edge, `y = bounds.minY` is bottom edge).
    public func silhouettePath(in bounds: CGRect) -> CGPath {
        let path = CGMutablePath()
        let left = bounds.minX
        let right = bounds.maxX
        let bottom = bounds.minY
        let top = bounds.maxY
        let midX = bounds.midX
        let width = bounds.width
        let totalHeight = bounds.height

        guard width > 0, totalHeight > 0 else { return path }

        let flare = min(Self.shoulderFlare, width / 4, totalHeight / 2)
        let topWidth = min(width, headerWidth + flare * 2)
        let topLeft = midX - topWidth / 2
        let topRight = midX + topWidth / 2
        let neckLeft = topLeft + flare
        let neckRight = topRight - flare

        let isFlaredBody = width > topWidth + 0.5 && totalHeight > height + 1
        let bodyLeft = isFlaredBody ? left : neckLeft
        let bodyRight = isFlaredBody ? right : neckRight
        let bodyWidth = max(0, bodyRight - bodyLeft)

        let rawRadius = 13 + min(11, max(0, totalHeight - height) * 0.35)
        let radius = max(0, min(rawRadius, max(0, totalHeight - flare), bodyWidth / 3))

        let startY = top - flare
        path.move(to: CGPoint(x: topLeft, y: top))
        path.addQuadCurve(to: CGPoint(x: neckLeft, y: startY), control: CGPoint(x: neckLeft, y: top))

        if isFlaredBody {
            let transitionEnd = max(bottom + radius, top - height - 7)
            let transition = max(0, startY - transitionEnd)
            path.addCurve(
                to: CGPoint(x: bodyLeft, y: transitionEnd),
                control1: CGPoint(x: neckLeft, y: startY - transition * 0.55),
                control2: CGPoint(x: bodyLeft, y: transitionEnd + transition * 0.45)
            )
        }

        path.addLine(to: CGPoint(x: bodyLeft, y: bottom + radius))
        path.addQuadCurve(
            to: CGPoint(x: bodyLeft + radius, y: bottom),
            control: CGPoint(x: bodyLeft, y: bottom)
        )
        path.addLine(to: CGPoint(x: bodyRight - radius, y: bottom))
        path.addQuadCurve(
            to: CGPoint(x: bodyRight, y: bottom + radius),
            control: CGPoint(x: bodyRight, y: bottom)
        )

        if isFlaredBody {
            let transitionEnd = max(bottom + radius, top - height - 7)
            let transition = max(0, startY - transitionEnd)
            path.addLine(to: CGPoint(x: bodyRight, y: transitionEnd))
            path.addCurve(
                to: CGPoint(x: neckRight, y: startY),
                control1: CGPoint(x: bodyRight, y: transitionEnd + transition * 0.45),
                control2: CGPoint(x: neckRight, y: startY - transition * 0.55)
            )
        } else {
            path.addLine(to: CGPoint(x: bodyRight, y: startY))
        }

        path.addQuadCurve(to: CGPoint(x: topRight, y: top), control: CGPoint(x: neckRight, y: top))
        path.closeSubpath()
        return path
    }
}

/// Shared size and anchor constants for L0/L1 notch island and L2 control center.
public enum NotchIslandMetrics {
    public static let peekIdleBodySize = CGSize(width: 292, height: 60)
    public static let peekActiveBodySize = CGSize(width: 336, height: 64)
    public static let transientBodySize = CGSize(width: 364, height: 68)

    public static let controlCenterWidth: CGFloat = 364
    public static let controlCenterMinWidth: CGFloat = 220
    public static let controlCenterMinHeight: CGFloat = 200
    public static let controlCenterCornerRadius: CGFloat = 22
    public static let controlCenterTopGap: CGFloat = 8
    public static let screenEdgeInset: CGFloat = 8
    public static let controlCenterVerticalMargin: CGFloat = 24
    public static let trackingSlopX: CGFloat = 2
    public static let trackingSlopY: CGFloat = 3

    /// Computes the detached L2 Control Center frame centered directly below the notch.
    public static func controlCenterFrame(
        notch: NotchGeometry,
        contentHeight: CGFloat,
        visibleFrame: CGRect,
        screenMaxY: CGFloat
    ) -> CGRect {
        let maxWidth = max(controlCenterMinWidth, visibleFrame.width - screenEdgeInset * 2)
        let width = min(controlCenterWidth, maxWidth)
        let maxHeight = max(controlCenterMinHeight, visibleFrame.height - controlCenterVerticalMargin)
        let height = min(max(contentHeight, controlCenterMinHeight), maxHeight)

        let rawX = (notch.center - width / 2).rounded()
        let minX = visibleFrame.minX + screenEdgeInset
        let maxX = max(minX, visibleFrame.maxX - width - screenEdgeInset)
        let x = min(max(rawX, minX), maxX)

        let rawY = (screenMaxY - notch.height - controlCenterTopGap - height).rounded()
        let minY = visibleFrame.minY + screenEdgeInset
        let y = max(minY, rawY)
        return CGRect(x: x, y: y, width: width, height: height)
    }
}
