import XCTest
import CoreGraphics
@testable import AlasCore

final class NotchIslandGeometryTests: XCTestCase {
    private let screenFrame = CGRect(x: 0, y: 0, width: 1512, height: 982)
    private let visibleFrame = CGRect(x: 0, y: 0, width: 1512, height: 944)
    private let leftAux = CGRect(x: 0, y: 944, width: 654, height: 38)
    private let rightAux = CGRect(x: 858, y: 944, width: 654, height: 38)

    func testValidMacBookNotchDetection() {
        let notch = NotchGeometry(
            frame: screenFrame,
            safeTop: 38,
            auxiliaryTopLeft: leftAux,
            auxiliaryTopRight: rightAux
        )
        XCTAssertNotNil(notch)
        XCTAssertEqual(notch?.gap, 204)
        XCTAssertEqual(notch?.center, 756)
        XCTAssertEqual(notch?.height, 38)
        XCTAssertEqual(notch?.headerWidth, 284)
        XCTAssertEqual(notch?.topAttachmentWidth, 304)
    }

    func testInvalidNotchesAreRejected() {
        // safeTop below min / above max
        XCTAssertNil(NotchGeometry(frame: screenFrame, safeTop: 15, auxiliaryTopLeft: leftAux, auxiliaryTopRight: rightAux))
        XCTAssertNil(NotchGeometry(frame: screenFrame, safeTop: 81, auxiliaryTopLeft: leftAux, auxiliaryTopRight: rightAux))
        // Missing aux rects
        XCTAssertNil(NotchGeometry(frame: screenFrame, safeTop: 38, auxiliaryTopLeft: nil, auxiliaryTopRight: rightAux))
        XCTAssertNil(NotchGeometry(frame: screenFrame, safeTop: 38, auxiliaryTopLeft: leftAux, auxiliaryTopRight: nil))
        // Zero-width aux rect
        XCTAssertNil(NotchGeometry(
            frame: screenFrame,
            safeTop: 38,
            auxiliaryTopLeft: CGRect(x: 0, y: 944, width: 0, height: 38),
            auxiliaryTopRight: rightAux
        ))
        // Narrow gap (< 60)
        XCTAssertNil(NotchGeometry(
            frame: screenFrame,
            safeTop: 38,
            auxiliaryTopLeft: CGRect(x: 0, y: 944, width: 730, height: 38),
            auxiliaryTopRight: CGRect(x: 780, y: 944, width: 732, height: 38)
        ))
        // Overly wide gap (>= 0.45 * width)
        XCTAssertNil(NotchGeometry(
            frame: screenFrame,
            safeTop: 38,
            auxiliaryTopLeft: CGRect(x: 0, y: 944, width: 300, height: 38),
            auxiliaryTopRight: CGRect(x: 1212, y: 944, width: 300, height: 38)
        ))
        // Misaligned top edge (>= 2pt away from screen maxY)
        XCTAssertNil(NotchGeometry(
            frame: screenFrame,
            safeTop: 38,
            auxiliaryTopLeft: CGRect(x: 0, y: 941, width: 654, height: 38),
            auxiliaryTopRight: rightAux
        ))
    }

    func testCacheReuseRules() {
        let cached = NotchGeometry(center: 756, gap: 204, height: 38)
        XCTAssertEqual(NotchGeometry.resolveCached(cached, frame: screenFrame, safeTop: 38), cached)
        XCTAssertEqual(NotchGeometry.resolveCached(cached, frame: screenFrame, safeTop: 37.5), cached)
        // safeTop vanished
        XCTAssertNil(NotchGeometry.resolveCached(cached, frame: screenFrame, safeTop: 0))
        // height drifted >= 1pt
        XCTAssertNil(NotchGeometry.resolveCached(cached, frame: screenFrame, safeTop: 39.2))
        // center drifted >= 2pt (resolution changed)
        XCTAssertNil(NotchGeometry.resolveCached(cached, frame: CGRect(x: 0, y: 0, width: 1440, height: 900), safeTop: 38))
    }

    func testWindowFrameAndHitRect() {
        let notch = NotchGeometry(center: 756, gap: 204, height: 38)
        let compact = notch.windowFrame(bodySize: nil, screenMaxY: 982)
        XCTAssertEqual(compact.width, 304) // headerWidth 284 + 2*10 flare
        XCTAssertEqual(compact.height, 38)
        XCTAssertEqual(compact.maxY, 982)
        XCTAssertEqual(compact.midX, 756, accuracy: 0.5)

        let expanded = notch.windowFrame(bodySize: CGSize(width: 336, height: 64), screenMaxY: 982)
        XCTAssertEqual(expanded.width, 356)
        XCTAssertEqual(expanded.height, 102)
        XCTAssertEqual(expanded.maxY, 982)
        XCTAssertEqual(expanded.midX, 756, accuracy: 0.5)

        let hit = notch.hitRect(screenMaxY: 982)
        XCTAssertEqual(hit.minX, 654)
        XCTAssertEqual(hit.width, 204)
        XCTAssertEqual(hit.height, 41) // 38 + 3pt bottom slop
        XCTAssertEqual(hit.maxY, 982)
        // Exclusive CGRect.contains misses pointers slammed to exact top bezel maxY; hitRectContains must include it.
        XCTAssertFalse(hit.contains(CGPoint(x: 756, y: 982)))
        XCTAssertTrue(notch.hitRectContains(CGPoint(x: 756, y: 982), screenMaxY: 982))
        XCTAssertTrue(notch.hitRectContains(CGPoint(x: 654, y: 941), screenMaxY: 982))
        XCTAssertFalse(notch.hitRectContains(CGPoint(x: 653.5, y: 960), screenMaxY: 982))
        XCTAssertFalse(notch.hitRectContains(CGPoint(x: 756, y: 940.5), screenMaxY: 982))
    }

    func testSilhouettePathBoundsAndTopWidthCap() {
        let notch = NotchGeometry(center: 756, gap: 204, height: 38)
        let compactBounds = CGRect(x: 0, y: 0, width: 304, height: 38)
        let compactPath = notch.silhouettePath(in: compactBounds)
        XCTAssertFalse(compactPath.isEmpty)
        XCTAssertEqual(compactPath.boundingBoxOfPath.minY, 0, accuracy: 0.5)
        XCTAssertEqual(compactPath.boundingBoxOfPath.maxY, 38, accuracy: 0.5)
        XCTAssertTrue(compactPath.contains(CGPoint(x: 152, y: 19)))

        let flaredBounds = CGRect(x: 0, y: 0, width: 384, height: 106)
        let flaredPath = notch.silhouettePath(in: flaredBounds)
        XCTAssertEqual(flaredPath.boundingBoxOfPath.minX, 0, accuracy: 0.5)
        XCTAssertEqual(flaredPath.boundingBoxOfPath.maxX, 384, accuracy: 0.5)
        XCTAssertEqual(flaredPath.boundingBoxOfPath.maxY, 106, accuracy: 0.5)
        // Top corners outside topWidth (304 -> [40, 344]) must stay clear so menu-bar icons aren't covered.
        XCTAssertFalse(flaredPath.contains(CGPoint(x: 12, y: 104)))
        XCTAssertFalse(flaredPath.contains(CGPoint(x: 372, y: 104)))
        // Bottom body spans full flared width.
        XCTAssertTrue(flaredPath.contains(CGPoint(x: 20, y: 30)))
        XCTAssertTrue(flaredPath.contains(CGPoint(x: 364, y: 30)))
    }

    func testControlCenterAnchorAndClamping() {
        let notch = NotchGeometry(center: 756, gap: 204, height: 38)
        let frame = NotchIslandMetrics.controlCenterFrame(
            notch: notch,
            contentHeight: 460,
            visibleFrame: visibleFrame,
            screenMaxY: 982
        )
        XCTAssertEqual(frame.width, 364)
        XCTAssertEqual(frame.height, 460)
        XCTAssertEqual(frame.midX, 756, accuracy: 0.5)
        XCTAssertEqual(frame.maxY, 982 - 38 - 8)

        // Height exceeds screen -> clamped to visibleFrame.height - 24
        let tall = NotchIslandMetrics.controlCenterFrame(
            notch: notch,
            contentHeight: 2000,
            visibleFrame: visibleFrame,
            screenMaxY: 982
        )
        XCTAssertEqual(tall.height, visibleFrame.height - 24)
        XCTAssertGreaterThanOrEqual(tall.minY, visibleFrame.minY + 8)

        // Narrow screen clamps width and keeps 8pt side inset.
        let narrow = CGRect(x: 0, y: 0, width: 320, height: 700)
        let narrowNotch = NotchGeometry(center: 160, gap: 100, height: 32)
        let narrowFrame = NotchIslandMetrics.controlCenterFrame(
            notch: narrowNotch,
            contentHeight: 100,
            visibleFrame: narrow,
            screenMaxY: 732
        )
        XCTAssertEqual(narrowFrame.width, 304)
        XCTAssertEqual(narrowFrame.height, 200)
        XCTAssertGreaterThanOrEqual(narrowFrame.minX, 8)
    }
}
