import AppKit

@MainActor
enum MenuBarBrandIcon {
    private static let side: CGFloat = 20
    private static let scale: CGFloat = 2

    static func image(active: Bool) -> NSImage {
        let canvas = NSSize(width: side, height: side)
        let source = load(active ? "tray-icon" : "tray-icon-outline")
        guard let source, let rep = bitmap() else {
            return source ?? NSImage(size: canvas)
        }
        // Size the rep before making the context so it draws at point scale, not pixel scale.
        rep.size = canvas
        guard let context = NSGraphicsContext(bitmapImageRep: rep) else {
            return source
        }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        context.imageInterpolation = .high
        source.draw(in: NSRect(origin: .zero, size: canvas), from: .zero, operation: .sourceOver, fraction: 1)
        NSGraphicsContext.restoreGraphicsState()
        let image = NSImage(size: canvas)
        image.addRepresentation(rep)
        image.isTemplate = true
        return image
    }

    private static func load(_ name: String) -> NSImage? {
        Bundle.main.url(forResource: name, withExtension: "png").flatMap(NSImage.init(contentsOf:))
    }

    private static func bitmap() -> NSBitmapImageRep? {
        NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: Int(side * scale),
            pixelsHigh: Int(side * scale),
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        )
    }
}
